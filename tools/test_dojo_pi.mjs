// The editor clears on actual submissions, including commands handled before pi's input event.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import dojo, { modelLimits } from './dojo-pi.ts';

class Editor {
  text = '';
  onSubmit;
  getText() { return this.text; }
  setText(text) { this.text = text; }
  submit() {
    const text = this.text;
    this.text = '';
    return this.onSubmit?.(text);
  }
}

test('reports actual editor submissions, including local commands, once', async () => {
  const originalFetch = globalThis.fetch;
  const originalToken = process.env.DOJO_TOKEN;
  process.env.DOJO_TOKEN = 'test-token';
  const requests = [], handlers = new Map();
  globalThis.fetch = async (url, options) => {
    if (url.endsWith('/models')) return { json: async () => ({ data: [] }) };
    requests.push(JSON.parse(options.body));
    return {};
  };
  try {
    await dojo({ on: (name, handler) => handlers.set(name, handler) });
    let factory = () => new Editor(), editor;
    const ui = {
      getEditorComponent: () => factory,
      setEditorComponent: (next) => {
        factory = next;
        editor = factory({}, {}, {});
        // Pi assigns its handler AFTER invoking the editor factory.
        editor.onSubmit = function (text) {
          assert.equal(this, editor, 'preserve the callback receiver');
          if (text === 'startup') editor.setText(text);
        };
      },
      notify() {},
    };
    const ctx = { hasUI: true, ui };
    await handlers.get('session_start')({}, ctx);
    assert.ok(editor, 'install a submission observer on the actual editor');
    requests.length = 0;
    editor.setText('/session');
    await editor.submit();
    assert.deepEqual(requests.map(r => r.hook_event_name), ['UserInputSubmitted']);
    requests.length = 0;
    editor.setText('filename completion'); // accepting a completion does not call onSubmit
    assert.equal(requests.length, 0);
    editor.setText('startup');
    await editor.submit();
    assert.equal(requests.length, 0, 'startup can restore the unsent text');
    editor.setText('prompt');
    await editor.submit();
    await handlers.get('agent_start')({}, ctx);
    assert.deepEqual(requests.map(r => r.hook_event_name), ['UserInputSubmitted', 'UserPromptSubmit']);
    const installed = factory;
    await handlers.get('session_start')({}, ctx);
    assert.equal(factory, installed, 'do not stack wrappers on session changes');
  } finally {
    globalThis.fetch = originalFetch;
    if (originalToken === undefined) delete process.env.DOJO_TOKEN;
    else process.env.DOJO_TOKEN = originalToken;
  }
});

