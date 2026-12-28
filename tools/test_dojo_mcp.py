"""Tests for tools/dojo-mcp.py: MCP stdio protocol over pipes, CLI mode, hook and install.

Run: python3 -m unittest discover -s tools -p 'test_*.py'
"""
import datetime
import hashlib
import http.server
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import tomllib
import unittest

SHIM = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dojo-mcp.py")


class FakeBus:
    """Records requests; answers like the app's bus."""

    def __init__(self):
        self.requests = []
        self.relay_on = False
        self.usage = None
        bus = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
                bus.requests.append((self.path, self.headers.get("X-Dojo-Token"), body))
                if self.path == "/outside/send":
                    # D15 (b): the outside route, with its own token in its own header
                    bus.outside_headers = dict(self.headers)
                    if self.headers.get("X-Dojo-Outside-Token") != "out-1":
                        out, code = {"error": "unknown or missing X-Dojo-Outside-Token"}, 401
                    else:
                        out, code = {"pane": body["pane"], "delivered": True, "queued": 0, "state": "idle"}, 200
                elif self.headers.get("X-Dojo-Token") != "tok-1":
                    out, code = {"error": "unknown token"}, 401
                elif self.path == "/panes":
                    out, code = {"you": "claude-1", "panes": [
                        {"name": "claude-1", "kind": "claude", "host": "", "state": "idle", "queued": 0, "model": "",
                         "role": "coordinator"},
                        {"name": "codex-1", "kind": "codex", "host": "box", "state": "prompt", "queued": 1, "model": "",
                         "role": "worker", "label": "B11, D15"}]}, 200
                elif self.path == "/label":
                    out, code = {"pane": "claude-1", "label": body["text"].strip()}, 200
                elif self.path == "/send":
                    out, code = {"pane": body["pane"], "delivered": False, "queued": 1, "state": "prompt",
                                 "note": "codex-1 is at a prompt; queued until it is idle."}, 200
                elif self.path == "/read":
                    out, code = {"pane": body["pane"], "state": "idle", "text": "line a\nline b"}, 200
                    if body["pane"] == "secretive":
                        out["text"], out["redacted"] = "key [redacted: github token]\n[dojo token]", 2
                elif self.path == "/state":
                    out, code = {"pane": body["pane"], "state": "idle", "queued": 0}, 200
                elif self.path == "/watch":
                    out, code = {"pane": body["pane"], "state": "running"}, 200
                elif self.path == "/relay" and bus.relay_on:
                    out, code = {"code": 3, "stdout": "said " + " ".join(body["args"]) + "\n", "stderr": "warned\n",
                                 "timedOut": False, "truncated": False}, 200
                elif self.path == "/hook":
                    out, code = None, 200
                else:
                    out, code = {"error": "no such operation"}, 404
                if bus.usage and self.path in ("/panes", "/state", "/send"):
                    target = out["panes"][1] if self.path == "/panes" else out
                    target["usage"] = bus.usage
                    if self.path == "/send":
                        target["note"] = "Out of 5h usage until 13:00. Queued."
                data = b"" if out is None else json.dumps(out).encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def read_file(path):
    """A file's text, the file closed again (D39: open().read() left them to the garbage collector)."""
    with open(path) as f:
        return f.read()


def load_shim():
    import importlib.util
    spec = importlib.util.spec_from_file_location("dojo_mcp", SHIM)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class HookDeliveryTest(unittest.TestCase):
    def test_only_a_connection_failure_can_retry_a_hook(self):
        from unittest.mock import patch
        shim = load_shim()
        event = {"hook_event_name": "Stop"}
        for fail in ("connect", "request", "getresponse"):
            with self.subTest(fail=fail), patch.dict(os.environ, DOJO_TOKEN="test"), \
                    patch.object(shim.http.client, "HTTPConnection") as factory:
                client = factory.return_value
                client.getresponse.return_value.__enter__.return_value.status = 200
                getattr(client, fail).side_effect = [TimeoutError(), None]
                if fail == "connect":
                    shim.post_hook(event)
                    self.assertEqual(client.connect.call_count, 2)
                    self.assertGreater(client.sock.settimeout.call_args.args[0], 1)
                else:
                    with self.assertRaises(TimeoutError):
                        shim.post_hook(event)
                    self.assertEqual(client.connect.call_count, 1)
                client.request.assert_called_once()
                self.assertEqual(json.loads(client.request.call_args.args[2]), event)
                self.assertEqual(client.close.call_count, client.connect.call_count)


class CLIHelpTest(unittest.TestCase):
    def test_runner_forwards_only_to_the_packaged_program(self):
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            def run(shim):
                return subprocess.run([sys.executable, shim, "runner", "profile", "two words", "$1"],
                                      capture_output=True, text=True, input="line\n",
                                      env={"PATH": str(root), "HOME": str(root)}, timeout=5)
            def helper(program):
                program.parent.mkdir(parents=True, exist_ok=True)
                program.write_text('#!/bin/sh\nread -r line\nprintf "%s\\n" "$@" "$line"\nexit 3\n')
                program.chmod(0o755)
            helper(root / "dojo-runner")  # A PATH hit must never be used.
            for script, binary in [("usr/lib/xyntetik-dojo/tools", "usr/lib/xyntetik-dojo"),
                                   ("Contents/Resources/tools", "Contents/MacOS"),
                                   ("lib/dojo", "bin"), (".dojo", "an app/MacOS")]:
                shim = root / script / "dojo-mcp.py"
                shim.parent.mkdir(parents=True)
                shutil.copyfile(SHIM, shim)
                program = root / binary / "dojo-runner"
                program.parent.mkdir(parents=True, exist_ok=True)
                if script == ".dojo":
                    (shim.parent / "runner-program").write_text(str(program))
                    (shim.parent / "runner-program").chmod(0o600)
                self.assertEqual(run(shim).returncode, 1)
                program.symlink_to(root / "dojo-runner")
                self.assertEqual(run(shim).returncode, 1)
                program.unlink()
                helper(program)
                answer = run(shim)
                self.assertEqual((answer.returncode, answer.stdout, answer.stderr),
                                 (3, "profile\ntwo words\n$1\nline\n", ""))
                program.chmod(0o777)
                self.assertEqual(run(shim).returncode, 1)

    def test_the_send_tool_describes_a_report_without_a_pull_request(self):
        send = next(tool for tool in load_shim().TOOLS if tool["name"] == "send")
        description = send["inputSchema"]["properties"]["type"]["description"]
        self.assertIn("omit pr or use none", description)
        self.assertIn("pr=0 is refused", description)

    def test_the_version_is_said_without_contacting_a_bus(self):
        mod = load_shim()
        def no_bus(*args, **kwargs):
            self.fail("the version must not contact a bus")
        mod.bus_call = mod.outside_send = no_bus
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(mod.cli(["--version"], out=out, err=err), 0)
        self.assertEqual(err.getvalue(), "")
        self.assertEqual(out.getvalue(), "dojo %s\n" % mod.VERSION)
        # one version for the app and its command: the app's own file says the same
        import plistlib
        with open(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "packaging", "Info.plist"), "rb") as f:
            self.assertEqual(plistlib.load(f)["CFBundleShortVersionString"], mod.VERSION)

    def test_help_succeeds_without_contacting_a_bus_and_names_typed_fields(self):
        mod = load_shim()
        def no_bus(*args, **kwargs):
            self.fail("help must not contact a bus")
        mod.bus_call = mod.outside_send = no_bus
        for argv in (["help"], ["--help"], ["send", "--help"]):
            with self.subTest(argv=argv):
                out, err = io.StringIO(), io.StringIO()
                self.assertEqual(mod.cli(argv, out=out, err=err), 0)
                self.assertEqual(err.getvalue(), "")
                text = out.getvalue()
                self.assertTrue(text.startswith("usage: dojo"))
                for kind in ("assign", "report", "merged", "bug"):
                    self.assertIn("--type " + kind, text)
                for field in ("item", "what", "next", "by", "repo", "pr", "head", "checks",
                              "mergeable", "note", "sha", "command", "observed", "expected", "cause", "where"):
                    self.assertIn(field + "=", text)


