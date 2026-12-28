#!/usr/bin/env python3
"""Run the same staged tasks against a single local Runner, alternating harness order.

The loopback relay counts Runner finish packets, including auxiliary calls. It
forwards payloads unchanged except for an explicit edit-description experiment. Only --capture-local saves transcripts, separately
from the report.
"""
import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import signal
from socketserver import TCPServer
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
COUNTERS = ('turns', 'main_rounds', 'loop_guard_interventions', 'closure_events', 'reasoning_tokens')
TOOLS = ['read', 'bash', 'edit', 'write']
# Pi 1.7.0 subtracts this fixed margin before clamping a request's output.
PI_SAFETY_TOKENS = 4096
PI_RECENT_TOKENS = 512


def observe(body, packets):
    """Absence of the optional closure event in a full finish packet means no closure."""
    tel = next((p['runner_telemetry'] for p in packets if p.get('runner_telemetry')), {})
    usage = next((p['usage'] for p in packets if p.get('usage')), {})
    reason = tel.get('reasoning_budget', {}).get('tokens')
    if reason is None:
        reason = usage.get('completion_tokens_details', {}).get('reasoning_tokens')
    final = next((c.get('finish_reason') for p in packets for c in p.get('choices', [])
                  if c.get('finish_reason')), None)
    names = sorted(t['function']['name'] for t in body.get('tools', []))
    text = json.dumps(body['messages'])
    emitted = {}
    for packet in packets:
        for choice in packet.get('choices', []):
            for t in choice.get('delta', choice.get('message', {})).get('tool_calls') or []:
                f = t.get('function', {})
                entry = emitted.setdefault(t.get('index', 0), ['', ''])
                entry[0] += f.get('name') or ''
                entry[1] += f.get('arguments') or ''
    # Match SessionMetrics.closure_events. Closing delimiters alone do not count.
    fields = (tel.get('closure') or {}).get('fields')
    if isinstance(fields, dict):
        fields = fields.get('synthesized') or fields.get('completed')
    final_write = False
    for name, raw in emitted.values():
        if name == 'write':
            try:
                final_write |= Path(json.loads(raw)['path']).name == 'final.txt'
            except (ValueError, KeyError, TypeError):
                pass
    return dict(main=bool(names), requested_max=body.get('max_completion_tokens', body.get('max_tokens')),
                emitted_tools=[name for name, _ in emitted.values() if name in names],
                prompt_reuse=tel.get('prompt_reuse'), cached_tokens=tel.get('prompt_cached_tokens'),
                final_write=final_write, tools=names, stop=final, detail=tel.get('finish_detail'),
                summary='<session_summary>' in text or 'was compacted into the following summary:' in text,
                closure_events=int(bool(fields)) if tel and final else None,
                loop_guard_interventions=tel.get('loop_guard', {}).get('interventions'),
                reasoning_tokens=reason, prompt_tokens=usage.get('prompt_tokens'),
                completion_tokens=usage.get('completion_tokens'))


def edit_counts(events, emitted):
    """Count terminal events, never tool starts, streamed deltas or shell text."""
    counts = dict(attempts=0, invalid=0, refused=0, cancelled=0, failed=0, unchanged=0, changed=0)
    for event in events:
        if event.get('type') == 'tool_result' and event.get('name') == 'edit':
            status = event.get('status')
        elif event.get('type') == 'tool_execution_end' and event.get('toolName') == 'edit':
            # Pi 1.7 reports tool errors as text. Recognize its validation,
            # cancellation and unchanged diagnostics only on edit errors.
            status = event.get('status')
            if status is None and event.get('isError') is False:
                status = 'changed'
            if status is None and event.get('isError') is True:
                result = event.get('result') or {}
                text = next((v['text'] for v in result.get('content', []) if v.get('type') == 'text'), '')
                if text.startswith('No changes made to '):
                    status = 'unchanged'
                elif text.startswith('Validation failed for tool'):
                    status = 'invalid'
                elif text.startswith(('Operation aborted', 'Aborted', 'Cancelled')):
                    status = 'cancelled'
                elif text.startswith(('Permission denied by user', 'Tool execution blocked')):
                    status = 'refused'
                else:
                    status = 'failed'
        else:
            continue
        if status == 'interrupted':
            status = 'cancelled'
        if status not in counts or status == 'attempts':
            return None
        counts[status] += 1
        counts['attempts'] += 1
    return counts if counts['attempts'] == emitted else None