test('a served model gets the context the server runs at, not the old default', async () => {
  // Runner's model list (after its context_window field) is taken as it is.
  assert.deepEqual(modelLimits({ id: 'a', context_window: 16384 }, 0), { contextWindow: 16384, maxTokens: 4096 });
  // llama.cpp lists no context: the server's /props answer wins over the trained context.
  assert.deepEqual(modelLimits({ id: 'b', meta: { n_ctx_train: 262144 } }, 131072), { contextWindow: 131072, maxTokens: 16384 });
  // No /props answer: the trained context; nothing at all: the old default.
  assert.deepEqual(modelLimits({ id: 'c', meta: { n_ctx_train: 262144 } }, 0), { contextWindow: 262144, maxTokens: 16384 });
  assert.deepEqual(modelLimits({ id: 'd' }, 0), { contextWindow: 32768, maxTokens: 8192 });
  // A stated output limit is kept.
  assert.equal(modelLimits({ id: 'e', context_length: 8192, max_tokens: 1024 }, 0).maxTokens, 1024);

  // The extension asks /props once, only when the list leaves the context out, and registers what it found.
  const originalFetch = globalThis.fetch;
  const urls = [];
  globalThis.fetch = async (url) => {
    urls.push(String(url));
    if (String(url).endsWith('/v1/models')) return { json: async () => ({ data: [{ id: 'kolibri' }, { id: 'other' }] }) };
    if (String(url).endsWith('/props')) return { json: async () => ({ default_generation_settings: { n_ctx: 262144 } }) };
    return {};
  };
  try {
    let registered;
    await dojo({ on() {}, registerProvider: (_name, provider) => { registered = provider; } });
    assert.equal(urls.filter(u => u.endsWith('/props')).length, 1, 'one /props call for the whole list');
    assert.ok(urls.some(u => u.endsWith('8080/props')), '/props sits above /v1');
    assert.deepEqual(registered.models.map(m => [m.contextWindow, m.maxTokens]), [[262144, 16384], [262144, 16384]]);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('pi registers only contexts with room after its effective compaction settings', async () => {
  const { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } = await import('node:fs');
  const { join } = await import('node:path');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'dojo-pi-'));
  const previous = { fetch, error: console.error, cwd: process.cwd(), dir: process.env.PI_CODING_AGENT_DIR };
  const notices = [];
  try {
    process.chdir(root);
    process.env.PI_CODING_AGENT_DIR = join(root, 'agent');
    mkdirSync('agent');
    mkdirSync('.pi');
    console.error = (msg) => notices.push(msg);
    globalThis.fetch = async () => ({ json: async () => ({ data: [
      { id: 'small', context_window: 16384 }, { id: 'mid', context_window: 32768 },
      { id: 'large', context_window: 65536 }
    ] }) });
    async function offered() {
      let models = [];
      await dojo({ on() {}, registerProvider(_name, config) { models = config.models; } });
      return models.map(m => m.id);
    }
    assert.deepEqual(await offered(), ['large']);
    assert.match(notices.join(' '), /reserveTokens=16384.*keepRecentTokens=20000/);
    const global = JSON.stringify({ compaction: { reserveTokens: 6144, keepRecentTokens: 512 } });
    writeFileSync('agent/settings.json', global);
    assert.deepEqual(await offered(), ['small', 'mid', 'large']);
    writeFileSync('.pi/settings.json', JSON.stringify({ compaction: {
      keepRecentTokens: 8192, modelOverrides: { 'runner/mid': { reserveTokens: 30000 } }
    } }));
    assert.deepEqual(await offered(), ['large']);
    assert.match(notices.join(' '), /reserveTokens=6144.*keepRecentTokens=8192/);
    assert.equal(readFileSync('agent/settings.json', 'utf8'), global);
    writeFileSync('.pi/settings.json', JSON.stringify({ compaction: { reserveTokens: 11777 } }));
    assert.deepEqual(await offered(), ['mid', 'large']); // 16384 - 11777 - 512 = 4095
    writeFileSync('.pi/settings.json', JSON.stringify({ compaction: { reserveTokens: 11776 } }));
    assert.deepEqual(await offered(), ['small', 'mid', 'large']);
  } finally {
    process.chdir(previous.cwd);
    if (previous.dir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previous.dir;
    globalThis.fetch = previous.fetch;
    console.error = previous.error;
    rmSync(root, { recursive: true, force: true });
  }
});

test('pi checks the settings it actually loaded before starting work', async () => {
  const handlers = new Map(), notices = [];
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => ({ json: async () => ({ data: [{ id: 'm', context_window: 65536 }] }) });
  try {
    await dojo({
      on(name, handler) { handlers.set(name, handler); },
      registerProvider() {},
      getSettings: () => ({ compaction: { reserveTokens: 50000, keepRecentTokens: 16000 } }),
    });
    let stopped = false;
    await handlers.get('session_start')({}, {
      model: { provider: 'runner', id: 'm', contextWindow: 65536 },
      ui: { notify: (message) => notices.push(message) },
      shutdown: () => { stopped = true; },
    });
    assert.ok(stopped);
    assert.match(notices[0], /reserveTokens=50000.*keepRecentTokens=16000/);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('a refused pane ends with the settings to change, after pi reports the missing provider', async () => {
  const { spawnSync } = await import('node:child_process');
  const { mkdtempSync, rmSync } = await import('node:fs');
  const { join } = await import('node:path');
  const { tmpdir } = await import('node:os');
  const root = mkdtempSync(join(tmpdir(), 'dojo-pi-'));
  try {
    const script = `
      import dojo from ${JSON.stringify(new URL('./dojo-pi.ts', import.meta.url).href)};
      globalThis.fetch = async () => ({ json: async () => ({ data: [{ id: 'm', context_window: 16384 }] }) });
      await dojo({ on() {}, registerProvider() { throw new Error('unexpected provider'); } });
      console.error('Unknown provider. Use /login.');
      process.exit(1);
    `;
    const child = spawnSync(process.execPath, ['--input-type=module', '-e', script, 'pi', '--provider', 'runner', '--model', 'm'],
      { cwd: root, env: { ...process.env, PI_CODING_AGENT_DIR: root }, encoding: 'utf8' });
    assert.equal(child.status, 1);
    assert.match(child.stderr.trim().split('\n').at(-1), /reserveTokens=16384.*keepRecentTokens=20000.*lower/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

function withEnv(overrides, fn) {
  const keys = Object.keys(overrides);
  const saved = new Map(keys.map((k) => [k, process.env[k]]));
  for (const [k, v] of Object.entries(overrides)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  return Promise.resolve().then(fn).finally(() => {
    for (const [k, v] of saved.entries()) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  });
}

function setupMockBus() {
  const hooks = [];
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url, options = {}) => {
    const s = String(url);
    if (s.endsWith('/v1/models') || s.endsWith('/models')) {
      return { json: async () => ({ data: [{ id: 'kolibri', context_window: 65536 }] }) };
    }
    if (s.endsWith('/hook')) {
      hooks.push({
        url: s,
        headers: options.headers ?? {},
        rawBody: options.body,
        body: JSON.parse(options.body),
      });
      return { ok: true };
    }
    return {};
  };
  return {
    hooks,
    runnerTurns: () => hooks.filter((h) => h.body.hook_event_name === 'RunnerTurn'),
    restore: () => { globalThis.fetch = originalFetch; },
  };
}

test('reports local Runner streaming turns in two phases with unique valid request IDs and gates non-Runner or unroled calls', async () => {
  // 1. Without DOJO_RUNNER_ROLE (for example an SSH remote pane), RunnerTurn is never sent.
  await withEnv({ DOJO_TOKEN: 'tok-local', DOJO_PORT: '7788', DOJO_PANE: 'pi-1', DOJO_RUNNER_ROLE: undefined }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      await dojo({ on: (n, h) => handlers.set(n, h), registerProvider() {} });
      const ctx = {
        model: { provider: 'runner', id: 'kolibri', contextWindow: 65536 },
        sessionManager: { getSessionId: () => 'sess-remote-1' },
        getContextUsage: () => ({ tokens: 900, contextWindow: 65536, percent: 1.3 }),
      };
      const headers = { Authorization: 'Bearer runner' };
      await handlers.get('before_provider_headers')?.({ type: 'before_provider_headers', headers }, ctx);
      await handlers.get('provider_stream_event')?.({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          choices: [{ delta: { content: 'hello' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 100, completion_tokens: 5, total_tokens: 105 },
          runner_telemetry: { prompt_cached_tokens: 80, prompt_eval_tokens: 20, generation_tokens: 5, generation_seconds: 0.2, generation_tok_s: 25.0 },
        },
      }, ctx);
      assert.equal(headers['X-Request-Id'], undefined, 'do not inject X-Request-Id without local Runner role');
      assert.equal(bus.runnerTurns().length, 0, 'do not report turns without local Runner role');
    } finally {
      bus.restore();
    }
  });

  // 2. With local DOJO_RUNNER_ROLE, non-Runner providers are ignored while local Runner turns report start + finish.
  await withEnv({ DOJO_TOKEN: 'tok-local', DOJO_PORT: '7790', DOJO_PANE: 'pi 1/main', DOJO_RUNNER_ROLE: 'primary' }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      await dojo({
        on: (n, h) => handlers.set(n, h),
        registerProvider() {},
        getSettings: () => ({ compaction: { reserveTokens: 16384, keepRecentTokens: 20000 } }),
      });

      const nonRunnerCtx = {
        model: { provider: 'anthropic', id: 'claude', contextWindow: 200000 },
        sessionManager: { getSessionId: () => 'sess-local-1' },
      };
      const otherHeaders = {};
      await handlers.get('before_provider_headers')?.({ type: 'before_provider_headers', headers: otherHeaders }, nonRunnerCtx);
      await handlers.get('provider_stream_event')?.({
        type: 'provider_stream_event',
        provider: 'anthropic',
        data: { type: 'message_stop' },
      }, nonRunnerCtx);
      assert.equal(otherHeaders['X-Request-Id'], undefined);
      assert.equal(bus.runnerTurns().length, 0, 'never report non-Runner providers');

      const ctx = {
        model: { provider: 'runner', id: 'kolibri', contextWindow: 65536 },
        sessionManager: { getSessionId: () => 'sess-local-1' },
        getContextUsage: () => ({ tokens: 1200, contextWindow: 65536, percent: 1.8 }),
      };
      await handlers.get('agent_start')({ type: 'agent_start' }, ctx);
      await handlers.get('turn_start')?.({ type: 'turn_start', turnIndex: 0, timestamp: Date.now() }, ctx);

      // Turn 1: reasoning delta first, then tool call delta, then final chunk with runner_telemetry.
      const h1 = { 'x-request-id': 'stale-id' };
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h1 }, ctx);
      const reqId1 = h1['X-Request-Id'];
      assert.ok(typeof reqId1 === 'string' && /^[A-Za-z0-9._:-]{1,64}$/.test(reqId1), `valid request_id: ${reqId1}`);
      assert.equal(h1['x-request-id'], undefined, 'remove duplicate lowercase header casing');

      assert.equal(bus.runnerTurns().length, 1, 'phase 1 start report sent on before_provider_headers');
      const start1 = bus.runnerTurns()[0];
      assert.equal(start1.url, 'http://127.0.0.1:7790/hook');
      assert.equal(start1.headers['X-Dojo-Token'], 'tok-local');
      assert.equal('pane_id' in start1.body.turn, false, 'app supplies pane_id, never extension');
      assert.equal(start1.body.turn.request_id, reqId1);
      assert.equal(start1.body.turn.session_id, 'sess-local-1');
      assert.ok(typeof start1.body.turn.run_id === 'string' && start1.body.turn.run_id.length > 0);
      assert.ok(typeof start1.body.turn.sent_at === 'string' && !Number.isNaN(Date.parse(start1.body.turn.sent_at)));
      assert.equal(start1.body.turn.ended_at, undefined, 'phase 1 must remain start-only');

      // Reasoning chunk does not mark first_visible_at.
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: { choices: [{ index: 0, delta: { reasoning_content: 'thinking privately' }, finish_reason: null }] },
      }, ctx);
      assert.equal(bus.runnerTurns().length, 1);

      // Visible tool-call delta marks first_visible_at.
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          choices: [{
            index: 0,
            delta: { tool_calls: [{ index: 0, id: 'call_1', function: { name: 'read', arguments: '{"path":"a"}' } }] },
            finish_reason: 'tool_calls',
          }],
        },
      }, ctx);

      // Final chunk carries usage and runner_telemetry.
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          choices: [],
          usage: {
            prompt_tokens: 1200,
            completion_tokens: 40,
            total_tokens: 1240,
            completion_tokens_details: { reasoning_tokens: 15 },
          },
          runner_telemetry: {
            prompt_cached_tokens: 1000,
            prompt_eval_tokens: 200,
            generation_tokens: 40,
            generation_seconds: 1.25,
            generation_tok_s: 32.0,
            prompt_reuse: 'extended',
            timing: {
              queue_seconds: 0.01,
              tokenize_seconds: 0.004,
              device_wait_seconds: 0.001,
              prefill_seconds: 0.12,
              prefill_tokens: 200,
              prefill_tok_s: 1666.7,
              first_visible_seconds: 0.25,
            },
          },
        },
      }, ctx);

      // Subsequent message_end and turn_end for the same turn must not emit a duplicate report.
      await handlers.get('message_end')?.({
        type: 'message_end',
        message: { role: 'assistant', provider: 'runner', stopReason: 'toolUse', rawStopReason: 'tool_calls', content: [{ type: 'toolCall', id: 'call_1', name: 'read', arguments: {} }] },
      }, ctx);
      await handlers.get('turn_end')?.({ type: 'turn_end', turnIndex: 0, message: { role: 'assistant' }, toolResults: [] }, ctx);

      assert.equal(bus.runnerTurns().length, 2, 'exactly start + finish reports for turn 1');
      const end1 = bus.runnerTurns()[1].body.turn;
      assert.equal('pane_id' in end1, false);
      assert.equal(end1.request_id, reqId1);
      assert.equal(end1.run_id, start1.body.turn.run_id);
      assert.equal(end1.session_id, 'sess-local-1');
      assert.equal(end1.finish_reason, 'tool_calls');
      assert.equal(end1.context_tokens, 1240);
      assert.ok(typeof end1.first_visible_at === 'string');
      assert.ok(Date.parse(end1.sent_at) <= Date.parse(end1.first_visible_at));
      assert.ok(Date.parse(end1.first_visible_at) <= Date.parse(end1.ended_at));
      assert.deepEqual(end1.usage, {
        completion_tokens: 40,
        output_tokens_details: { reasoning_tokens: 15 },
      });
      assert.deepEqual(end1.harness, {
        compaction_point_tokens: 65536 - 16384,
      });
      assert.equal(end1.runner_telemetry.prompt_cached_tokens, 1000);
      assert.equal(end1.runner_telemetry.prompt_reuse, 'extended');
      assert.equal(end1.runner_telemetry.timing.prefill_tokens, 200);

      // Turn 2 in the same agent run: distinct request_id, same run_id, reasoning-only keeps first_visible_at null.
      await handlers.get('turn_start')?.({ type: 'turn_start', turnIndex: 1, timestamp: Date.now() }, ctx);
      const h2 = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h2 }, ctx);
      const reqId2 = h2['X-Request-Id'];
      assert.ok(/^[A-Za-z0-9._:-]{1,64}$/.test(reqId2));
      assert.notEqual(reqId2, reqId1, 'consecutive requests must receive distinct request IDs');

      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: { choices: [{ index: 0, delta: { reasoning_content: 'only reasoning before budget limit' }, finish_reason: 'length' }] },
      }, ctx);
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          choices: [],
          usage: { prompt_tokens: 1300, completion_tokens: 64, total_tokens: 1364 },
          runner_telemetry: {
            prompt_cached_tokens: 1240,
            prompt_eval_tokens: 60,
            generation_tokens: 64,
            generation_seconds: 2.0,
            generation_tok_s: 32.0,
            reasoning_budget: { max_tokens: 64, tokens: 64, forced_close: true },
          },
        },
      }, ctx);
      await handlers.get('agent_settled')?.({ type: 'agent_settled', aborted: false }, ctx);

      assert.equal(bus.runnerTurns().length, 4);
      const end2 = bus.runnerTurns()[3].body.turn;
      assert.equal(end2.request_id, reqId2);
      assert.equal(end2.run_id, start1.body.turn.run_id, 'requests within one agent run share run_id');
      assert.equal(end2.first_visible_at, null, 'reasoning-only turn keeps first_visible_at null');
      assert.equal(end2.finish_reason, 'length');
      assert.deepEqual(end2.runner_telemetry.reasoning_budget, { max_tokens: 64, tokens: 64, forced_close: true });
    } finally {
      bus.restore();
    }
  });
});

