// Xyntetik Dojo extension for pi.
// Registers the local Runner server as the "runner" provider and reports the
// session state (idle, running, prompt) to the supervisor bus.
// Load it with: pi -e ~/.dojo/dojo-pi.ts --provider runner --model <id>

import { readFileSync, writeSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const RUNNER_URL = process.env.DOJO_RUNNER_URL || "http://127.0.0.1:8080/v1";

async function runnerModels(): Promise<any[]> {
  try {
    const res = await fetch(`${RUNNER_URL}/models`, { signal: AbortSignal.timeout(3000) });
    const body: any = await res.json();
    return (body?.data ?? []).filter((m: any) => typeof m?.id === "string" && m.id.length > 0);
  } catch {
    return [];
  }
}

const DEFAULT_CONTEXT = 32768;
const MAX_OUTPUT = 16384;

/// The context the server runs at, when its model list does not say: llama.cpp reports it on /props
/// (default_generation_settings.n_ctx), one level above /v1. Nothing found: 0.
async function servedContext(): Promise<number> {
  try {
    const root = RUNNER_URL.replace(/\/v1\/?$/, "");
    const res = await fetch(`${root}/props`, { signal: AbortSignal.timeout(3000) });
    const body: any = await res.json();
    const n = Number(body?.default_generation_settings?.n_ctx ?? 0);
    return Number.isFinite(n) && n > 0 ? n : 0;
  } catch {
    return 0;
  }
}

function positive(...values: unknown[]): number {
  for (const v of values) {
    const n = Number(v);
    if (Number.isFinite(n) && n > 0) return n;
  }
  return 0;
}

/// The context window and output limit pi is told for a served model. The server's own figures first
/// (Runner's context_window, the OpenAI-style context_length), then what the server runs at, then the
/// model's trained context (llama.cpp's meta.n_ctx_train), then the old default. An output limit the
/// server does not state is a quarter of the context, up to 16k: a 262k agent context gets room to write,
/// a 16k one keeps room to read.
export function modelLimits(m: any, served: number): { contextWindow: number; maxTokens: number } {
  const contextWindow = positive(m?.context_window, m?.context_length, served, m?.meta?.n_ctx_train) || DEFAULT_CONTEXT;
  const maxTokens = positive(m?.max_tokens) || Math.min(MAX_OUTPUT, Math.floor(contextWindow / 4));
  return { contextWindow, maxTokens };
}

// Pi 1.7 loads extensions before getSettings() is bound (extensions/loader.js).
// Read the same two files here. At session start Pi can also tell us whether
// project settings applied, which can differ on an untrusted workspace.
function readCompaction(path: string) {
  try {
    return JSON.parse(readFileSync(path, "utf8").replace(/^\uFEFF/, "")).compaction ?? {};
  } catch {
    return {};
  }
}

function paneSettings() {
  const agent = process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
  const dir = agent === "~" ? homedir() : agent.replace(/^~[/\\]/, () => homedir() + "/");
  return [readCompaction(join(dir, "settings.json")), readCompaction(join(process.cwd(), ".pi", "settings.json"))];
}

function contextProblem(model: string, context: number, layers: any[]): string | undefined {
  const settings = Object.assign(Object.create(null), ...layers);
  const specific = Object.assign(Object.create(null), ...layers.map(layer => layer.modelOverrides?.["runner/" + model]));
  const reserve = specific.reserveTokens ?? settings.reserveTokens ?? 16384;
  const keep = specific.keepRecentTokens ?? settings.keepRecentTokens ?? 20000;
  if (![reserve, keep].every(n => Number.isSafeInteger(n) && n >= 0)) {
    return "Invalid pi compaction settings. Set reserveTokens and keepRecentTokens to non-negative integers.";
  }
  // The output clamp's safety margin is separate from auto-compaction.
  // Leave 2k for the prompt and 2k for work, even after retaining recent turns.
  const floor = Math.max(4096, settings.enabled === false ? 0 : reserve + keep) + 2048 + 2048;
  if (context >= floor) return;
  const reason = `Runner context ${context} is too small for pi. Need ${floor} tokens`;
  if (settings.enabled === false || reserve + keep <= 4096) {
    return reason + " for the prompt, work and output safety margin. Serve a larger context.";
  }
  return reason + ` with compaction.reserveTokens=${reserve} and compaction.keepRecentTokens=${keep}. ` +
    "Serve a larger context or lower these settings in pi.";
}

function report(event: string, extra: Record<string, unknown> = {}): void {
  const token = process.env.DOJO_TOKEN;
  if (!token) return;
  const port = process.env.DOJO_PORT || "7788";
  fetch(`http://127.0.0.1:${port}/hook`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Dojo-Token": token },
    body: JSON.stringify({ hook_event_name: event, ...extra }),
    signal: AbortSignal.timeout(2000),
  }).catch(() => {});
}