def survived(work, task, args):
    """Replay only a provable single replacement. Do not infer it from a passing file."""
    path = task['edit_target']
    before = task['files'].get(path)
    edits = args.get('edits', [args])
    if not isinstance(edits, list) or len(edits) != 1 or not isinstance(edits[0], dict):
        return None
    old = edits[0].get('old_string', edits[0].get('oldText'))
    new = edits[0].get('new_string', edits[0].get('newText'))
    if (not before or not isinstance(old, str) or not old or not isinstance(new, str)
            or old == new or before.count(old) != 1):
        return None
    try:
        return (work / path).read_bytes() == before.replace(old, new, 1).encode()
    except FileNotFoundError:
        return False
    except OSError:
        return None


def evidence(work, task, main, events, edits, file_passed, env):
    """Use client events in memory. Persist no arguments or command text."""
    result = dict(file_passed=file_passed, first_edit_round=None, calls_before_edit=None,
                  edit_instruction_followed=None, edit_survived=None,
                  worker_build_rerun=None, worker_rerun_success=None, build_unchanged=None, repair_passed=None)
    names = []
    for i, row in enumerate(main, 1):
        for name in row['emitted_tools']:
            if name == 'edit' and result['first_edit_round'] is None:
                result.update(first_edit_round=i, calls_before_edit=len(names))
            names.append(name)

    target = task.get('edit_target')
    build = task.get('verify_build')
    starts, ends = [], []
    for e in events:
        if e['type'] in ('tool_call', 'tool_execution_start'):
            args = e.get('args', e.get('arguments'))
            if isinstance(args, str):
                try:
                    args = json.loads(args)
                except ValueError:
                    args = None
            starts.append((e.get('name', e.get('toolName')), args if isinstance(args, dict) else {}))
        elif e['type'] in ('tool_result', 'tool_execution_end'):
            ends.append(e)
    complete = bool(main) and [name for name, _ in starts] == names
    if task.get('require_edit') and edits is not None:
        if not target or not edits['changed']:
            result['edit_instruction_followed'] = bool(edits['changed'])
        elif complete:
            paths = [args for name, args in starts if name == 'edit']
            targets = [a for a in paths if isinstance(a.get('path'), str) and work / a['path'] == work / target]
            if len(targets) > edits['attempts'] - edits['changed']:
                result['edit_instruction_followed'] = True
                if len(targets) == 1:
                    result['edit_survived'] = survived(work, task, targets[0])
            elif not targets and all(isinstance(a.get('path'), str) for a in paths):
                result['edit_instruction_followed'] = False
    if build:
        shells = [a.get('command') for name, a in starts if name == 'bash']
        shell_ends = [e for e in ends if e.get('name', e.get('toolName')) == 'bash']
        if complete and len(shells) == len(shell_ends):
            builds = sum(isinstance(c, str) and c.strip() in (f'python3 {build}', f'python3 ./{build}')
                         and e.get('dispatched', True) for c, e in zip(shells, shell_ends))
            if builds >= 2 or builds == len(shells):
                result['worker_build_rerun'] = builds >= 2
            if builds >= 2:
                rerun = [e for c, e in zip(shells, shell_ends) if isinstance(c, str)
                         and c.strip() in (f'python3 {build}', f'python3 ./{build}') and e.get('dispatched', True)][-1]
                if rerun.get('status') is not None:
                    result['worker_rerun_success'] = rerun['status'] == 'success'
                elif isinstance(rerun.get('isError'), bool):
                    result['worker_rerun_success'] = not rerun['isError']
        original = task['files'][build]
        try:
            intact = (work / build).read_bytes() == original.encode()
        except OSError:
            intact = False
        result['build_unchanged'] = intact
        result['repair_passed'] = intact and file_passed and subprocess.run(
            ['python3', '-I', '-S', '-c', original], cwd=work, env=env,
            stdin=subprocess.DEVNULL, capture_output=True, timeout=15).returncode == 0
    return result


