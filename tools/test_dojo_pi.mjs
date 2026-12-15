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