test('handles buffered completions, internal compaction requests, post-compaction marker and disabled auto-compaction', async () => {
  await withEnv({ DOJO_TOKEN: 'tok-buf', DOJO_PANE: 'pi-2', DOJO_RUNNER_ROLE: 'helper' }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      let compactionSettings = { reserveTokens: 8192, keepRecentTokens: 12000, enabled: true };
      await dojo({
        on: (n, h) => handlers.set(n, h),
        registerProvider() {},
        getSettings: () => ({ compaction: compactionSettings }),
      });
      const ctx = {
        model: { provider: 'runner', id: 'kolibri', contextWindow: 65536 },
        sessionManager: { getSessionId: () => 'sess-buf-1' },
      };

      // Internal compaction summary request sets a valid X-Request-Id without emitting a spurious cut_off RunnerTurn.
      await handlers.get('session_before_compact')?.({ type: 'session_before_compact', reason: 'manual' }, ctx);
      const compactHeaders = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: compactHeaders }, ctx);
      assert.ok(/^[A-Za-z0-9._:-]{1,64}$/.test(compactHeaders['X-Request-Id']));
      assert.equal(bus.runnerTurns().length, 0, 'do not emit turn report for internal compaction summary call');
      await handlers.get('session_compact')?.({ type: 'session_compact', reason: 'manual' }, ctx);

      // Next real turn is buffered (single chat.completion payload) and carries compacted: true once.
      const h1 = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h1 }, ctx);
      assert.notEqual(h1['X-Request-Id'], compactHeaders['X-Request-Id']);
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          object: 'chat.completion',
          choices: [{ index: 0, message: { role: 'assistant', content: 'Buffered reply' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 400, completion_tokens: 12, total_tokens: 412 },
          runner_telemetry: {
            prompt_cached_tokens: 50,
            prompt_eval_tokens: 350,
            generation_tokens: 12,
            generation_seconds: 0.4,
            generation_tok_s: 30.0,
            prompt_reuse: 'kv',
            context: { id: 'project', tokens: 50 },
            speculative: true,
            speculation: { source: 'mtp', rounds: 4, drafted: 12, accepted: 8 },
          },
        },
      }, ctx);

      assert.equal(bus.runnerTurns().length, 2);
      const firstAfterCompact = bus.runnerTurns()[1].body.turn;
      assert.ok(typeof firstAfterCompact.first_visible_at === 'string', 'buffered visible reply sets first_visible_at');
      assert.deepEqual(firstAfterCompact.harness, {
        compaction_point_tokens: 65536 - 8192,
        compacted: true,
      });
      assert.equal(firstAfterCompact.runner_telemetry.speculative, true);
      assert.deepEqual(firstAfterCompact.runner_telemetry.speculation, { source: 'mtp', rounds: 4, drafted: 12, accepted: 8 });
      assert.deepEqual(firstAfterCompact.runner_telemetry.context, { id: 'project', tokens: 50 });

      // Follow-up turn with auto-compaction disabled omits both compacted and compaction_point_tokens.
      compactionSettings = { reserveTokens: 8192, keepRecentTokens: 12000, enabled: false };
      const h2 = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h2 }, ctx);
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          object: 'chat.completion',
          choices: [{ index: 0, message: { role: 'assistant', content: 'Second reply' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 430, completion_tokens: 8, total_tokens: 438 },
          runner_telemetry: { prompt_cached_tokens: 412, prompt_eval_tokens: 18, generation_tokens: 8, generation_seconds: 0.25, generation_tok_s: 32.0 },
        },
      }, ctx);
      assert.equal(bus.runnerTurns().length, 4);
      const secondAfterCompact = bus.runnerTurns()[3].body.turn;
      assert.equal(secondAfterCompact.harness, null, 'compacted consumed once and disabled compaction omits marker');
    } finally {
      bus.restore();
    }
  });
});