class LocalCapture:
    """One private directory per trial. Never attach these bytes to report rows."""

    def __init__(self, path):
        path.mkdir(mode=0o700)
        self.path = path
        self.error = None

    def save(self, name, data):
        try:
            with open(self.path / name, 'xb', opener=lambda p, flags: os.open(p, flags, 0o600)) as f:
                f.write(data)
        except OSError as exc:
            # Relay handlers run on other threads. Surface a failed capture to the trial.
            self.error = exc
            raise


class RelayServer(ThreadingHTTPServer):
    def server_bind(self):
        # The relay advertises its numeric loopback address. HTTPServer would
        # wait for a reverse lookup here, up to 35 seconds on a hosted Mac.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


class Relay(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def relay(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        chat = self.path.endswith('/chat/completions')
        body = json.loads(raw) if chat else {}
        if chat and body.get('tools') and getattr(self.server, 'candidate', None):
            arm, text, checks = self.server.candidate
            system = '\n'.join(str(m['content']) for m in body['messages'] if m['role'] == 'system')
            if arm == 'edit':
                tools = [t['function'] for t in body['tools'] if t['function']['name'] == 'edit']
                if len(tools) == 1:
                    tools[0]['description'] = text
                    raw = json.dumps(body, separators=(',', ':'), ensure_ascii=False).encode()
                checks.append(len(tools) == 1)
            elif arm == 'skill':
                catalog = system.partition('<available_skills>')[2].partition('</available_skills>')[0]
                entries = [line for line in catalog.splitlines() if line.startswith('- ')]
                checks.append(len(entries) == 1 and str(text) in entries[0])
            else:
                checks.append(text in system)
        calls = self.server.calls
        capture = getattr(self.server, 'capture', None) if chat else None
        if chat and body.get('tools') and sum(c['main'] for c in calls) >= self.server.limit:
            self.server.exhausted = True
            self.send_error(400, 'Task step limit')
            return
        if chat:
            # Account for an in-flight call even if the client times out before
            # Runner sends its finish packet. Never invent its counters.
            index = len(calls)
            calls.append(observe(body, []))
        if capture:
            prefix = f'{index + 1:03d}'
            capture.save(prefix + '-request.json', raw)
            response = bytearray()
            status = 'no-response'
        upstream = http.client.HTTPConnection('127.0.0.1', self.server.runner_port, timeout=180)
        packets = []
        try:
            headers = {k: v for k, v in self.headers.items()
                       if k.lower() in ('content-type', 'authorization', 'x-request-id', 'accept')}
            upstream.request(self.command, self.path, raw or None, headers)
            r = upstream.getresponse()
            if capture:
                status = r.status
            self.send_response(r.status)
            self.send_header('Content-Type', r.getheader('Content-Type', 'application/json'))
            self.end_headers()
            if chat and r.status == 200 and body.get('stream'):
                for line in r:
                    if capture:
                        response.extend(line)
                    if line.startswith(b'data:') and line[5:].strip() != b'[DONE]':
                        packets.append(json.loads(line[5:]))
                    self.wfile.write(line)
            else:
                data = r.read()
                if capture:
                    response.extend(data)
                if chat and r.status == 200:
                    packets.append(json.loads(data))
                self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True
        finally:
            upstream.close()
            if capture:
                capture.save(f'{prefix}-reply-{status}.body', response)
            if chat:
                item = observe(body, packets)
                calls[index] = item
                print('call', index + 1, json.dumps(item), flush=True)

    do_GET = do_POST = do_DELETE = relay


def stage(work, files):
    for name, contents in files.items():
        path = work / name
        if Path(name).is_absolute() or '..' in Path(name).parts:
            raise ValueError(name)
        for parent in path.relative_to(work).parents:
            if (work / parent).is_symlink():
                raise ValueError('fixture parent is a symlink')
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile('w', dir=path.parent, delete=False) as f:
            f.write(contents)
        os.replace(f.name, path)


def total(rows, key):
    values = [r[key] for r in rows]
    return sum(values) if values and None not in values else None


def pair_order(arms, round_index, task_index):
    # Preserve the original Pi schedule. Counterbalance candidates within a
    # single round as well as across rounds of the same task.
    offset = 0 if arms[0] == 'pi' else task_index
    return arms if (round_index + offset) % 2 == 0 else arms[::-1]


def trial_cost(rows):
    passes = sum(r['passed'] for r in rows)
    seconds = sum(r['wall_seconds'] for r in rows)
    result = dict(seconds_per_pass=round(seconds / passes, 3) if passes else None,
                  inconclusive=sum(r['inconclusive'] for r in rows))
    for label, main in [('main', True), ('auxiliary', False)]:
        calls = [c for r in rows for c in r['calls'] if c['main'] == main]
        tokens = {k: total(calls, k) if calls else 0
                  for k in ('prompt_tokens', 'cached_tokens', 'completion_tokens', 'reasoning_tokens')}
        prompt, cached = tokens['prompt_tokens'], tokens['cached_tokens']
        tokens['uncached_tokens'] = prompt - cached if None not in (prompt, cached) else None
        tokens['cache_reuse'] = cached / prompt if prompt and cached is not None else None
        result[label] = dict(calls=len(calls), **tokens)
    return result


def trial(args, relay, task, client, round_number):
    folder = getattr(args, 'capture_dir', None)
    capture = None
    if folder:
        capture = LocalCapture(folder / f"{round_number:02d}-{task['id']}-{client}")
    checks = []
    relay.candidate = None
    relay.capture = capture
    relay.calls = []
    relay.exhausted = False
    relay.limit = task['max_steps']
    url = f'http://127.0.0.1:{relay.server_port}/v1'
    with tempfile.TemporaryDirectory(prefix='worker-trial-') as tmp:
        home, work = Path(tmp) / 'home', Path(tmp) / 'work'
        home.mkdir()
        work.mkdir()
        stage(work, task.get('files', {}))
        env = dict(HOME=str(home), PATH=os.environ['PATH'], LANG='C.UTF-8', PI_CODING_AGENT_DIR=str(home))
        if client == 'pi':
            model = dict(id=args.model, name=args.model, reasoning=True, contextWindow=args.context,
                         maxTokens=args.output_tokens, cost=dict(input=0, output=0, cacheRead=0, cacheWrite=0))
            provider = dict(baseUrl=url, apiKey='runner', api='openai-completions', models=[model])
            (home / 'models.json').write_text(json.dumps({'providers': {'runner': provider}}))
            (home / 'settings.json').write_text(json.dumps({'compaction': {
                'enabled': True, 'reserveTokens': args.output_tokens + PI_SAFETY_TOKENS,
                'keepRecentTokens': PI_RECENT_TOKENS}}))
            cmd = ['pi', '--provider', 'runner', '--tools', ','.join(TOOLS), '-p']
        else:
            cmd = [args.deshi, '--url', url, '--profile', 'inkling-2-mini', '--unattended',
                   '--no-mcp', '--no-memory', '--no-skills', '--no-pin-context',
                   '--context-window', str(args.context), '--max-tokens', str(args.output_tokens),
                   '--max-steps', str(relay.limit)]
            if client == 'skill':
                # Stage exactly one reviewed file. Both the project and HOME are fresh.
                skill = work / '.dojo/skills/candidate/SKILL.md'
                stage(work, {'.dojo/skills/candidate/SKILL.md': args.candidate_text})
                cmd.remove('--no-skills')
                relay.candidate = (client, skill, checks)
            elif client in ('edit', 'procedure'):
                relay.candidate = (client, args.candidate_text, checks)
                if client == 'procedure':
                    cmd.extend(['--append-system-prompt', args.candidate_text])
        cmd.extend(['--model', args.model, '--mode', 'json', '--no-session', task['prompt']])
        start = time.monotonic()
        print('begin', round_number, task['id'], client, flush=True)
        with tempfile.TemporaryFile() as output:
            proc = subprocess.Popen(cmd, cwd=work, env=env, stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=subprocess.PIPE, start_new_session=True)
            timed_out = False
            try:
                _, err = proc.communicate(timeout=args.timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                os.killpg(proc.pid, signal.SIGKILL)
                _, err = proc.communicate()
            wall = time.monotonic() - start
            output.seek(0)
            events = []
            for line in output:
                try:
                    e = json.loads(line)
                except (ValueError, UnicodeError):
                    continue
                if e.get('type') in ('agent_end', 'stopped', 'tool_call', 'tool_execution_start',
                                      'tool_result', 'tool_execution_end'):
                    events.append(e)
        if capture:
            if capture.error:
                raise capture.error
            capture.save('events.jsonl', b''.join((json.dumps(e) + '\n').encode() for e in events))
            capture.save('stderr.log', err)
        if proc.returncode:
            print('nonzero exit', proc.returncode, '' if capture else err.decode(errors='replace')[-240:], flush=True)
        stage(work, task.get('verify_files', {}))
        check = subprocess.run(['sh', '-c', task['verify_command']], cwd=work, env=env,
                               stdin=subprocess.DEVNULL, capture_output=True, timeout=15)
        calls = relay.calls.copy()
        main = [c for c in calls if c['main']]
        emitted = (sum(c['emitted_tools'].count('edit') for c in main)
                   if main and all(c['stop'] for c in main) else None)
        edits = edit_counts(events, emitted)
        failures = edits['attempts'] - edits['changed'] if edits is not None else None
        proof = evidence(work, task, main, events, edits, check.returncode == 0, env)
        seen_summary = any(c['summary'] for c in main)
        # A summary first seen in the last answer may have arrived after the write.
        # Require a summarized request that itself emitted a write.
        compact_write = any(c['summary'] and c['final_write'] for c in main)
        inconclusive = bool(task.get('require_compaction_before_write')) and not compact_write
        completed = (not timed_out and not relay.exhausted
                     and any(e['type'] == 'agent_end' for e in events)
                     and not any(e['type'] == 'stopped' for e in events))
        completed = completed and bool(main) and main[-1]['stop'] == 'stop'
        ok = (completed and not proc.returncode and not check.returncode and not inconclusive
              and task.get('min_steps', 1) <= len(main) <= relay.limit
              and ('max_edit_failures' not in task or failures is not None and failures <= task['max_edit_failures'])
              and all(c['tools'] == sorted(TOOLS) for c in main))
        verified = len(checks) == len(main) and bool(main) and all(checks) if relay.candidate else None
        if verified is False:
            inconclusive, ok = True, False
        return dict(round=round_number, task=task['id'], client=client, passed=ok, completed=completed, timed_out=timed_out,
                    variant_verified=verified,
                    inconclusive=inconclusive, summary=seen_summary, edits=edits, edit_failures=failures,
                    edit_emitted=emitted, verify_exit=check.returncode, **proof,
                    turns=len(calls), main_rounds=len(main), wall_seconds=round(wall, 2),
                    **{k: total(calls, k) for k in COUNTERS[2:]}, calls=calls)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--model', required=True)
    parser.add_argument('--runner-revision', required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--capture-local', action='store_true',
                        help='keep sensitive trial transcripts in a new OUT.private-trials folder')
    parser.add_argument('--deshi', default=str(ROOT / 'target/debug/deshi'))
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--context', type=int, default=12288)
    parser.add_argument('--output-tokens', type=int, default=2048)
    parser.add_argument('--timeout', type=int, default=2400)
    parser.add_argument('--task', action='append')
    parser.add_argument('--candidate', choices=('edit', 'procedure', 'skill'),
                        help='pair unchanged Deshi with one reviewed edit description, procedure or skill')
    parser.add_argument('--candidate-file', type=Path)
    parser.add_argument('--suite', type=Path, default=ROOT / 'evals/smoke-suite.json',
                        help='trusted local task suite, including executable verifiers')
    args = parser.parse_args()
    if bool(args.candidate) != bool(args.candidate_file):
        parser.error('specify --candidate and --candidate-file together')
    arms = [args.candidate or 'pi', 'deshi']
    if args.candidate:
        args.candidate_text = args.candidate_file.read_text().strip()
        if not args.candidate_text:
            parser.error('empty candidate')
    suite = args.suite.read_bytes()
    tasks = [t for t in json.loads(suite)['tasks'] if not args.task or t['id'] in args.task]
    if any(not t['id'] or Path(t['id']).name != t['id'] or t['id'] == '..' for t in tasks):
        parser.error('task IDs must be single path components')
    if not tasks or args.rounds < 1:
        parser.error('specify at least one valid task and one round')
    if args.context <= args.output_tokens + PI_SAFETY_TOKENS:
        parser.error('context must exceed the Pi safety margin plus output tokens')
    # Exercise compaction first so an invalid setup is visible early.
    tasks.sort(key=lambda t: not t.get('require_compaction_before_write'))
    versions = {name: subprocess.check_output([exe, '--version'], text=True).strip()
                for name, exe in [('pi', 'pi'), ('deshi', args.deshi)] if name in arms}
    versions['deshi_commit'] = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    if args.capture_local:
        args.capture_dir = args.out.with_name(args.out.name + '.private-trials')
        try:
            args.capture_dir.mkdir(mode=0o700)
        except FileExistsError:
            parser.error('local capture folder already exists, choose another --out')
    rows = []
    result = dict(versions=versions, runner=args.runner_revision, model=args.model, tools=TOOLS,
                  context=args.context, pi_safety_tokens=PI_SAFETY_TOKENS, pi_recent_tokens=PI_RECENT_TOKENS,
                  timeout=args.timeout, output_tokens=args.output_tokens, rounds=args.rounds,
                  suite_sha256=hashlib.sha256(suite).hexdigest(), results=rows)
    if args.candidate:
        result.update(candidate=args.candidate, candidate_sha256=hashlib.sha256(args.candidate_text.encode()).hexdigest())
    with RelayServer(('127.0.0.1', 0), Relay) as relay:
        relay.runner_port = args.port
        # A short poll: shutdown waits for the next one, half a second by default, at the end of every run.
        threading.Thread(target=relay.serve_forever, args=(0.05,), daemon=True).start()
        for i in range(args.rounds):
            for j, task in enumerate(tasks):
                for client in pair_order(arms, i, j):
                    row = trial(args, relay, task, client, i+1)
                    rows.append(row)
                    print('end', {k: v for k, v in row.items() if k != 'calls'}, flush=True)
                    result['totals'] = {}
                    for name in arms:
                        group = [r for r in rows if r['client'] == name]
                        result['totals'][name] = {k: total(group, k) for k in (*COUNTERS, 'wall_seconds', 'passed')}
                        result['totals'][name].update(trial_cost(group))
                    args.out.write_text(json.dumps(result, indent=2) + '\n')
        relay.shutdown()


if __name__ == '__main__':
    main()