class ShimTest(unittest.TestCase):
    def setUp(self):
        self.bus = FakeBus()
        self.env = dict(os.environ, DOJO_TOKEN="tok-1", DOJO_PORT=str(self.bus.port))

    def tearDown(self):
        self.bus.close()

    def cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        saved = dict(os.environ)
        os.environ.update(self.env)
        try:
            return load_shim().cli(list(argv), out=out, err=err), out.getvalue(), err.getvalue()
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def test_a_typed_send_carries_its_type_and_fields(self):
        # D21.5: dojo send <pane> --type T key=value..., a value with spaces in quotes as the shell gives it
        code, out, _ = self.cli("send", "codex-1", "--type", "report", "repo=xyntetik-dojo", "pr=92", "head=e07bd8a",
                                "checks=ci=pass,hygiene=pass", "mergeable=yes", "note=two words")
        self.assertEqual(code, 0)
        path, _, body = self.bus.requests[-1]
        self.assertEqual(path, "/send")
        self.assertEqual(body, {"pane": "codex-1", "type": "report", "fields": {
            "repo": "xyntetik-dojo", "pr": "92", "head": "e07bd8a", "checks": "ci=pass,hygiene=pass",
            "mergeable": "yes", "note": "two words"}})
        self.assertTrue(out.startswith("codex-1: queued"))

    def test_a_typed_send_needs_key_value_words(self):
        code, _, err = self.cli("send", "codex-1", "--type", "bug", "just words")
        self.assertEqual(code, 2)
        self.assertIn("key=value", err)
        code, _, err = self.cli("send", "codex-1", "--type")
        self.assertEqual(code, 2)
        self.assertIn("usage: dojo send <pane> --type", err)
        self.assertFalse(any(r[0] == "/send" for r in self.bus.requests))

    def test_the_send_tool_takes_a_type_and_fields(self):
        m = load_shim()
        self.assertEqual(m.tool_payload("send", {"pane": "p", "type": "merged", "fields": {"repo": "r", "pr": 92, "sha": "abcdef1"}}),
                         {"pane": "p", "type": "merged", "fields": {"repo": "r", "pr": "92", "sha": "abcdef1"}})
        self.assertEqual(m.tool_payload("send", {"pane": "p", "text": "hi"}), {"pane": "p", "text": "hi"})
        # D39: a text of null is no text, not the word None
        self.assertNotEqual(m.tool_payload("send", {"pane": "p", "text": None}).get("text"), "None")
        with self.assertRaises(ValueError):
            m.tool_payload("send", {"pane": "p", "type": "bug", "fields": "not an object"})
        send = next(t for t in m.TOOLS if t["name"] == "send")
        self.assertEqual(send["inputSchema"]["properties"]["type"]["enum"], ["assign", "report", "merged", "bug"])
        self.assertEqual(send["inputSchema"]["required"], ["pane"])

    def test_usage_is_visible_to_the_cli_and_the_send_tool(self):
        self.bus.usage = {"summary": "5h 0% left, resets at 13:00", "exhausted": True}
        for args in [("panes",), ("state", "codex-1"), ("send", "codex-1", "wait")]:
            code, out, _ = self.cli(*args)
            self.assertEqual(code, 0)
            self.assertIn("13:00", out)
        response = self.mcp([{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                              "params": {"name": "send", "arguments": {"pane": "codex-1", "text": "wait"}}}])
        result = json.loads(response[0]["result"]["content"][0]["text"])
        self.assertIn("13:00", result["note"])
        self.assertTrue(result["usage"]["exhausted"])

    def test_send_says_why_a_message_waits(self):
        code, out, _ = self.cli("send", "codex-1", "hello")
        self.assertEqual(code, 0)
        self.assertEqual(out.splitlines(), ["codex-1: queued (state prompt, queued 1)",
                                            "  codex-1 is at a prompt; queued until it is idle."])

    def test_relay_sends_the_words_and_gives_back_what_the_program_said(self):
        self.bus.relay_on = True
        code, out, err = self.cli("relay", "claim", "a b", "--flag")
        self.assertEqual((code, out, err), (3, "said claim a b --flag\n", "warned\n"))
        self.assertEqual(self.bus.requests[-1][2], {"args": ["claim", "a b", "--flag"]})

    def test_relay_with_no_config_is_refused_like_any_unknown_operation(self):
        code, out, err = self.cli("relay", "claim")
        self.assertEqual((code, out), (1, ""))
        self.assertIn("bus refused (404)", err)

    def test_read_says_when_the_bus_took_secrets_out(self):
        code, out, err = self.cli("read", "secretive")
        self.assertEqual((code, out), (0, "key [redacted: github token]\n[dojo token]\n"))
        self.assertIn("The bus took 2 secrets out of this text", err)
        code, out, err = self.cli("read", "codex-1")
        self.assertEqual((code, err), (0, ""))
        res = self.mcp([{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                         "params": {"name": "read", "arguments": {"pane": "secretive"}}}])
        content = res[0]["result"]["content"]
        self.assertEqual(content[0]["text"], "key [redacted: github token]\n[dojo token]")
        self.assertIn("took 2 secrets out", content[1]["text"])

    def test_a_bocka_label_marks_a_refresh_and_keeps_legacy_arguments(self):
        self.env["DOJO_LABEL_SOURCE"] = "bocka"
        for args in [("T1, T2",), ()]:
            self.assertEqual(self.cli("label", *args)[0], 0)
            self.assertEqual(self.bus.requests[-1][2], {"source": "bocka", "text": " ".join(args)})

    def test_label_sets_the_panes_own_label_and_no_words_clear_it(self):
        code, out, _ = self.cli("label", "B11,", "D15")
        self.assertEqual((code, out), (0, "claude-1: label B11, D15\n"))
        self.assertEqual(self.bus.requests[-1][0:3], ("/label", "tok-1", {"text": "B11, D15"}))
        code, out, _ = self.cli("label")
        self.assertEqual((code, out), (0, "claude-1: no label\n"))
        self.assertEqual(self.bus.requests[-1][2], {"text": ""})

    def outside_home(self, token_file):
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home)
        if token_file is not None:
            os.makedirs(os.path.join(home, ".dojo"))
            with open(os.path.join(home, ".dojo", "outside-token"), "w") as f:
                f.write(token_file)
        env = {k: v for k, v in self.env.items() if k not in ("DOJO_TOKEN", "DOJO_PANE")}
        env["HOME"] = home
        return env

    def cli_env(self, env, *argv, stdin=""):
        out, err = io.StringIO(), io.StringIO()
        saved = dict(os.environ)
        os.environ.clear()
        os.environ.update(env)
        try:
            return load_shim().cli(list(argv), out=out, err=err, stdin=io.StringIO(stdin)), out.getvalue(), err.getvalue()
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def test_send_outside_a_pane_uses_the_owners_outside_route(self):
        env = self.outside_home(json.dumps({"port": self.bus.port, "token": "out-1"}))
        code, out, err = self.cli_env(env, "send", "fable", "-", stdin="the owner changed B11\n")
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(out, "fable: delivered (state idle, queued 0)\n")
        path, pane_token, body = self.bus.requests[-1]
        self.assertEqual((path, pane_token, body), ("/outside/send", None, {"pane": "fable", "text": "the owner changed B11\n"}))
        self.assertEqual(self.bus.outside_headers.get("X-Dojo-Outside-Token"), "out-1")

    def test_send_outside_a_pane_with_the_route_off_refuses_as_before(self):
        code, out, err = self.cli_env(self.outside_home(None), "send", "fable", "hello")
        self.assertEqual((code, out), (1, ""))
        self.assertIn("not inside Xyntetik Dojo", err)
        self.assertIn("sending from outside is off", err)
        self.assertEqual(self.bus.requests, [])
        for bad in ("", "{", json.dumps({"token": "out-1"}), json.dumps({"port": "x", "token": "out-1"})):
            code, _, err = self.cli_env(self.outside_home(bad), "send", "fable", "hello")
            self.assertEqual(code, 1, bad)
        self.assertEqual(self.bus.requests, [])

    def test_only_send_goes_through_the_outside_route(self):
        env = self.outside_home(json.dumps({"port": self.bus.port, "token": "out-1"}))
        for argv in (["panes"], ["read", "fable"], ["state", "fable"], ["watch", "fable"], ["relay", "ready"]):
            code, _, err = self.cli_env(env, *argv)
            self.assertEqual(code, 1, argv)
            self.assertIn("DOJO_TOKEN is not set", err)
        self.assertEqual(self.bus.requests, [])

    def test_a_stale_token_is_refused_by_the_bus(self):
        env = self.outside_home(json.dumps({"port": self.bus.port, "token": "old"}))
        code, _, err = self.cli_env(env, "send", "fable", "hello")
        self.assertEqual(code, 1)
        self.assertIn("bus refused (401)", err)

    def test_relay_needs_words(self):
        code, _, err = self.cli("relay")
        self.assertEqual(code, 2)
        self.assertIn("usage:", err)

    def mcp(self, messages, env=None):
        proc = subprocess.Popen([sys.executable, SHIM], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                env=env or self.env, text=True)
        out, _ = proc.communicate("".join(m if isinstance(m, str) else json.dumps(m) + "\n" for m in messages),
                                  timeout=20)
        self.assertEqual(proc.returncode, 0)
        return [json.loads(line) for line in out.splitlines()]

    def test_initialize_list_and_call(self):
        replies = self.mcp([
            {"jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "send", "arguments": {"pane": "codex-1", "text": "hello"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "read", "arguments": {"pane": "codex-1", "lines": 5}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "nope", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 6, "method": "resources/list"},
            "this is not json\n",
            {"jsonrpc": "2.0", "id": 7, "method": "ping"},
        ])
        by_id = {r.get("id"): r for r in replies}
        self.assertEqual(len(replies), 8)  # the notification gets no reply
        init = by_id[1]["result"]
        self.assertEqual(init["protocolVersion"], "2025-06-18")
        self.assertIn("tools", init["capabilities"])
        self.assertEqual(init["serverInfo"]["name"], "dojo")
        names = [t["name"] for t in by_id[2]["result"]["tools"]]
        self.assertEqual(names, ["panes", "send", "read", "state", "watch"])
        for t in by_id[2]["result"]["tools"]:
            self.assertEqual(t["inputSchema"]["type"], "object")
        sent = by_id[3]["result"]
        self.assertFalse(sent["isError"])
        self.assertEqual(json.loads(sent["content"][0]["text"])["state"], "prompt")
        self.assertEqual(by_id[4]["result"]["content"][0]["text"], "line a\nline b")
        self.assertEqual(by_id[5]["error"]["code"], -32602)
        self.assertEqual(by_id[6]["error"]["code"], -32601)
        self.assertEqual(by_id[None]["error"]["code"], -32700)
        self.assertEqual(by_id[7]["result"], {})
        self.assertEqual(self.bus.requests[0], ("/send", "tok-1", {"pane": "codex-1", "text": "hello"}))
        self.assertEqual(self.bus.requests[1], ("/read", "tok-1", {"pane": "codex-1", "lines": 5}))

    def test_unknown_protocol_version_gets_latest(self):
        reply = self.mcp([{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "1999-01-01"}}])
        self.assertEqual(reply[0]["result"]["protocolVersion"], "2025-11-25")

    def test_without_token_no_tools_and_calls_fail(self):
        env = dict(self.env)
        env.pop("DOJO_TOKEN")
        replies = self.mcp([
            {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "panes", "arguments": {}}},
        ], env=env)
        self.assertEqual(replies[0]["result"]["tools"], [])
        self.assertTrue(replies[1]["result"]["isError"])
        self.assertIn("DOJO_TOKEN", replies[1]["result"]["content"][0]["text"])
        self.assertEqual(self.bus.requests, [])

    def test_bus_refusal_is_a_tool_error(self):
        env = dict(self.env, DOJO_TOKEN="wrong")
        replies = self.mcp([{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "panes", "arguments": {}}}], env=env)
        self.assertTrue(replies[0]["result"]["isError"])
        self.assertIn("401", replies[0]["result"]["content"][0]["text"])
        # A refusal names the tool and the arguments the call carried.
        replies = self.mcp([{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "state", "arguments": {"name": "codex-1"}}}], env=env)
        self.assertIn('tool state called with {"name": "codex-1"}', replies[0]["result"]["content"][0]["text"])

    def run_cli(self, *args, stdin="", env=None):
        return subprocess.run([sys.executable, SHIM, *args], input=stdin, capture_output=True, text=True,
                              env=env or self.env, timeout=20)

    def test_cli(self):
        r = self.run_cli("send", "deshi-1", "--new-task", "-", stdin="new work")
        self.assertEqual(self.bus.requests[-1][::2], ("/new-task", {"pane": "deshi-1", "text": "new work"}))
        r = self.run_cli("send", "codex-1", "hello", "there")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "codex-1: queued (state prompt, queued 1)\n"
                                   "  codex-1 is at a prompt; queued until it is idle.\n")
        self.assertEqual(self.bus.requests[-1][2], {"pane": "codex-1", "text": "hello there"})
        r = self.run_cli("send", "codex-1", "-", stdin="from stdin\n")
        self.assertEqual(self.bus.requests[-1][2]["text"], "from stdin\n")
        r = self.run_cli("panes")
        self.assertIn("* claude-1", r.stdout)
        self.assertIn("(coordinator)", r.stdout.splitlines()[0])
        self.assertIn("(worker)", r.stdout.splitlines()[1])
        # D15: a label goes last, so the columns before it stay where readers look for them
        self.assertTrue(r.stdout.splitlines()[1].endswith("(worker) label=B11, D15"), r.stdout)
        self.assertNotIn("label=", r.stdout.splitlines()[0])
        self.assertIn("codex-1", r.stdout)
        self.assertIn("box", r.stdout)
        r = self.run_cli("read", "codex-1", "2")
        self.assertEqual(r.stdout, "line a\nline b\n")
        r = self.run_cli("state", "codex-1")
        self.assertEqual(r.stdout, "codex-1 idle queued=0\n")
        r = self.run_cli("watch", "codex-1")
        self.assertEqual(r.stdout, "codex-1 is running now; a line comes here when it next stops\n")
        self.assertEqual(self.bus.requests[-1][:1] + (self.bus.requests[-1][2],), ("/watch", {"pane": "codex-1"}))
        r = self.run_cli("bogus")
        self.assertEqual(r.returncode, 2)

    def test_cli_invoked_as_dojo_without_args_prints_usage(self):
        tmp = tempfile.mkdtemp()
        try:
            link = os.path.join(tmp, "dojo")
            os.symlink(SHIM, link)
            r = subprocess.run([sys.executable, link], capture_output=True, text=True, env=self.env, timeout=20)
            self.assertEqual(r.returncode, 2)
            self.assertIn("usage: dojo", r.stderr)
        finally:
            shutil.rmtree(tmp)

    def test_hook_forwards_and_never_fails(self):
        event = {"hook_event_name": "Stop", "session_id": "s"}
        r = self.run_cli("hook", stdin=json.dumps(event))
        self.assertEqual((r.returncode, r.stdout), (0, ""))
        self.assertEqual(self.bus.requests[-1], ("/hook", "tok-1", event))
        env = dict(self.env, DOJO_PORT="1")  # nothing listens there
        r = self.run_cli("hook", stdin="not json", env=env)
        self.assertEqual((r.returncode, r.stdout), (0, ""))

    def test_install(self):
        home = tempfile.mkdtemp()
        try:
            os.makedirs(os.path.join(home, ".dojo"))
            os.makedirs(os.path.join(home, ".codex"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w") as f:
                f.write('model = "x"\n[hooks.state]')
            env = dict(self.env, HOME=home)
            for _ in range(2):
                r = self.run_cli("install", env=env)
                self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(os.readlink(os.path.join(home, ".dojo", "bin", "dojo")), "../dojo-mcp.py")
            with open(config) as f:
                text = f.read()
            self.assertEqual(text.count("[mcp_servers.dojo]"), 1)
            parsed = tomllib.loads(text)
            self.assertEqual(parsed["model"], "x")
            self.assertEqual(parsed["mcp_servers"]["dojo"]["env_vars"], ["DOJO_TOKEN", "DOJO_PORT", "DOJO_PANE"])
            for event in ("SessionStart", "UserPromptSubmit", "PermissionRequest", "PostToolUse", "Stop", "Interrupt"):
                self.assertIn("hook", parsed["hooks"][event][0]["hooks"][0]["command"])
            r = subprocess.run([os.path.join(home, ".dojo", "bin", "dojo")], capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 2)
        finally:
            shutil.rmtree(home)

    def test_install_on_windows_writes_sh_wrappers(self):
        mod = load_shim()
        home = tempfile.mkdtemp()
        try:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            out = io.StringIO()
            for _ in range(2):
                self.assertEqual(mod.install(home=home, out=out, windows=True), 0)
            bin_dir = os.path.join(home, ".dojo", "bin")
            for name in ("dojo", "python3"):
                path = os.path.join(bin_dir, name)
                self.assertFalse(os.path.islink(path))
                with open(path) as f:
                    text = f.read()
                self.assertTrue(text.startswith("#!/bin/sh\n"), text)
                self.assertIn(sys.executable.replace("\\", "/"), text)
                self.assertNotIn("\r", text)
            env = dict(self.env, HOME=home, PATH=bin_dir + os.pathsep + os.environ.get("PATH", ""))
            r = subprocess.run(["sh", os.path.join(bin_dir, "python3"), "-c", "import sys; print(sys.version_info[0])"],
                               capture_output=True, text=True, env=env)
            self.assertEqual((r.returncode, r.stdout.strip()), (0, "3"), r.stderr)
            r = subprocess.run(["sh", os.path.join(bin_dir, "dojo")], capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("usage:", r.stdout)
            self.assertEqual(r.stderr, "")
            r = subprocess.run(["sh", os.path.join(bin_dir, "dojo"), "panes"], capture_output=True, text=True, env=env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("* claude-1", r.stdout)
        finally:
            shutil.rmtree(home)

    def test_install_follows_the_shells_home(self):
        """A Windows host whose bash HOME is not the Windows profile: install finds itself under HOME,
        where remote-setup put it, not where a native Python's expanduser points."""
        mod = load_shim()
        home, profile = tempfile.mkdtemp(), tempfile.mkdtemp()
        saved = {k: os.environ.get(k) for k in ("HOME", "USERPROFILE")}
        try:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.environ["HOME"], os.environ["USERPROFILE"] = home, profile
            out = io.StringIO()
            self.assertEqual(mod.install(out=out, windows=True), 0, out.getvalue())
            self.assertTrue(os.path.exists(os.path.join(home, ".dojo", "bin", "dojo")))
            self.assertFalse(os.path.exists(os.path.join(profile, ".dojo")))
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
            shutil.rmtree(home)
            shutil.rmtree(profile)

    def test_codex_snippet_matches_install_block(self):
        mod = load_shim()
        with open(os.path.join(os.path.dirname(SHIM), "snippets", "codex-config.toml")) as f:
            self.assertEqual(f.read(), mod.codex_block().lstrip("\n"))


class AgyHookTest(unittest.TestCase):
    """D38: `dojo hook agy` takes the Antigravity CLI's hook events, in agy's own camelCase JSON, and posts
    them to the bus in the words the bus knows. agy reads one JSON object from every hook's stdout. The
    payloads here have the shape agy 1.5.9 sent in a probe on 2026-11-16, with the paths made neutral."""

    CONVERSATION = "d38d38d3-8d38-4d38-8d38-d38d38d38d38"
    RULE = "You run in the terminal named agy-1 in Xyntetik Dojo. Lines that begin with [from: <name>] are peer messages."

    def setUp(self):
        self.bus = FakeBus()
        # the status line keeps what it last told the bus in the temporary folder: one of its own per test
        self.tmp = tempfile.mkdtemp()
        # an agy pane's own agy: the launch line sets DOJO_HARNESS=agy, and DOJO_AGY_PID to agy's pid. This
        # test process stands in for that agy: the shim runs as its child, as agy runs its commands.
        self.env = dict(os.environ, DOJO_TOKEN="tok-1", DOJO_PORT=str(self.bus.port), DOJO_PANE="agy-1",
                        DOJO_PEER_RULE=self.RULE, DOJO_HARNESS="agy", DOJO_AGY_PID=str(os.getpid()), TMPDIR=self.tmp, HOME=self.tmp)

    def tearDown(self):
        self.bus.close()
        shutil.rmtree(self.tmp)

    def event(self, name, **fields):
        base = {"artifactDirectoryPath": "/home/tester/.gemini/antigravity-cli/brain/" + self.CONVERSATION,
                "conversationId": self.CONVERSATION, "cwd": "/home/tester/work", "hookEventName": name,
                "modelName": "gemini-3.8-flash-high",
                "transcriptPath": "/home/tester/.gemini/antigravity-cli/brain/%s/.system_generated/logs/transcript_full.jsonl"
                                  % self.CONVERSATION,
                "workspacePaths": ["/home/tester/work"]}
        base.update(fields)
        return base

    def hook(self, event, env=None):
        r = subprocess.run([sys.executable, SHIM, "hook", "agy"], input=json.dumps(event), capture_output=True,
                           text=True, env=env or self.env, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def posted(self):
        return [body for path, token, body in self.bus.requests if path == "/hook"]

    def test_session_start_reports_the_session_and_hands_agy_the_panes_peer_rule(self):
        reply = self.hook(self.event("SessionStart"))
        self.assertEqual(reply, {"injectSteps": [{"systemMessage": {"systemMessage": self.RULE}}]})
        self.assertEqual(self.posted(), [{"hook_event_name": "SessionStart", "session_id": self.CONVERSATION,
                                          "model": "gemini-3.8-flash-high", "harness": "agy"}])

    def test_the_first_model_call_of_a_turn_is_the_prompt(self):
        reply = self.hook(self.event("PreInvocation", invocationNum=0, initialNumSteps=4,
                                     lastUserInput="[from: claude] hello there"))
        self.assertEqual(reply, {})
        self.assertEqual(self.posted(), [{"hook_event_name": "UserPromptSubmit", "session_id": self.CONVERSATION,
                                          "model": "gemini-3.8-flash-high", "prompt": "[from: claude] hello there",
                                          "harness": "agy"}])

    def test_a_later_model_call_of_the_turn_is_work_going_on(self):
        reply = self.hook(self.event("PreInvocation", invocationNum=1, initialNumSteps=7, lastUserInput="run it"))
        self.assertEqual(reply, {})
        self.assertEqual(self.posted(), [{"hook_event_name": "PostToolUse", "session_id": self.CONVERSATION,
                                          "model": "gemini-3.8-flash-high", "harness": "agy"}])

    def test_a_tool_that_finished_and_the_end_of_a_turn(self):
        self.assertEqual(self.hook(self.event("PostToolUse", stepIdx=5, toolCall={"id": "t1", "name": "run_command"})), {})
        self.assertEqual(self.hook(self.event("Stop", executionNum=0, terminationReason="NO_TOOL_CALL", fullyIdle=True,
                                              continuationActive=False, error="")), {})
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PostToolUse", "Stop"])

    def test_a_question_puts_the_pane_at_prompt_and_is_let_through(self):
        # agy's question dialog sets no tool_confirmation_pending: its tool is seen before it runs. A PreToolUse
        # answer without a decision stops the tool (a live run on 2026-11-16 had the dojo tool refused that
        # way), so the question is let through, and the plugin asks for no other tool.
        self.assertEqual(self.hook(self.event("PreToolUse", stepIdx=9, toolCall={"id": "t2", "name": "ask_question"})),
                         {"decision": "allow"})
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest"])
        # never an allow for another tool, which would skip the owner's prompt
        self.assertEqual(self.hook(self.event("PreToolUse", stepIdx=6, toolCall={"id": "t1", "name": "run_command"})), {})

    def test_events_the_bus_has_no_use_for_post_nothing(self):
        for name in ("PostInvocation", "SomethingNew"):
            self.assertEqual(self.hook(self.event(name, invocationNum=0)), {})
        self.assertEqual(self.posted(), [])

    def test_outside_dojo_it_answers_agy_and_does_nothing(self):
        env = {k: v for k, v in self.env.items() if k != "DOJO_TOKEN"}
        self.assertEqual(self.hook(self.event("SessionStart"), env=env), {}, "no peer rule outside a pane")
        self.assertEqual(self.hook(self.event("Stop"), env=env), {})
        self.assertEqual(self.bus.requests, [])

    def test_a_pane_without_a_peer_rule_gets_none_injected(self):
        env = {k: v for k, v in self.env.items() if k != "DOJO_PEER_RULE"}
        self.assertEqual(self.hook(self.event("SessionStart"), env=env), {})
        self.assertEqual(len(self.posted()), 1)

    def test_it_answers_agy_whatever_happens(self):
        env = dict(self.env, DOJO_PORT="1")  # nothing listens there
        self.assertEqual(self.hook(self.event("Stop"), env=env), {})
        r = subprocess.run([sys.executable, SHIM, "hook", "agy"], input="not json", capture_output=True, text=True,
                           env=self.env, timeout=20)
        self.assertEqual((r.returncode, json.loads(r.stdout)), (0, {}))
        r = subprocess.run([sys.executable, SHIM, "hook", "agy"], input="[1, 2]", capture_output=True, text=True,
                           env=self.env, timeout=20)
        self.assertEqual((r.returncode, json.loads(r.stdout)), (0, {}))

    # D38: agy has no hook for a permission ask, but its status-line command gets the session's state on
    # every change (agy docs, cli/statusline): tool_confirmation_pending while a tool confirmation dialog
    # shows, and agent_state. `dojo statusline agy` reports that to the bus and prints the pane's line.

    def statusline(self, data, env=None):
        r = subprocess.run([sys.executable, SHIM, "statusline", "agy"], input=json.dumps(data) if not isinstance(data, str) else data,
                           capture_output=True, text=True, env=env or self.env, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    STATUS = {"cwd": "/home/tester/work", "conversation_id": CONVERSATION, "session_id": CONVERSATION,
              "model": {"id": "gemini-3.8-flash-high", "display_name": "Gemini 3.8 Flash (High)", "effort": "high"},
              "context_window": {"total_input_tokens": 21775, "total_output_tokens": 955, "context_window_size": 1000000,
                                 "used_percentage": 1.3, "remaining_percentage": 98.7},
              "quota": {"gemini-5h": {"remaining_fraction": 0.99, "reset_in_seconds": 17400},
                        "gemini-weekly": {"remaining_fraction": 0.993, "reset_in_seconds": 601200}},
              "product": "antigravity", "terminal_width": 120}

    def status(self, **fields):
        data = dict(self.STATUS)
        data.update(fields)
        return data

    def test_the_status_line_moves_the_pane_to_prompt_and_back(self):
        # the live control: a field that flips must move the pane, so an inert command fails here
        for data in (self.status(agent_state="working"),
                     self.status(agent_state="tool_use", tool_confirmation_pending=True),
                     self.status(agent_state="tool_use"),
                     self.status(agent_state="idle")):
            self.statusline(data)
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PostToolUse", "PermissionRequest", "PostToolUse", "Stop"])

    def test_the_status_line_tells_the_bus_only_what_changed(self):
        # agy runs it about every 300 ms, idle or not
        for state in ("idle", "idle", "idle", "working", "tool_use", "working", "idle"):
            self.statusline(self.status(agent_state=state))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["Stop", "PostToolUse", "Stop"])

    def test_a_question_stays_at_prompt_while_the_status_line_runs_on(self):
        self.statusline(self.status(agent_state="working"))
        self.hook(self.event("PreToolUse", stepIdx=9, toolCall={"id": "t2", "name": "ask_question"}))
        for state in ("tool_use", "tool_use", "working"):
            self.statusline(self.status(agent_state=state))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PostToolUse", "PermissionRequest"])
        # the answer is in: the model is called again
        self.hook(self.event("PreInvocation", invocationNum=1, initialNumSteps=12, lastUserInput="x"))
        self.assertEqual(self.posted()[-1]["hook_event_name"], "PostToolUse")

    # The second read of #113 (codex): the hooks and the status line each kept their own record of what they
    # told the bus, so either could undo or skip what the other had set. Both orderings, as reproduced.

    def test_a_question_opened_before_any_running_report_stays_at_prompt(self):
        self.statusline(self.status(agent_state="idle"))
        self.hook(self.event("PreInvocation", invocationNum=0, initialNumSteps=1, lastUserInput="ask me"))
        self.hook(self.event("PreToolUse", stepIdx=3, toolCall={"id": "q1", "name": "ask_question"}))
        for state in ("tool_use", "working", "tool_use"):
            self.statusline(self.status(agent_state=state))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["Stop", "UserPromptSubmit", "PermissionRequest"])
        # the question is answered: its tool completes
        self.hook(self.event("PostToolUse", stepIdx=4, toolCall={"id": "q1", "name": "ask_question"}))
        self.assertEqual(self.posted()[-1]["hook_event_name"], "PostToolUse")

    def test_a_second_confirmation_after_a_tool_finished_is_reported(self):
        # D39: only the status line sees a confirmation dialog, and agy runs it on every change of the session's
        # state, the dialog's closing among them; a tool's own end while the status line still says pending
        # tells the bus nothing (it may be another tool's, run meanwhile), and the status line says the rest
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True))
        self.hook(self.event("PostToolUse", stepIdx=6, toolCall={"id": "t1", "name": "run_command"}))
        self.statusline(self.status(agent_state="tool_use"))
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest", "PostToolUse", "PermissionRequest"])

    def test_the_question_holds_until_its_own_tool_completes_or_the_turn_moves_on(self):
        self.hook(self.event("PreToolUse", stepIdx=3, toolCall={"id": "q1", "name": "ask_question"}))
        # another tool's completion is not the question's
        self.hook(self.event("PostToolUse", stepIdx=2, toolCall={"id": "t0", "name": "view_file"}))
        self.statusline(self.status(agent_state="tool_use"))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest"])
        # skipped, and the turn ended: the status line's idle ends the hold, and work after it is reported
        self.statusline(self.status(agent_state="idle"))
        self.statusline(self.status(agent_state="working"))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest", "Stop", "PostToolUse"])

    def test_the_next_model_call_ends_the_question(self):
        self.hook(self.event("PreToolUse", stepIdx=3, toolCall={"id": "q1", "name": "ask_question"}))
        self.hook(self.event("PreInvocation", invocationNum=1, initialNumSteps=5, lastUserInput="ask me"))
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest", "PostToolUse", "PermissionRequest"])

    def test_what_did_not_reach_the_bus_is_told_again(self):
        self.statusline(self.status(agent_state="idle"), env=dict(self.env, DOJO_PORT="1"))
        self.statusline(self.status(agent_state="idle"))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["Stop"])

    def test_each_pane_keeps_its_own_record(self):
        self.statusline(self.status(agent_state="idle"))
        self.statusline(self.status(agent_state="idle"), env=dict(self.env, DOJO_TOKEN="tok-2"))
        self.assertEqual(len([r for r in self.bus.requests if r[0] == "/hook"]), 2)

    def test_states_that_say_nothing_about_the_turn_post_nothing(self):
        for state in ("initializing", "authenticating", "error", None):
            self.statusline(self.status(agent_state=state) if state else self.status())
        self.statusline(self.status(agent_state="reviewing"))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PostToolUse"])

    def test_without_the_field_an_older_agy_never_shows_a_prompt_from_here(self):
        # the field is left out when false; an agy that never sends it leaves the dialog to the screen guard
        self.statusline(self.status(agent_state="tool_use"))
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=False))
        self.assertNotIn("PermissionRequest", [e["hook_event_name"] for e in self.posted()])

    def test_it_prints_one_plain_line_like_the_other_panes(self):
        out = self.statusline(self.status(agent_state="idle"))
        self.assertEqual(out.count("\n"), 1)
        line = out.rstrip("\n")
        self.assertRegex(line, r"^Usage: 5h 99% left, resets at \d\d:\d\d · week 99% left ↻[A-Z][a-z]{2} \d\d:\d\d \| Ctx: 13k / 1000k \| "
                               r"Model: Gemini 3.8 Flash \(High\) \| Thinking: HIGH$")
        self.assertNotIn("\x1b", out, "no colours")

    def test_weekly_reset_uses_its_own_day_and_time(self):
        env = dict(self.env, TZ="UTC")
        now = datetime.datetime.now(datetime.timezone.utc)
        reset = (now + datetime.timedelta(days=2)).replace(hour=15, minute=42, second=0, microsecond=0)
        day = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")[reset.weekday()]
        for source in [{"reset_time": reset.isoformat(), "reset_in_seconds": 10},
                       {"reset_in_seconds": (reset - now).total_seconds()}]:
            week = {"remaining_fraction": 0.0, **source}
            out = self.statusline(self.status(quota={"gemini-weekly": week}), env=env)
            self.assertIn(f"week 0% left ↻{day} 15:42 |", out)
        for source in [{"reset_time": "bad"}, {"reset_in_seconds": -1}, {"reset_in_seconds": 8 * 86400}]:
            week = {"remaining_fraction": 0.10, **source}
            out = self.statusline(self.status(quota={"gemini-weekly": week}), env=env)
            self.assertIn("week 10% left |", out)

    def test_only_zero_remaining_usage_displays_as_zero(self):
        for fraction, shown in [(0, "0%"), (0.004, "<1%"), (0.006, "<1%"), (0.01, "1%")]:
            with self.subTest(fraction=fraction):
                bucket = {"remaining_fraction": fraction}
                line = self.statusline(self.status(quota={"gemini-5h": bucket, "gemini-weekly": bucket}))
                self.assertTrue(line.startswith(f"Usage: 5h {shown} left, resets at n/a · week {shown} left | "), line)

    def test_a_claude_or_gpt_model_shows_the_third_party_quota(self):
        # agy 1.5.9 live, 2026-11-30: Claude and GPT models share the 3p buckets, Gemini models the gemini ones
        quota = {"3p-5h": {"remaining_fraction": 0.79, "reset_in_seconds": 13858},
                 "3p-weekly": {"remaining_fraction": 0.86, "reset_in_seconds": 439368},
                 "gemini-5h": {"remaining_fraction": 1, "reset_in_seconds": 17956},
                 "gemini-weekly": {"remaining_fraction": 0.067, "reset_in_seconds": 240220}}
        for name in ("Claude Opus 5.5 (High)", "GPT-OSS 120B (Medium)"):
            line = self.statusline(self.status(model={"id": name, "display_name": name, "effort": "high"}, quota=quota))
            self.assertRegex(line, r"^Usage: 5h 79% left, resets at \d\d:\d\d · week 86% left ↻[A-Z][a-z]{2} \d\d:\d\d \| ")
        line = self.statusline(self.status(quota=quota))
        self.assertRegex(line, r"^Usage: 5h 100% left, resets at \d\d:\d\d · week 7% left ↻[A-Z][a-z]{2} \d\d:\d\d \| ")

    def test_an_invalid_fraction_cannot_signal_exhaustion(self):
        for fraction in [-1, 2, "NaN"]:
            line = self.statusline(self.status(quota={"gemini-5h": {"remaining_fraction": fraction}}))
            self.assertTrue(line.startswith("Usage: 5h n/a,"), line)

    def test_a_partial_or_broken_payload_still_gives_a_line(self):
        for data in ({}, "not json", "[1]", {"model": None, "quota": {"gemini-5h": {"remaining_fraction": "x"}}}):
            self.assertEqual(self.statusline(data), "Usage: 5h n/a, resets at n/a · week n/a | Ctx: n/a | Model: n/a | Thinking: n/a\n")

    def test_outside_dojo_the_status_line_only_prints(self):
        env = {k: v for k, v in self.env.items() if k != "DOJO_TOKEN"}
        out = self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True), env=env)
        self.assertTrue(out.startswith("Usage: "))
        self.assertEqual(self.bus.requests, [])

    def test_a_bus_that_is_gone_does_not_hold_the_line(self):
        env = dict(self.env, DOJO_PORT="1")
        self.assertTrue(self.statusline(self.status(agent_state="idle"), env=env).startswith("Usage: "))

    # D38: "dojo install" puts Dojo's agy plugin in place (the owner's pick: agy plugin install of a plugin
    # with the hooks and the bus). Never the real agy here: a stand-in on a PATH without it, and the
    # plugin is installed only into a home that has agy's folder, which no other test's home has.

    def agy_home(self, with_gemini=True):
        home = tempfile.mkdtemp()
        os.makedirs(os.path.join(home, ".dojo"))
        shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
        if with_gemini:
            os.makedirs(os.path.join(home, ".gemini"))
        bin_dir = os.path.join(home, "fake-bin")
        os.makedirs(bin_dir)
        stand_in = os.path.join(bin_dir, "agy")
        with open(stand_in, "w") as f:
            f.write('#!/bin/sh\nprintf "%s\\n" "$@" >> "$HOME/agy-calls"\necho "  [ok]    dojo"\n')
        os.chmod(stand_in, 0o755)
        env = {k: v for k, v in self.env.items() if not k.startswith("DOJO_")}
        env.update(HOME=home, PATH=bin_dir + ":/usr/bin:/bin")
        return home, env

    def test_install_puts_the_agy_plugin_in_place(self):
        home, env = self.agy_home()
        try:
            r = subprocess.run([sys.executable, SHIM, "install"], capture_output=True, text=True, env=env, timeout=20)
            self.assertEqual(r.returncode, 0, r.stderr)
            plugin = os.path.join(home, ".dojo", "agy", "dojo")
            with open(os.path.join(home, "agy-calls")) as f:
                self.assertEqual(f.read().splitlines(), ["plugin", "install", plugin])
            self.assertIn("agy plugin install", r.stdout)
            with open(os.path.join(plugin, "plugin.json")) as f:
                self.assertEqual(json.load(f)["name"], "dojo")
            with open(os.path.join(plugin, "hooks.json")) as f:
                hooks = json.load(f)["dojo"]
            command = 'exec python3 "$HOME/.dojo/dojo-mcp.py" hook agy'
            for event in ("SessionStart", "PreInvocation", "Stop"):
                self.assertEqual([h["command"] for h in hooks[event]], [command], event)
            # PreToolUse for the question alone: an answer without a decision would stop any other tool
            self.assertEqual([(g["matcher"], [h["command"] for h in g["hooks"]]) for g in hooks["PreToolUse"]],
                             [("ask_question", [command])])
            self.assertEqual([(g["matcher"], [h["command"] for h in g["hooks"]]) for g in hooks["PostToolUse"]], [("*", [command])])
            with open(os.path.join(plugin, "mcp_config.json")) as f:
                self.assertEqual(json.load(f), {"mcpServers": {"dojo": {"command": "python3",
                                                                       "args": [os.path.join(home, ".dojo", "dojo-mcp.py")]}}})
        finally:
            shutil.rmtree(home)

    def test_install_hands_agy_the_plugin_again_only_when_it_changed(self):
        home, env = self.agy_home()
        try:
            run = lambda: subprocess.run([sys.executable, SHIM, "install"], capture_output=True, text=True, env=env, timeout=20)
            run()
            # what agy plugin install leaves: a copy in agy's own folder
            src = os.path.join(home, ".dojo", "agy", "dojo")
            shutil.copytree(src, os.path.join(home, ".gemini", "config", "plugins", "dojo"))
            r = run()
            self.assertIn("already has Dojo's plugin", r.stdout)
            with open(os.path.join(home, "agy-calls")) as f:
                self.assertEqual(f.read().count("install"), 1, "agy was asked once")
            # a copy that differs (an older Dojo) is replaced
            with open(os.path.join(home, ".gemini", "config", "plugins", "dojo", "hooks.json"), "w") as f:
                f.write("{}")
            run()
            with open(os.path.join(home, "agy-calls")) as f:
                self.assertEqual(f.read().count("install"), 2)
        finally:
            shutil.rmtree(home)

    def test_install_leaves_agy_alone_where_it_is_not_set_up(self):
        home, env = self.agy_home(with_gemini=False)
        try:
            r = subprocess.run([sys.executable, SHIM, "install"], capture_output=True, text=True, env=env, timeout=20)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertFalse(os.path.exists(os.path.join(home, "agy-calls")))
            self.assertFalse(os.path.exists(os.path.join(home, ".dojo", "agy")))
        finally:
            shutil.rmtree(home)

    def test_install_says_so_when_agy_is_not_found(self):
        home, env = self.agy_home()
        os.remove(os.path.join(home, "fake-bin", "agy"))
        try:
            r = subprocess.run([sys.executable, SHIM, "install"], capture_output=True, text=True, env=env, timeout=20)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("agy was not found", r.stdout)
        finally:
            shutil.rmtree(home)

    @unittest.skipUnless(shutil.which("agy"), "agy is not installed here")
    def test_agy_itself_takes_the_plugin(self):
        # agy's own check of the plugin, and an install into a config folder of the test's own
        # (--gemini_dir, which agy's mcp and plugin commands honour); the owner's agy config is not touched
        mod = load_shim()
        folder = tempfile.mkdtemp()
        try:
            plugin = mod.write_agy_plugin(os.path.join(folder, "plugin-src"), os.path.expanduser("~"))
            env = {k: v for k, v in os.environ.items() if not k.startswith("DOJO_")}
            env["BROWSER"] = "/usr/bin/true"
            r = subprocess.run(["agy", "plugin", "validate", "--strict", plugin], capture_output=True, text=True,
                               env=env, timeout=60, stdin=subprocess.DEVNULL)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            gemini = os.path.join(folder, "gemini")
            r = subprocess.run(["agy", "--gemini_dir=" + gemini, "plugin", "install", plugin], capture_output=True,
                               text=True, env=env, timeout=60, stdin=subprocess.DEVNULL)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("hooks", r.stdout)
            self.assertIn("mcpServers", r.stdout)
            self.assertTrue(os.path.exists(os.path.join(gemini, "config", "plugins", "dojo", "hooks.json")))
        finally:
            shutil.rmtree(folder)

    # Live on 2026-11-16: an agy run as a tool inside a Claude pane (agy -p) fired Dojo's plugin, which
    # posted with that pane's DOJO_TOKEN: the Claude pane went idle, running, idle and took agy's model.

    def test_an_agy_run_inside_another_kind_of_pane_tells_the_bus_nothing(self):
        claude = {k: v for k, v in self.env.items() if k not in ("DOJO_HARNESS", "DOJO_AGY_PID", "DOJO_PEER_RULE")}
        claude["DOJO_PANE"] = "claude-1"
        self.assertEqual(self.hook(self.event("SessionStart"), env=claude), {}, "no rule injected")
        self.hook(self.event("PreInvocation", invocationNum=0, initialNumSteps=1, lastUserInput="reply ok"), env=claude)
        self.hook(self.event("Stop", terminationReason="NO_TOOL_CALL"), env=claude)
        out = self.statusline(self.status(agent_state="working"), env=claude)
        self.assertTrue(out.startswith("Usage: "), "the line is still printed")
        self.assertEqual(self.bus.requests, [])
        # agy's question is still let through there: an empty answer would stop the tool
        self.assertEqual(self.hook(self.event("PreToolUse", toolCall={"id": "q", "name": "ask_question"}), env=claude),
                         {"decision": "allow"})

    # The second read of #114: an agy the agy pane's own agent runs (agy -p, through its shell tool) inherits
    # the pane's whole environment, DOJO_HARNESS=agy too, and took the pane's peer rule, moved its state,
    # model and conversation and its question. Only the pane's own agy reports: the one whose pid the launch
    # line put in DOJO_AGY_PID, which runs the shim as its child (a probe on 2026-11-17: agy runs its hook and
    # status-line commands, and its shell tool's, as its own children), or through a shell.

    # Another agy under this one: a process of its own that runs the shim as its child, with all it inherited.
    NESTED = "import subprocess, sys; sys.exit(subprocess.run(sys.argv[1:]).returncode)"

    def nested(self, args, stdin, through_shell=False):
        inner = [sys.executable, SHIM] + args
        if through_shell:
            inner = ["/bin/sh", "-c", '"$0" "$@"; exit $?'] + inner
        r = subprocess.run([sys.executable, "-c", self.NESTED] + inner, input=stdin, capture_output=True, text=True,
                           env=self.env, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def test_an_agy_run_inside_the_agy_pane_tells_the_bus_nothing(self):
        for through_shell in (False, True):
            def hook(event):
                return json.loads(self.nested(["hook", "agy"], json.dumps(event), through_shell))
            self.assertEqual(hook(self.event("SessionStart")), {}, "no rule injected")
            self.assertEqual(hook(self.event("PreInvocation", invocationNum=0, lastUserInput="summarize foo")), {})
            # its question is let through, as anywhere, and is not the pane's
            self.assertEqual(hook(self.event("PreToolUse", toolCall={"id": "q", "name": "ask_question"})), {"decision": "allow"})
            hook(self.event("Stop", terminationReason="NO_TOOL_CALL"))
            out = self.nested(["statusline", "agy"], json.dumps(self.status(agent_state="working")), through_shell)
            self.assertTrue(out.startswith("Usage: "), "the line is still printed")
            self.assertEqual(self.bus.requests, [], "through a shell: %s" % through_shell)
        # the pane's own agy goes on as before: it reports work, which a question of the nested one's would hold
        self.statusline(self.status(agent_state="working"))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PostToolUse"])

    def test_the_panes_own_agy_reports_through_a_shell_too(self):
        # agy may run a command through a shell that does not exec it: the shell's parent is the pane's agy
        r = subprocess.run(["/bin/sh", "-c", '"$0" "$@"; exit $?', sys.executable, SHIM, "hook", "agy"],
                           input=json.dumps(self.event("SessionStart")), capture_output=True, text=True, env=self.env, timeout=20)
        self.assertEqual(json.loads(r.stdout), {"injectSteps": [{"systemMessage": {"systemMessage": self.RULE}}]})
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["SessionStart"])

    def test_without_the_pid_of_the_panes_agy_nothing_is_reported(self):
        # a launch line from before (DOJO_HARNESS only), or a pid that is not the caller's: nothing, as outside
        for pid in (None, "", "not-a-pid", str(os.getppid())):
            env = dict(self.env)
            if pid is None:
                del env["DOJO_AGY_PID"]
            else:
                env["DOJO_AGY_PID"] = pid
            self.assertEqual(self.hook(self.event("SessionStart"), env=env), {}, pid)
            self.statusline(self.status(agent_state="working"), env=env)
        self.assertEqual(self.bus.requests, [])

    # D39 (an outside read at 9e022af): a confirmation dialog is up, the status line has put the pane at
    # prompt, and another tool agy runs meanwhile reports through its hooks: the pane went back to running
    # until the next status-line refresh put it at prompt again, a second prompt for the same dialog.

    def test_another_tools_hooks_while_a_confirmation_waits_leave_the_pane_at_prompt(self):
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True))
        self.hook(self.event("PreToolUse", toolCall={"id": "call_2", "name": "view_file"}))
        self.hook(self.event("PostToolUse", toolCall={"id": "call_2", "name": "view_file"}))
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest"])
        # the owner answered: the status line no longer says pending, and the work goes on
        self.statusline(self.status(agent_state="tool_use"))
        self.assertEqual([e["hook_event_name"] for e in self.posted()], ["PermissionRequest", "PostToolUse"])

    def test_a_confirmation_ends_with_its_turn(self):
        # the second read of #116: the turn ends with the dialog's flag still set (no status-line refresh in
        # between), and the next turn's prompt and work were held against it
        self.statusline(self.status(agent_state="tool_use", tool_confirmation_pending=True))
        self.hook(self.event("Stop", terminationReason="NO_TOOL_CALL"))
        self.hook(self.event("PreInvocation", invocationNum=0, lastUserInput="next"))
        self.hook(self.event("PostToolUse", toolCall={"id": "call_3", "name": "view_file"}))
        self.assertEqual([e["hook_event_name"] for e in self.posted()],
                         ["PermissionRequest", "Stop", "UserPromptSubmit", "PostToolUse"])

    def test_what_the_agy_pane_posts_says_it_is_agys(self):
        self.hook(self.event("Stop"))
        self.statusline(self.status(agent_state="working"))
        self.assertEqual([e.get("harness") for e in self.posted()], ["agy", "agy"])

    def test_claude_and_codex_hooks_are_as_before(self):
        # The differential: `dojo hook` with no harness named posts the event as it came and prints nothing,
        # which Claude Code would otherwise read as context for its session.
        event = {"hook_event_name": "SessionStart", "session_id": "s", "model": "m"}
        r = subprocess.run([sys.executable, SHIM, "hook"], input=json.dumps(event), capture_output=True, text=True,
                           env=self.env, timeout=20)
        self.assertEqual((r.returncode, r.stdout), (0, ""))
        self.assertEqual(self.posted(), [event])