export default async function (pi: any) {
  let installedEditorFactory: any;

  async function observeSubmissions(ctx: any) {
    if (!ctx?.hasUI || !ctx.ui?.setEditorComponent) return;
    const previous = ctx.ui.getEditorComponent?.();
    if (installedEditorFactory && previous === installedEditorFactory) return;
    let create = previous;
    if (!create) {
      const { CustomEditor } = await import("@earendil-works/pi-coding-agent");
      create = (tui: any, theme: any, keys: any) => new CustomEditor(tui, theme, keys);
    }
    installedEditorFactory = (tui: any, theme: any, keys: any) => {
      const editor = create(tui, theme, keys);
      let submit = editor.onSubmit;
      // Pi installs its callback after the factory returns. Observe that callback without replacing
      // its command dispatch or an existing custom editor. Autocomplete does not call onSubmit.
      const observed = (text: string) => {
        try {
          return submit?.call(editor, text);
        } finally {
          // Startup may restore the text instead of accepting it.
          if (editor.getText() === "") report("UserInputSubmitted");
        }
      };
      Object.defineProperty(editor, "onSubmit", {
        configurable: true,
        get: () => observed,
        set: (handler) => { submit = handler; },
      });
      return editor;
    };
    ctx.ui.setEditorComponent(installedEditorFactory);
  }

  const models = await runnerModels();
  // One question to the server about its context, only when its model list leaves it out.
  const served = models.some((m) => !positive(m.context_window, m.context_length)) ? await servedContext() : 0;
  const layers = paneSettings();
  const available = models.filter(m => {
    const problem = contextProblem(m.id, modelLimits(m, served).contextWindow, layers);
    if (problem) {
      // Pi quits before session_start if the requested model was filtered out.
      // Let its generic provider/login error print first, then end the pane
      // with the actual remedy. An exit listener must write synchronously.
      const requested = (flag: string, value: string) => process.argv.some((arg, i) =>
        arg === flag && process.argv[i + 1] === value);
      if (requested("--provider", "runner") && requested("--model", m.id)) {
        process.once("exit", () => writeSync(2, problem + "\n"));
      } else {
        console.error(problem);
      }
    }
    return !problem;
  });
  if (available.length > 0) {
    pi.registerProvider("runner", {
      baseUrl: RUNNER_URL,
      apiKey: "runner",
      api: "openai-completions",
      compat: { supportsDeveloperRole: false, supportsReasoningEffort: false },
      models: available.map((m) => ({
        id: m.id,
        name: m.id,
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        ...modelLimits(m, served),
      })),
    });
  }
  pi.on("session_start", async (_event: any, ctx: any) => {
    if (ctx?.model?.provider === "runner" && pi.getSettings) {
      const problem = contextProblem(ctx.model.id, ctx.model.contextWindow, [pi.getSettings().compaction ?? {}]);
      if (problem) {
        ctx.ui?.notify?.(problem, "error");
        ctx.shutdown();
        return;
      }
    }
    await observeSubmissions(ctx);
    report("SessionStart", { model: ctx?.model?.id ?? "" });
    if (models.length === 0) {
      ctx?.ui?.notify?.(`Runner is not answering at ${RUNNER_URL}. Start it with: runner -m model.gguf --serve`, "warning");
    }
  });
  pi.on("agent_start", async () => report("UserPromptSubmit"));
  pi.on("agent_settled", async () => report("Stop"));
  pi.on("ui_prompt_start", async () => report("PermissionRequest"));
  pi.on("ui_prompt_end", async () => report("PostToolUse"));
}