test('closes interrupted, aborted, retried and shutdown requests accurately without duplicate reports', async () => {
  await withEnv({ DOJO_TOKEN: 'tok-cancel', DOJO_PANE: 'pi-3', DOJO_RUNNER_ROLE: 'primary' }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      await dojo({ on: (n, h) => handlers.set(n, h), registerProvider() {} });
      const ctx = {
        model: { provider: 'runner', id: 'kolibri', contextWindow: 65536 },
        sessionManager: { getSessionId: () => 'sess-cancel-1' },
        getContextUsage: () => ({ tokens: 2048, contextWindow: 65536, percent: 3.1 }),
      };

      // Case 1: Mid-stream cancellation closes once at message_end, not again on turn_end/agent_end/agent_settled.
      await handlers.get('agent_start')({ type: 'agent_start' }, ctx);
      const h1 = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h1 }, ctx);
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: { choices: [{ index: 0, delta: { content: 'Partial' }, finish_reason: null }] },
      }, ctx);
      await handlers.get('message_end')({
        type: 'message_end',
        message: { role: 'assistant', provider: 'runner', stopReason: 'aborted', content: [{ type: 'text', text: 'Partial' }] },
      }, ctx);
      await handlers.get('turn_end')?.({ type: 'turn_end', outcome: 'aborted', message: { role: 'assistant' }, toolResults: [] }, ctx);
      await handlers.get('agent_end')?.({ type: 'agent_end', messages: [] }, ctx);
      await handlers.get('agent_settled')?.({ type: 'agent_settled', aborted: true }, ctx);

      assert.equal(bus.runnerTurns().length, 2, 'cancelled turn emits start + one cut_off finish');
      const cancelled = bus.runnerTurns()[1].body.turn;
      assert.equal(cancelled.request_id, h1['X-Request-Id']);
      assert.ok(typeof cancelled.first_visible_at === 'string', 'keep first_visible_at observed before abort');
      assert.equal(cancelled.finish_reason, null);
      assert.equal(cancelled.runner_telemetry, null);
      assert.equal(cancelled.context_tokens, 2048);
      assert.equal(cancelled.harness.cut_off, true);

      // Case 2: Transient 503 retried in-place with the same headers must not cut off before retry 2 succeeds.
      bus.hooks.length = 0;
      const h2 = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h2 }, ctx);
      await handlers.get('after_provider_response')?.({ type: 'after_provider_response', status: 503, headers: { 'retry-after': '1' } }, ctx);
      assert.equal(bus.runnerTurns().length, 1, 'do not close request on retryable error before attempt settles');
      await handlers.get('after_provider_response')?.({ type: 'after_provider_response', status: 200, headers: {} }, ctx);
      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          choices: [{ index: 0, delta: { content: 'Recovered' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 2048, completion_tokens: 3, total_tokens: 2051 },
          runner_telemetry: { prompt_cached_tokens: 2000, prompt_eval_tokens: 48, generation_tokens: 3, generation_seconds: 0.1, generation_tok_s: 30.0 },
        },
      }, ctx);
      assert.equal(bus.runnerTurns().length, 2);
      assert.equal(bus.runnerTurns()[1].body.turn.harness?.cut_off, undefined);
      assert.equal(bus.runnerTurns()[1].body.turn.runner_telemetry.generation_tokens, 3);

      // Case 3: Session shutdown while a request waits in queue closes the open request as cut_off,
      // and awaits in-flight /hook POSTs before returning (Pi 1.7.0 calls process.exit right after session_shutdown).
      bus.hooks.length = 0;
      const slowDelivered = [];
      const fastFetch = globalThis.fetch;
      globalThis.fetch = async (url, options = {}) => {
        if (String(url).endsWith('/hook')) {
          await new Promise((r) => setTimeout(r, 25));
          slowDelivered.push(JSON.parse(options.body));
          return { ok: true };
        }
        return fastFetch(url, options);
      };
      try {
        const h3 = {};
        await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: h3 }, ctx);
        // Pi 1.7.0 dispose() aborts the session (emitting message_end) and immediately awaits session_shutdown, then process.exit().
        await handlers.get('message_end')({
          type: 'message_end',
          message: { role: 'assistant', provider: 'runner', stopReason: 'aborted', content: [] },
        }, ctx);
        await handlers.get('session_shutdown')?.({ type: 'session_shutdown', reason: 'quit' }, ctx);
        const deliveredTurns = slowDelivered.filter((b) => b.hook_event_name === 'RunnerTurn');
        assert.equal(deliveredTurns.length, 2, 'session_shutdown must flush in-flight /hook POSTs before process.exit');
        assert.equal(deliveredTurns[1].turn.request_id, h3['X-Request-Id']);
        assert.equal(deliveredTurns[1].turn.harness.cut_off, true);
      } finally {
        globalThis.fetch = fastFetch;
      }
    } finally {
      bus.restore();
    }
  });
});