class ServerRobustness(unittest.TestCase):
    def test_bad_arguments_get_errors_and_the_server_lives_on(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp_srv", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        lines = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "read", "arguments": {"pane": "x", "lines": [5]}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "send", "arguments": "{\"pane\": \"x\"}"}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": ["send"]}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "read", "arguments": {"pane": "x", "lines": 1e400}}},
            {"jsonrpc": "2.0", "id": 5, "method": "ping"},
        ]
        out = io.StringIO()
        mod.serve(stdin=io.StringIO("".join(json.dumps(l) + "\n" for l in lines)), stdout=out)
        replies = [json.loads(l) for l in out.getvalue().splitlines()]
        self.assertEqual([r["id"] for r in replies], [1, 2, 3, 4, 5])
        for r in replies[:4]:
            self.assertIn("error", r, r)
            self.assertIn(r["error"]["code"], (-32602, -32603), r)
        self.assertEqual(replies[4].get("result"), {})


class OldNameMigration(unittest.TestCase):
    OLD = """[projects."/x"]
trust_level = "trusted"

# Xyntetik Harness Supervisor: bus tools and state hooks (added by "xhs install")
[mcp_servers.xhs]
command = "sh"
args = ["-c", "exec python3 \\"$HOME/.xhs/xhs-mcp.py\\""]
env_vars = ["XHS_TOKEN", "XHS_PORT", "XHS_PANE"]

[[hooks.SessionStart]]
[[hooks.SessionStart.hooks]]
type = "command"
command = "python3 \\"$HOME/.xhs/xhs-mcp.py\\" hook"
timeout = 5

[[hooks.Stop]]
[[hooks.Stop.hooks]]
type = "command"
command = "python3 \\"$HOME/.xhs/xhs-mcp.py\\" hook"
timeout = 5

[[hooks.Stop]]
[[hooks.Stop.hooks]]
type = "command"
command = "say done"
timeout = 5

[features]
x = true
"""

    def test_install_replaces_the_old_block_and_keeps_the_rest(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.makedirs(os.path.join(home, ".codex"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w") as f:
                f.write(self.OLD)
            out = io.StringIO()
            self.assertEqual(mod.install(home=home, out=out, windows=False), 0)
            text = read_file(config)
            self.assertNotIn("xhs", text)
            self.assertNotIn("Harness Supervisor", text)
            self.assertIn('[projects."/x"]', text)
            self.assertIn("say done", text)
            parsed = tomllib.loads(text)
            self.assertEqual(list(parsed["mcp_servers"]), ["dojo"])
            self.assertEqual(parsed["features"], {"x": True})
            self.assertEqual(len(parsed["hooks"]["Stop"]), 2)
            self.assertEqual(len(parsed["hooks"]["Interrupt"]), 1)
            self.assertEqual(read_file(config + ".before-dojo"), self.OLD)
            self.assertIn("removed the old xhs block", out.getvalue())
            # A second install leaves the file alone.
            out = io.StringIO()
            mod.install(home=home, out=out, windows=False)
            self.assertEqual(read_file(config), text)

    MIXED = (
        "# my fast profile\r\n"
        "[profiles.fast]\r\n"
        "model = \"x\"\r\n"
        "\r\n"
        "# Xyntetik Harness Supervisor: bus tools and state hooks (added by \"xhs install\")\r\n"
        "[mcp_servers.xhs]\r\n"
        "command = \"sh\"\r\n"
        "args = [\"-c\", \"exec python3 \\\"$HOME/.xhs/xhs-mcp.py\\\"\"]\r\n"
        "\r\n"
        "[mcp_servers.xhs.env]\r\n"
        "X = \"1\"\r\n"
        "\r\n"
        "[[hooks.Stop]]\r\n"
        "[[hooks.Stop.hooks]]\r\n"
        "type = \"command\"\r\n"
        "command = \"python3 \\\"$HOME/.xhs/xhs-mcp.py\\\" hook\"\r\n"
        "timeout = 5\r\n"
        "[[hooks.Stop.hooks]]\r\n"
        "type = \"command\"\r\n"
        "command = \"say done\"\r\n"
        "timeout = 5\r\n"
        "\r\n"
        "# the owner's own table\r\n"
        "  [features]\r\n"
        "  x = true\r\n"
    )

    def test_table_lines_inside_strings_and_inline_comments_on_the_header(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp4", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        tricky = (
            '[notes]\n'
            'example = """\n'
            'an example that mentions\n'
            '[mcp_servers.xhs]\n'
            'in a string\n'
            '"""\n'
            "\n"
            '# Xyntetik Harness Supervisor: bus tools and state hooks (added by "xhs install")\n'
            '[mcp_servers.xhs]  # the old one\n'
            'command = "sh"\n'
            'args = ["-c", "exec python3 \\"$HOME/.xhs/xhs-mcp.py\\""]\n'
            "\n"
            "[[hooks.Stop]]\n"
            "[[hooks.Stop.hooks]]\n"
            'type = "command"\n'
            'command = "python3 \\"$HOME/.xhs/xhs-mcp.py\\" hook"\n'
            "timeout = 5\n"
        )
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.makedirs(os.path.join(home, ".codex"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w") as f:
                f.write(tricky)
            self.assertEqual(mod.install(home=home, out=io.StringIO(), windows=False), 0)
            text = read_file(config)
            parsed = tomllib.loads(text)
            self.assertIn("[mcp_servers.xhs]\nin a string", parsed["notes"]["example"], "the string is untouched")
            self.assertEqual(list(parsed["mcp_servers"]), ["dojo"], "the real old table, inline comment and all, is gone")
            self.assertNotIn("xhs-mcp.py", text)

    def test_a_top_level_multiline_string_that_names_the_old_table_survives(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp5", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        top = (
            'developer_instructions = """\n'
            'When asked about the bus, mention that the old table was\n'
            '[mcp_servers.xhs]\n'
            'and is gone now.\n'
            '"""\n'
            "\n" + self.OLD[self.OLD.index("# Xyntetik"):]
        )
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.makedirs(os.path.join(home, ".codex"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w") as f:
                f.write(top)
            self.assertEqual(mod.install(home=home, out=io.StringIO(), windows=False), 0)
            parsed = tomllib.loads(read_file(config))
            self.assertIn("[mcp_servers.xhs]\nand is gone now.", parsed["developer_instructions"])
            self.assertEqual(list(parsed["mcp_servers"]), ["dojo"])

    def test_an_escaped_triple_quote_does_not_end_the_string(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp6", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        top = (
            'developer_instructions = """\n'
            'Quote blocks look like \\""" in this file.\n'
            'An example table:\n'
            '[notes.example]\n'
            'x = 1\n'
            '"""\n'
            "\n" + self.OLD[self.OLD.index("# Xyntetik"):]
        )
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.makedirs(os.path.join(home, ".codex"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w") as f:
                f.write(top)
            self.assertEqual(mod.install(home=home, out=io.StringIO(), windows=False), 0)
            parsed = tomllib.loads(read_file(config))
            self.assertIn("[notes.example]\nx = 1", parsed["developer_instructions"])
            self.assertNotIn("notes", parsed)
            self.assertEqual(list(parsed["mcp_servers"]), ["dojo"])

    def test_migration_ignores_quote_sequences_in_comments_and_other_strings(self):
        mod = load_shim()
        samples = [
            'model = "x" # a triple quote """\n',
            "note = 'a triple quote \"\"\" is literal'\n",
            'note = "three apostrophes \'\'\' are ordinary text"\n',
            'note = """A literal \'\'\' inside a basic string.\nStill text.\n"""\n',
            'note = """\n# Xyntetik Harness Supervisor is part of this value.\n"""\n',
            'matrix = [\n [1, 2], # """\n [3, 4]\n]\n',
        ]
        for sample in samples:
            with self.subTest(sample=sample):
                original = sample + self.OLD
                expected = tomllib.loads(original)
                migrated = tomllib.loads(mod.without_old_block(original) + mod.codex_block())
                for key, value in tomllib.loads(sample).items():
                    self.assertEqual(migrated.get(key), value)
                self.assertEqual(list(migrated["mcp_servers"]), ["dojo"])
                self.assertEqual(migrated["projects"], expected["projects"])

    def test_install_uses_real_tables_and_preserves_the_original_backup(self):
        mod = load_shim()
        for spelling in ("[mcp_servers.xhs]", '[mcp_servers."xhs"]'):
            with self.subTest(spelling=spelling), tempfile.TemporaryDirectory() as home:
                root = os.path.join(home, ".dojo")
                os.makedirs(root)
                shutil.copy(SHIM, os.path.join(root, "dojo-mcp.py"))
                os.makedirs(os.path.join(home, ".codex"))
                config = os.path.join(home, ".codex", "config.toml")
                original = ('developer_instructions = """\n'
                            '[mcp_servers.xhs] and [mcp_servers.dojo] are examples.\n'
                            '"""\n' + self.OLD.replace("[mcp_servers.xhs]", spelling))
                with open(config, "w") as f:
                    f.write(original)
                for _ in range(2):
                    self.assertEqual(mod.install(home=home, out=io.StringIO(), windows=False), 0)
                    with open(config) as f:
                        parsed = tomllib.loads(f.read())
                    self.assertEqual(list(parsed["mcp_servers"]), ["dojo"])
                    with open(config + ".before-dojo") as f:
                        self.assertEqual(f.read(), original)

    def test_unicode_escaped_table_keys_do_not_consume_neighboring_tables(self):
        mod = load_shim()
        original = ('[mcp_servers.xhs]\ncommand = "sh"\n'
                    '[features."\\U00000078"]\nenabled = true\n'
                    '[projects."a]b"]\ntrust_level = "trusted"\n')
        migrated = tomllib.loads(mod.without_old_block(original) + mod.codex_block())
        self.assertEqual(migrated["features"], tomllib.loads(original)["features"])
        self.assertEqual(migrated["projects"], tomllib.loads(original)["projects"])
        escaped_old = '[mcp_servers."\\U00000078hs"]\ncommand = "sh"\n'
        self.assertNotIn("xhs", tomllib.loads(mod.without_old_block(escaped_old) + mod.codex_block())["mcp_servers"])

    def test_top_level_settings_before_the_old_block_survive(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp3", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        top = 'model = "gpt-x"\napproval_policy = "never"\n\n' + self.OLD[self.OLD.index("# Xyntetik"):]
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.makedirs(os.path.join(home, ".codex"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w") as f:
                f.write(top)
            self.assertEqual(mod.install(home=home, out=io.StringIO(), windows=False), 0)
            parsed = tomllib.loads(read_file(config))
            self.assertEqual(parsed["model"], "gpt-x")
            self.assertEqual(parsed["approval_policy"], "never")
            self.assertEqual(list(parsed["mcp_servers"]), ["dojo"])

    def test_a_mixed_hook_group_subtables_comments_and_line_endings_survive(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("dojo_mcp2", SHIM)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".dojo"))
            shutil.copy(SHIM, os.path.join(home, ".dojo", "dojo-mcp.py"))
            os.makedirs(os.path.join(home, ".codex"))
            config = os.path.join(home, ".codex", "config.toml")
            with open(config, "w", newline="") as f:
                f.write(self.MIXED)
            self.assertEqual(mod.install(home=home, out=io.StringIO(), windows=False), 0)
            with open(config, newline="") as f:
                text = f.read()
            parsed = tomllib.loads(text)
            self.assertEqual(list(parsed["mcp_servers"]), ["dojo"])
            self.assertNotIn("xhs", text)
            self.assertEqual([h["hooks"][0]["command"] for h in parsed["hooks"]["Stop"] if "say done" in h["hooks"][0]["command"]], ["say done"])
            self.assertEqual(len(parsed["hooks"]["Stop"]), 2, "the owner's Stop hook and ours")
            self.assertIn("# my fast profile\r\n[profiles.fast]", text)
            self.assertIn("# the owner's own table\r\n  [features]", text)
            self.assertEqual(parsed["features"], {"x": True}, "an indented table after the old block survives")
            self.assertIn("\r\n", text, "line endings kept")
            with open(config + ".before-dojo", "rb") as f:
                self.assertEqual(f.read(), self.MIXED.encode())



class AuditTest(unittest.TestCase):
    """dojo audit reads ~/.dojo/audit as the app writes it: JSON lines, each with the hash of the one before."""

    def setUp(self):
        self.m = load_shim()
        self.home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.home)
        self.folder = os.path.join(self.home, ".dojo", "audit")
        os.makedirs(self.folder)

    def write(self, day, entries, prev="0" * 64):
        """Writes the entries as the app would, chained from `prev`; returns the last line's hash."""
        with open(os.path.join(self.folder, day + ".jsonl"), "wb") as fh:
            for e in entries:
                line = json.dumps(dict(e, prev=prev), sort_keys=True, separators=(",", ":")).encode()
                fh.write(line + b"\n")
                prev = hashlib.sha256(line).hexdigest()
        return prev

    def test_recover_only_interrupted_messages_without_replay(self):
        def row(op, **fields):
            return dict({"desktop": "crashed", "pid": 2147483647, "op": op, "pane": "b"}, **fields)

        def queued(key, **fields):
            return row("send", message_id=key, text="approve this", outcome="queued", **fields)

        self.write("2026-11-09", [
            queued("q1"), queued("q1"), queued("q2"), row("paste", message_ids=["q2"]),
            row("paste", message_ids=["q3"]), row("deliver", message_ids=["q3"]), queued("q3"),
            row("paste", message_ids=["q4"]), row("send", message_id="q4", outcome="delivered"),
            queued("q5"), row("drop", message_ids=["q5"]), queued("q6", pane="other"),
            queued("q7", desktop="done"), row("desktop-stop", desktop="done"),
            queued("q8", desktop="live", pid=os.getpid()), queued("q9", action="compact"),
            row("paste", message_ids=["q10"]), queued("q11", **{"from": "a\x1b[2J"}),
        ])
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(self.m.recover(["--pane", "b"], out, err, home=self.home), 0)
        lines = out.getvalue().splitlines()
        self.assertEqual([line.split()[:2] for line in lines], [
            ["queued", "q1"], ["uncertain", "q2"], ["uncertain", "q4"],
            ["uncertain", "q10"], ["queued", "q11"]])
        self.assertNotIn("approve", out.getvalue())
        self.assertNotIn("\x1b", out.getvalue())

    def test_recover_refuses_damaged_history(self):
        self.write("2026-11-09", [{"op": "open"}])
        self.write("2026-11-10", [{"op": "send"}])
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(self.m.recover([], out, err, home=self.home), 1)
        self.assertEqual(out.getvalue(), "")
        self.assertIn("chain breaks", err.getvalue())

    def run_audit(self, *argv, now=None):
        out, err = io.StringIO(), io.StringIO()
        code = self.m.audit(list(argv), out, err, home=self.home, now=now)
        return code, out.getvalue(), err.getvalue()

    def test_prints_every_line_with_a_sends_text_and_checks_the_chain(self):
        last = self.write("2026-11-09", [
            {"time": "2026-11-09T22:00:00.000Z", "op": "open", "pane": "claude-1", "kind": "claude", "posture": "prompts"},
        ])
        self.write("2026-11-10", [
            {"time": "2026-11-10T14:35:12.250Z", "op": "send", "from": "claude-1", "pane": "codex-1",
             "outcome": "delivered", "chars": 20, "text": "please review\nthe diff"},
            {"time": "2026-11-10T14:35:13.000Z", "op": "read", "from": "codex-1", "pane": "claude-1", "outcome": "ok",
             "lines": 40},
            {"time": "2026-11-10T14:36:00.000Z", "op": "pane-state", "pane": "codex-1", "state": "running",
             "was": "prompt", "owner_keys": True},
        ], prev=last)
        code, out, err = self.run_audit()
        self.assertEqual(code, 0, err)
        self.assertEqual(out.splitlines(), [
            "2026-11-09 22:00:00Z open         claude-1 (kind claude, posture prompts)",
            "2026-11-10 14:35:12Z send         claude-1 -> codex-1 delivered (chars 20)",
            "    please review",
            "    the diff",
            "2026-11-10 14:35:13Z read         codex-1 -> claude-1 ok (lines 40)",
            "2026-11-10 14:36:00Z pane-state   codex-1 (owner_keys true, state running, was prompt)",
        ])

    def test_by_type(self):
        # D21.5: the record keeps a typed send's type and fields beside its text; --type picks them out
        self.write("2026-11-10", [
            {"time": "2026-11-10T10:00:00.000Z", "op": "send", "from": "a", "pane": "b", "outcome": "delivered", "text": "free"},
            {"time": "2026-11-10T11:00:00.000Z", "op": "send", "from": "a", "pane": "b", "outcome": "delivered",
             "type": "report", "fields": {"repo": "r", "pr": "1"}, "text": "report r #1\n  repo: r\n  pr: 1"},
        ])
        code, out, err = self.run_audit("--type", "report")
        self.assertEqual(code, 0, err)
        self.assertEqual(out.splitlines(), [
            "2026-11-10 11:00:00Z send         a -> b delivered (type report)",
            "    report r #1",
            "      repo: r",
            "      pr: 1",
        ])

    def test_by_pane_and_by_time(self):
        self.write("2026-11-10", [
            {"time": "2026-11-10T10:00:00.000Z", "op": "send", "from": "a", "pane": "b", "outcome": "delivered", "text": "x"},
            {"time": "2026-11-10T13:00:00.000Z", "op": "deliver", "pane": "c", "senders": ["a"], "messages": 1},
            {"time": "2026-11-10T14:00:00.000Z", "op": "panes", "from": "c", "outcome": "ok"},
        ])
        _, out, _ = self.run_audit("--pane", "b")
        self.assertEqual(len(out.splitlines()), 2)  # the send and its text
        _, out, _ = self.run_audit("--pane", "a")
        self.assertIn("deliver", out)               # a sender of a delivery
        now = datetime.datetime(2026, 11, 10, 14, 30, tzinfo=datetime.timezone.utc).timestamp()
        _, out, _ = self.run_audit("--since", "2h", now=now)
        self.assertEqual([l.split()[2] for l in out.splitlines()], ["deliver", "panes"])
        _, out, _ = self.run_audit("--since", "2026-11-10T13:30")
        self.assertEqual([l.split()[2] for l in out.splitlines()], ["panes"])
        code, _, err = self.run_audit("--since", "yesterday")
        self.assertEqual(code, 2)
        self.assertIn("--since takes", err)

    def test_a_removed_or_changed_line_breaks_the_chain(self):
        self.write("2026-11-10", [
            {"time": "2026-11-10T10:00:00.000Z", "op": "panes", "from": "a", "outcome": "ok"},
            {"time": "2026-11-10T10:00:01.000Z", "op": "send", "from": "a", "pane": "b", "outcome": "delivered", "text": "x"},
            {"time": "2026-11-10T10:00:02.000Z", "op": "panes", "from": "a", "outcome": "ok"},
        ])
        path = os.path.join(self.folder, "2026-11-10.jsonl")
        with open(path, "rb") as fh:
            lines = fh.read().split(b"\n")
        with open(path, "wb") as fh:
            fh.write(b"\n".join([lines[0], lines[2], b""]))
        code, out, err = self.run_audit()
        self.assertEqual(code, 1)
        self.assertIn("2026-11-10.jsonl:2: the chain breaks here", err)
        self.assertEqual(len(out.splitlines()), 2)  # what is there is still shown
        with open(path, "wb") as fh:
            fh.write(b"\n".join([lines[0], lines[1].replace(b'"x"', b'"y"'), lines[2], b""]))
        code, _, err = self.run_audit()
        self.assertEqual(code, 1)
        self.assertIn("2026-11-10.jsonl:3: the chain breaks here", err)

    def test_no_record_yet(self):
        shutil.rmtree(self.folder)
        code, out, err = self.run_audit()
        self.assertEqual((code, out), (0, ""))
        self.assertIn("no bus record", err)

    def test_the_writer_lock_is_never_a_record(self):
        path = os.path.join(self.folder, ".writer.lock")
        with open(path, "wb") as fh:
            fh.write(b"not a record\n")
        code, out, err = self.run_audit()
        self.assertEqual((code, out), (0, ""))
        self.assertIn("no bus record", err)
        self.write("2026-11-10", [{"op": "panes"}])
        code, out, err = self.run_audit()
        self.assertEqual(code, 0, err)
        self.assertEqual(len(out.splitlines()), 1)
        self.assertNotIn("not a record", out + err)
        self.assertNotIn(".writer.lock", out + err)
        with open(path, "rb") as fh:
            self.assertEqual(fh.read(), b"not a record\n")

    def test_a_fork_names_the_earlier_line_and_leaves_the_record_alone(self):
        first = self.write("2026-11-10", [{"op": "first"}])
        path = os.path.join(self.folder, "2026-11-10.jsonl")
        with open(path, "ab") as fh:
            prev = first
            for op in ("second", "third", "resumed"):
                raw = json.dumps({"op": op, "prev": first if op == "resumed" else prev}, sort_keys=True).encode()
                fh.write(raw + b"\n")
                prev = hashlib.sha256(raw).hexdigest()
        with open(path, "rb") as fh:
            before = fh.read()
        code, out, err = self.run_audit()
        self.assertEqual(code, 1)
        self.assertEqual(len(out.splitlines()), 4)
        self.assertIn("2026-11-10.jsonl:4: the chain breaks here", err)
        self.assertIn("prev points back to 2026-11-10.jsonl:1", err)
        self.assertIn("possible second writer or reordered lines", err)
        with open(path, "rb") as fh:
            self.assertEqual(fh.read(), before)

    def test_the_cli_runs_it_without_a_bus(self):
        self.write("2026-11-10", [{"time": "2026-11-10T10:00:00.000Z", "op": "panes", "from": "a", "outcome": "ok"}])
        env = dict(os.environ, HOME=self.home)
        env.pop("DOJO_TOKEN", None)
        r = subprocess.run([sys.executable, SHIM, "audit"], capture_output=True, text=True, env=env, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("panes", r.stdout)


if __name__ == "__main__":
    unittest.main()


class CutShortBus:
    """A bus whose answer ends before its Content-Length says: the app quit while it answered."""

    def __init__(self):
        import socketserver

        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                length = 0
                while True:
                    line = self.rfile.readline()
                    if line.lower().startswith(b"content-length:"):
                        length = int(line.split(b":", 1)[1])
                    if line in (b"\r\n", b"\n", b""):
                        break
                self.rfile.read(length)
                self.wfile.write(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{\"pa")

        self.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class HardeningSweep(unittest.TestCase):
    """D49: what a sweep of the shim found. Each test failed before its fix."""

    def setUp(self):
        self.bus = FakeBus()
        self.env = {"DOJO_TOKEN": "tok-1", "DOJO_PORT": str(self.bus.port)}

    def tearDown(self):
        self.bus.close()

    def cli(self, *argv, stdin=""):
        out, err = io.StringIO(), io.StringIO()
        saved = dict(os.environ)
        os.environ.update(self.env)
        try:
            return load_shim().cli(list(argv), out=out, err=err, stdin=io.StringIO(stdin)), out.getvalue(), err.getvalue()
        finally:
            os.environ.clear()
            os.environ.update(saved)

    def hooks(self):
        return [body for path, _, body in self.bus.requests if path == "/hook"]

    # D51: a hook event larger than the bus takes (1 MiB) never reached it, so the pane's state was not told.

    def test_a_hook_with_a_large_tool_result_still_reaches_the_bus(self):
        event = {"hook_event_name": "PostToolUse", "session_id": "s-1", "tool_name": "Read",
                 "tool_input": {"file_path": "/big"}, "tool_response": "x" * (2 << 20)}
        code, _, _ = self.cli("hook", stdin=json.dumps(event))
        self.assertEqual(code, 0)
        self.assertEqual(self.hooks(), [{"hook_event_name": "PostToolUse", "session_id": "s-1", "tool_name": "Read"}])

    def test_a_hook_never_posts_more_than_the_bus_takes(self):
        # a prompt larger than the limit: the state still goes, without the prompt (the bus then proves nothing by it)
        event = {"hook_event_name": "UserPromptSubmit", "session_id": "s-1", "prompt": "p" * (3 << 20)}
        self.cli("hook", stdin=json.dumps(event))
        self.assertEqual(self.hooks(), [{"hook_event_name": "UserPromptSubmit", "session_id": "s-1"}])

    def test_an_ordinary_hook_goes_as_it_came_apart_from_the_tool_payload(self):
        event = {"hook_event_name": "UserPromptSubmit", "session_id": "s-1", "prompt": "hello", "model": "m",
                 "transcript_path": "/t", "notification_type": "n", "something_new": {"a": 1}}
        self.cli("hook", stdin=json.dumps(event))
        self.assertEqual(self.hooks(), [event])

    # D52: an answer cut short, or a port that is no number, came out as a Python traceback.

    def test_an_answer_cut_short_is_a_refusal_in_words(self):
        cut = CutShortBus()
        self.addCleanup(cut.close)
        self.env["DOJO_PORT"] = str(cut.port)
        code, _, err = self.cli("panes")
        self.assertEqual(code, 1)
        self.assertIn("dojo: bus answer", err)
        self.assertIn("may have been taken", err)  # the request went out: not "not reachable"

    def test_the_last_resort_keeps_every_field_the_bus_reads_but_the_prompt(self):
        event = {"hook_event_name": "Stop", "session_id": "s-1", "transcript_path": "/t", "model": "m",
                 "something_huge": "h" * (2 << 20), "prompt": "p"}
        self.cli("hook", stdin=json.dumps(event))
        self.assertEqual(self.hooks(), [{"hook_event_name": "Stop", "session_id": "s-1", "model": "m",
                                         "transcript_path": "/t"}])

    def test_a_port_that_is_no_number_is_a_refusal_in_words(self):
        self.env["DOJO_PORT"] = "seven"
        code, _, err = self.cli("state", "codex-1")
        self.assertEqual(code, 1)
        self.assertIn("dojo: bus not reachable", err)

    def test_the_mcp_tool_says_so_too(self):
        cut = CutShortBus()
        self.addCleanup(cut.close)
        saved = dict(os.environ)
        os.environ.update(self.env, DOJO_PORT=str(cut.port))
        try:
            reply = load_shim().handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                        "params": {"name": "state", "arguments": {"pane": "codex-1"}}})
        finally:
            os.environ.clear()
            os.environ.update(saved)
        self.assertTrue(reply["result"]["isError"])

    # D53: a record line that is an object with fields of another kind stopped dojo audit with a traceback.

    def test_audit_prints_a_line_whose_fields_are_not_text(self):
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home)
        folder = os.path.join(home, ".dojo", "audit")
        os.makedirs(folder)
        first = json.dumps({"time": "2026-11-17T10:00:00Z", "op": "send", "from": "a", "pane": "b", "text": "hi"})
        second = json.dumps({"prev": hashlib.sha256(first.encode()).hexdigest(), "time": 5, "op": 7, "from": 3,
                             "pane": None, "outcome": 404, "senders": 9, "extra": [1, 2], "text": "odd"})
        with open(os.path.join(folder, "2026-11-17.jsonl"), "w") as f:
            f.write(first + "\n" + second + "\n")
        shim = load_shim()
        for argv in ([], ["--since", "2026-11-17T09:00"], ["--pane", "b"]):
            out, err = io.StringIO(), io.StringIO()
            self.assertEqual(shim.audit(argv, out, err, home=home), 0, err.getvalue())
            self.assertIn("hi", out.getvalue())
        out = io.StringIO()
        shim.audit([], out, io.StringIO(), home=home)
        self.assertIn("odd", out.getvalue())