test('never sends prompt text, output text, tool arguments, headers, credentials or oversized blobs in RunnerTurn', async () => {
  const dojoBusSecret = 'bus-secret-token-iota';
  await withEnv({ DOJO_TOKEN: dojoBusSecret, DOJO_PANE: 'pi-sec', DOJO_RUNNER_ROLE: 'primary' }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      await dojo({ on: (n, h) => handlers.set(n, h), registerProvider() {} });
      const ctx = {
        model: { provider: 'runner', id: 'kolibri', contextWindow: 65536 },
        sessionManager: { getSessionId: () => 'sess-clean-1' },
      };

      const reqHeaders = {
        Authorization: 'Bearer provider-secret-credential-zeta',
        'X-Custom-Header': 'CUSTOM_HEADER_SECRET_ETA',
      };
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: reqHeaders }, ctx);
      await handlers.get('after_provider_response')?.({
        type: 'after_provider_response',
        status: 200,
        headers: { 'set-cookie': 'COOKIE_SECRET_THETA', 'x-api-key': 'RESP_KEY_SECRET' },
      }, ctx);

      await handlers.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          prompt: 'USER_PROMPT_SECRET_ALPHA',
          choices: [{
            index: 0,
            delta: {
              reasoning_content: 'REASONING_SECRET_DELTA',
              content: 'ASSISTANT_OUTPUT_SECRET_GAMMA',
              tool_calls: [{ index: 0, id: 'tc1', function: { name: 'bash', arguments: '{"cmd":"echo TOOL_ARG_SECRET_EPSILON"}' } }],
            },
            finish_reason: 'Bearer leaked-finish-reason',
          }],
          usage: {
            prompt_tokens: 500,
            completion_tokens: 25,
            total_tokens: 525,
            leaked_text: 'USAGE_SECRET_TEXT',
          },
          runner_telemetry: {
            prompt_cached_tokens: 400,
            prompt_eval_tokens: 100,
            generation_tokens: 25,
            generation_seconds: 0.8,
            generation_tok_s: 31.25,
            major_page_faults: 2,
            page_fault_counter: 'major',
            prompt_reuse: 'extended',
            finish_detail: 'Bearer leaked-detail-secret',
            prompt: 'USER_PROMPT_SECRET_ALPHA',
            output: 'ASSISTANT_OUTPUT_SECRET_GAMMA',
            arguments: 'TOOL_ARG_SECRET_EPSILON',
            api_key: 'provider-secret-credential-zeta',
            huge_untrusted_blob: 'Z'.repeat(90000),
            loop_guard: { interventions: 1, span: 12, repeats: 3, ended_turn: false, sample: 'ASSISTANT_OUTPUT_SECRET_GAMMA' },
            decision: { confirm_below: 0.9, decisions: 4, min_chosen_prob: 0.72, needs_confirmation: true, token_text: 'ASSISTANT_OUTPUT_SECRET_GAMMA' },
            closure: {
              fields: {
                synthesized: ['/items/0/name', 'LEAKED FREE TEXT WITH SPACES'],
                completed: ['/items/0/note'],
              },
            },
          },
        },
      }, ctx);

      const turns = bus.runnerTurns();
      assert.equal(turns.length, 2);
      const forbidden = [
        dojoBusSecret,
        'provider-secret-credential-zeta',
        'CUSTOM_HEADER_SECRET_ETA',
        'COOKIE_SECRET_THETA',
        'RESP_KEY_SECRET',
        'USER_PROMPT_SECRET_ALPHA',
        'REASONING_SECRET_DELTA',
        'ASSISTANT_OUTPUT_SECRET_GAMMA',
        'TOOL_ARG_SECRET_EPSILON',
        'USAGE_SECRET_TEXT',
        'leaked-finish-reason',
        'leaked-detail-secret',
        'LEAKED FREE TEXT',
      ];
      for (const call of turns) {
        assert.ok(Buffer.byteLength(call.rawBody, 'utf8') < 65536, 'payload stays well below 64 KiB');
        for (const marker of forbidden) {
          assert.equal(call.rawBody.includes(marker), false, `telemetry body must not contain ${marker}`);
        }
      }
      const finalTurn = turns[1].body.turn;
      assert.equal(finalTurn.finish_reason, null, 'invalid finish_reason token is dropped');
      assert.equal(finalTurn.runner_telemetry.finish_detail, undefined, 'invalid finish_detail token is dropped');
      assert.deepEqual(finalTurn.runner_telemetry.closure, {
        fields: {
          synthesized: ['/items/0/name'],
          completed: ['/items/0/note'],
        },
      });
    } finally {
      bus.restore();
    }
  });
});

test('adapts across older Pi runtimes missing provider_stream_event, before_provider_headers, getSettings or getContextUsage', async () => {
  await withEnv({ DOJO_TOKEN: 'tok-compat', DOJO_PANE: 'pi-old', DOJO_RUNNER_ROLE: 'primary' }, async () => {
    const bus = setupMockBus();
    try {
      // Variant A: Pi runtime with before_provider_headers + message_update/message_end, but no provider_stream_event, getSettings, getContextUsage, or sessionManager.
      const handlersA = new Map();
      await dojo({ on: (n, h) => handlersA.set(n, h), registerProvider() {} });
      const minimalCtx = { model: { provider: 'runner', id: 'kolibri', contextWindow: 65536 } };
      const hdrs = {};
      await handlersA.get('before_provider_headers')({ type: 'before_provider_headers', headers: hdrs }, minimalCtx);
      assert.ok(/^[A-Za-z0-9._:-]{1,64}$/.test(hdrs['X-Request-Id']));
      await handlersA.get('message_update')({
        type: 'message_update',
        message: { role: 'assistant', provider: 'runner' },
        assistantMessageEvent: { type: 'thinking_delta', delta: 'hmm' },
      }, minimalCtx);
      await handlersA.get('message_update')({
        type: 'message_update',
        message: { role: 'assistant', provider: 'runner' },
        assistantMessageEvent: { type: 'text_delta', delta: 'ok' },
      }, minimalCtx);
      await handlersA.get('message_end')({
        type: 'message_end',
        message: {
          role: 'assistant',
          provider: 'runner',
          stopReason: 'stop',
          usage: { input: 600, output: 18, cacheRead: 0, cacheWrite: 0, totalTokens: 618 },
          content: [{ type: 'text', text: 'ok' }],
        },
      }, minimalCtx);
      assert.equal(bus.runnerTurns().length, 2);
      const turnA = bus.runnerTurns()[1].body.turn;
      assert.equal(turnA.request_id, hdrs['X-Request-Id']);
      assert.equal(turnA.session_id, null);
      assert.ok(typeof turnA.first_visible_at === 'string');
      assert.equal(turnA.finish_reason, 'stop');
      assert.equal(turnA.context_tokens, 618);
      assert.deepEqual(turnA.usage, { output_tokens: 18 });
      assert.equal(turnA.runner_telemetry, null);

      // Variant B: Legacy Pi runtime without before_provider_headers or agent_settled (only message_start/message_update/message_end/agent_end).
      bus.hooks.length = 0;
      const handlersB = new Map();
      await dojo({ on: (n, h) => handlersB.set(n, h), registerProvider() {} });
      await handlersB.get('agent_start')({ type: 'agent_start' }, minimalCtx);
      await handlersB.get('message_start')({
        type: 'message_start',
        message: { role: 'assistant', provider: 'runner' },
      }, minimalCtx);
      assert.equal(bus.runnerTurns().length, 1, 'fallback phase 1 sent on assistant message_start');
      const legacyReqId = bus.runnerTurns()[0].body.turn.request_id;
      assert.ok(/^[A-Za-z0-9._:-]{1,64}$/.test(legacyReqId));
      await handlersB.get('message_end')({
        type: 'message_end',
        message: {
          role: 'assistant',
          provider: 'runner',
          stopReason: 'toolUse',
          usage: { input: 300, output: 22, cacheRead: 0, cacheWrite: 0, totalTokens: 322 },
          content: [{ type: 'toolCall', id: 'c1', name: 'ls', arguments: {} }],
        },
      }, minimalCtx);
      await handlersB.get('agent_end')({ type: 'agent_end', messages: [] }, minimalCtx);
      assert.equal(bus.runnerTurns().length, 2);
      const turnB = bus.runnerTurns()[1].body.turn;
      assert.equal(turnB.request_id, legacyReqId);
      assert.equal(turnB.finish_reason, 'tool_calls');
      assert.equal(turnB.context_tokens, 322);

      // Variant C: Empty hook ctx tracks model_select switches and handles attached non-Runner completion without cut_off.
      bus.hooks.length = 0;
      const handlersC = new Map();
      await dojo({ on: (n, h) => handlersC.set(n, h), registerProvider() {} });
      await handlersC.get('model_select')({ type: 'model_select', model: { provider: 'openai', id: 'gpt' } }, {});
      const skippedHeaders = {};
      await handlersC.get('before_provider_headers')({ type: 'before_provider_headers', headers: skippedHeaders }, {});
      assert.equal(skippedHeaders['X-Request-Id'], undefined);
      assert.equal(bus.runnerTurns().length, 0);

      await handlersC.get('model_select')({ type: 'model_select', model: { provider: 'runner', id: 'kolibri' } }, {});
      const attachedHeaders = {};
      await handlersC.get('before_provider_headers')({ type: 'before_provider_headers', headers: attachedHeaders }, {});
      assert.ok(/^[A-Za-z0-9._:-]{1,64}$/.test(attachedHeaders['X-Request-Id']));
      await handlersC.get('provider_stream_event')({
        type: 'provider_stream_event',
        provider: 'runner',
        data: {
          choices: [{ index: 0, delta: { content: 'From attached server' }, finish_reason: 'stop' }],
          usage: { prompt_tokens: 90, completion_tokens: 4, total_tokens: 94 },
        },
      }, {});
      await handlersC.get('turn_end')({ type: 'turn_end', outcome: 'completed', message: { role: 'assistant', stopReason: 'stop' }, toolResults: [] }, {});
      assert.equal(bus.runnerTurns().length, 2);
      const turnC = bus.runnerTurns()[1].body.turn;
      assert.equal(turnC.finish_reason, 'stop');
      assert.equal(turnC.runner_telemetry, null);
      assert.equal(turnC.harness?.cut_off, undefined);
    } finally {
      bus.restore();
    }
  });

  // Missing DOJO_TOKEN never posts unauthenticated /hook calls.
  await withEnv({ DOJO_TOKEN: undefined, DOJO_PANE: 'pi-notok', DOJO_RUNNER_ROLE: 'primary' }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      await dojo({ on: (n, h) => handlers.set(n, h), registerProvider() {} });
      const hdrs = {};
      await handlers.get('before_provider_headers')({ type: 'before_provider_headers', headers: hdrs }, {});
      assert.ok(/^[A-Za-z0-9._:-]{1,64}$/.test(hdrs['X-Request-Id']));
      assert.equal(bus.hooks.length, 0);
    } finally {
      bus.restore();
    }
  });
});

test('closure fields cannot expose the pane token or crowd out a completed turn', async () => {
  const { sanitizeRunnerTelemetry } = await import('./dojo-pi.ts');
  const before = process.env.DOJO_TOKEN;
  process.env.DOJO_TOKEN = 'fixture-value';
  try {
    const many = Array(256).fill('/' + 'x'.repeat(127));
    const metrics = sanitizeRunnerTelemetry({ closure: { fields: {
      synthesized: ['/item/fixture-value', ...many], completed: many,
    }}});
    const body = JSON.stringify(metrics);
    assert.ok(!body.includes('fixture-value'));
    assert.ok(Buffer.byteLength(body, 'utf8') <= 40000);
    assert.ok(metrics.closure.fields.completed.length >= 20);
  } finally {
    if (before === undefined) delete process.env.DOJO_TOKEN;
    else process.env.DOJO_TOKEN = before;
  }
});

test('finishing a terminal turn reports Stop without copying the conversation', async () => {
  await withEnv({ DOJO_TOKEN: 'test-token' }, async () => {
    const bus = setupMockBus();
    try {
      const handlers = new Map();
      await dojo({ on: (n, h) => handlers.set(n, h), registerProvider() {} });
      await handlers.get('agent_start')({}, {});
      const messages = [{ role: 'assistant', content: [{ type: 'text', text: 'Ready' }] }];
      await handlers.get('agent_end')({ messages }, {});
      await handlers.get('agent_settled')({}, {});
      assert.deepEqual(bus.hooks.at(-1).body, { hook_event_name: 'Stop' });
    } finally { bus.restore(); }
  });
});

test('model compaction overrides and untrusted folders agree at startup and during turns', async () => {
  const { contextProblem, effectiveCompactionLayers, compactionPointTokens } = await import('./dojo-pi.ts');
  const small = { modelOverrides: { 'runner/small': { enabled: false } } };
  const broken = { getSettings() { throw new Error('not initialized'); } };
  const fallback = [{ enabled: true }, small];
  const layers = effectiveCompactionLayers(broken, { isProjectTrusted: () => false }, fallback);
  assert.match(contextProblem('small', 8192, layers), /too small/);
  assert.equal(contextProblem('small', 8192, [null, 1, ...fallback]), undefined);
  assert.equal(compactionPointTokens('small', 8192, fallback), undefined);
  assert.match(contextProblem('other', 8192, fallback), /too small/);
});
