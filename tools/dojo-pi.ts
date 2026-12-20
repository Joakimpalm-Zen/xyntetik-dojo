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
const MAX_TURN_REPORT_BYTES = 65536;
const REQUEST_ID_RE = /^[A-Za-z0-9._:-]{1,64}$/;
const SHORT_WORD_RE = /^[a-z][a-z0-9_]{0,31}$/;
const SOURCE_WORD_RE = /^[a-z][a-z0-9_.-]{0,31}$/;
const SAFE_ID_RE = /^[A-Za-z0-9._:-]{1,128}$/;
const CREDENTIAL_PREFIX_RE = /^(?:sk-|pk-|gh[pousr]_|github_pat_|hf_|xox[abp]-|bearer\b)/i;
const CLOSURE_POINTER_RE = /^(?:\/[A-Za-z0-9._~/-]{0,127}|[A-Za-z_][A-Za-z0-9_.]{0,63})$/;
// Both lists together must leave room for the rest of the closing report.
const MAX_CLOSURE_FIELDS = 128;

let extensionLoadSeq = 0;
let requestSeq = 0;
let runSeq = 0;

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

const pendingReports = new Set<Promise<void>>();

function report(event: string, extra: Record<string, unknown> = {}): Promise<void> {
  const token = process.env.DOJO_TOKEN;
  if (!token) return Promise.resolve();
  const port = process.env.DOJO_PORT || "7788";
  const body = JSON.stringify({ hook_event_name: event, ...extra });
  if (event === "RunnerTurn" && Buffer.byteLength(body, "utf8") > MAX_TURN_REPORT_BYTES) {
    return Promise.resolve();
  }
  const pending = fetch(`http://127.0.0.1:${port}/hook`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Dojo-Token": token },
    body,
    signal: AbortSignal.timeout(2000),
  }).then(() => {}, () => {});
  pendingReports.add(pending);
  pending.finally(() => pendingReports.delete(pending));
  return pending;
}

async function flushReports(): Promise<void> {
  while (pendingReports.size > 0) {
    await Promise.allSettled([...pendingReports]);
  }
}

function isPlainObject(v: unknown): v is Record<string, any> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function nonNegInt(v: unknown): number | undefined {
  return typeof v === "number" && Number.isFinite(v) && v >= 0 && v <= Number.MAX_SAFE_INTEGER ? Math.floor(v) : undefined;
}

function nonNegFloat(v: unknown): number | undefined {
  return typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : undefined;
}

function shortWord(v: unknown): string | undefined {
  return typeof v === "string" && SHORT_WORD_RE.test(v) && v !== process.env.DOJO_TOKEN ? v : undefined;
}

function sourceWord(v: unknown): string | undefined {
  return typeof v === "string" && SOURCE_WORD_RE.test(v) && !CREDENTIAL_PREFIX_RE.test(v) && v !== process.env.DOJO_TOKEN
    ? v
    : undefined;
}

function safeIdentifier(v: unknown, maxLen: number): string | undefined {
  return typeof v === "string" &&
    v.length > 0 &&
    v.length <= maxLen &&
    SAFE_ID_RE.test(v) &&
    !CREDENTIAL_PREFIX_RE.test(v) &&
    v !== process.env.DOJO_TOKEN
    ? v
    : undefined;
}

function safeClosurePointer(v: unknown): string | undefined {
  return typeof v === "string" &&
    v.length > 0 &&
    v.length <= 128 &&
    CLOSURE_POINTER_RE.test(v) &&
    !v.split("/").some(part => CREDENTIAL_PREFIX_RE.test(part)) &&
    (!process.env.DOJO_TOKEN || !v.includes(process.env.DOJO_TOKEN))
    ? v
    : undefined;
}

function isLocalRunnerRole(): boolean {
  const role = process.env.DOJO_RUNNER_ROLE?.trim().toLowerCase();
  return role === "primary" || role === "helper";
}

function nextRequestId(instanceTag: string): string {
  const rawPane = (process.env.DOJO_PANE ?? "").trim();
  const safePane = rawPane && rawPane !== process.env.DOJO_TOKEN && !CREDENTIAL_PREFIX_RE.test(rawPane)
    ? rawPane.replace(/[^A-Za-z0-9._:-]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 16)
    : "";
  const panePart = safePane || "pi";
  const seq = String(++requestSeq).padStart(4, "0");
  const candidate = `dojo-${panePart}-${instanceTag}-${seq}`.slice(0, 64);
  return REQUEST_ID_RE.test(candidate) ? candidate : `dojo-pi-${seq}`;
}

function isoAtOrAfter(floorMs: number): string {
  return new Date(Math.max(floorMs, Date.now())).toISOString();
}

function cliFlagValue(flag: string): string | undefined {
  for (let i = 0; i < process.argv.length - 1; i++) {
    if (process.argv[i] === flag) return process.argv[i + 1];
  }
  return undefined;
}

function resolveSessionId(ctx: any): string | null {
  try {
    const fromGetter = typeof ctx?.sessionManager?.getSessionId === "function"
      ? ctx.sessionManager.getSessionId()
      : undefined;
    const raw = fromGetter ?? ctx?.sessionManager?.sessionId ?? cliFlagValue("--session-id");
    return safeIdentifier(raw, 128) ?? null;
  } catch {
    return null;
  }
}

function effectiveCompactionLayers(pi: any, ctx: any, fallbackLayers: any[]): any[] {
  if (typeof pi?.getSettings === "function") {
    try {
      const loaded = pi.getSettings();
      if (isPlainObject(loaded)) return [isPlainObject(loaded.compaction) ? loaded.compaction : {}];
    } catch {
      // Pi 1.7 throws if getSettings() is called before runtime initialization.
    }
  }
  if (typeof ctx?.isProjectTrusted === "function") {
    try {
      if (ctx.isProjectTrusted() === false) return [fallbackLayers[0] ?? {}];
    } catch {}
  }
  return fallbackLayers;
}

function compactionPointTokens(modelId: string | undefined, contextWindow: number, layers: any[]): number | undefined {
  if (!Number.isSafeInteger(contextWindow) || contextWindow <= 0) return undefined;
  const settings = Object.assign(Object.create(null), ...layers);
  const specific = modelId
    ? Object.assign(Object.create(null), ...layers.map((layer) => layer?.modelOverrides?.["runner/" + modelId]))
    : Object.create(null);
  const enabled = specific.enabled ?? settings.enabled;
  if (enabled === false) return undefined;
  const reserve = specific.reserveTokens ?? settings.reserveTokens ?? 16384;
  if (!Number.isSafeInteger(reserve) || reserve < 0 || contextWindow <= reserve) return undefined;
  return contextWindow - reserve;
}

function chunkHasVisibleOutput(data: unknown): boolean {
  if (!isPlainObject(data)) return false;
  if (data.type === "response.output_text.delta" && typeof data.delta === "string" && data.delta.length > 0) {
    return true;
  }
  if (data.type === "response.function_call_arguments.delta") {
    return true;
  }
  const choice = Array.isArray(data.choices) ? data.choices[0] : undefined;
  if (!isPlainObject(choice)) return false;
  if (typeof choice.text === "string" && choice.text.length > 0) return true;
  if (isPlainObject(choice.delta)) {
    const d = choice.delta;
    if (typeof d.content === "string" && d.content.length > 0) return true;
    if (Array.isArray(d.tool_calls) && d.tool_calls.length > 0) return true;
    if (isPlainObject(d.function_call)) return true;
  }
  if (isPlainObject(choice.message)) {
    const m = choice.message;
    if (typeof m.content === "string" && m.content.length > 0) return true;
    if (Array.isArray(m.content) && m.content.some((part: any) =>
      isPlainObject(part) &&
      part.type !== "thinking" &&
      part.type !== "reasoning" &&
      (typeof part.text !== "string" || part.text.length > 0))) {
      return true;
    }
    if (Array.isArray(m.tool_calls) && m.tool_calls.length > 0) return true;
    if (isPlainObject(m.function_call)) return true;
  }
  return false;
}

function assignDefined(target: Record<string, unknown>, key: string, value: unknown): void {
  if (value !== undefined) target[key] = value;
}

export function sanitizeRunnerTelemetry(raw: unknown): Record<string, unknown> | null {
  if (!isPlainObject(raw)) return null;
  const out: Record<string, unknown> = {};
  assignDefined(out, "prompt_cached_tokens", nonNegInt(raw.prompt_cached_tokens));
  assignDefined(out, "prompt_forked_tokens", nonNegInt(raw.prompt_forked_tokens));
  assignDefined(out, "prompt_eval_tokens", nonNegInt(raw.prompt_eval_tokens));
  assignDefined(out, "generation_tokens", nonNegInt(raw.generation_tokens));
  assignDefined(out, "generation_seconds", nonNegFloat(raw.generation_seconds));
  assignDefined(out, "generation_tok_s", nonNegFloat(raw.generation_tok_s));
  assignDefined(out, "major_page_faults", nonNegInt(raw.major_page_faults));
  assignDefined(out, "page_fault_counter", shortWord(raw.page_fault_counter));
  assignDefined(out, "finish_detail", shortWord(raw.finish_detail));
  assignDefined(out, "prompt_reuse", shortWord(raw.prompt_reuse));
  if (typeof raw.speculative === "boolean") out.speculative = raw.speculative;

  if (isPlainObject(raw.context)) {
    const id = safeIdentifier(raw.context.id, 64);
    const tokens = nonNegInt(raw.context.tokens);
    if (id !== undefined && tokens !== undefined) out.context = { id, tokens };
  }
  if (isPlainObject(raw.timing)) {
    const timing: Record<string, unknown> = {};
    assignDefined(timing, "queue_seconds", nonNegFloat(raw.timing.queue_seconds));
    assignDefined(timing, "tokenize_seconds", nonNegFloat(raw.timing.tokenize_seconds));
    assignDefined(timing, "device_wait_seconds", nonNegFloat(raw.timing.device_wait_seconds));
    assignDefined(timing, "prefill_seconds", nonNegFloat(raw.timing.prefill_seconds));
    assignDefined(timing, "prefill_tokens", nonNegInt(raw.timing.prefill_tokens));
    assignDefined(timing, "prefill_tok_s", nonNegFloat(raw.timing.prefill_tok_s));
    assignDefined(timing, "first_visible_seconds", nonNegFloat(raw.timing.first_visible_seconds));
    if (Object.keys(timing).length > 0) out.timing = timing;
  }
  if (isPlainObject(raw.reasoning_budget)) {
    const rb: Record<string, unknown> = {};
    assignDefined(rb, "max_tokens", nonNegInt(raw.reasoning_budget.max_tokens));
    assignDefined(rb, "tokens", nonNegInt(raw.reasoning_budget.tokens));
    if (typeof raw.reasoning_budget.forced_close === "boolean") rb.forced_close = raw.reasoning_budget.forced_close;
    if (Object.keys(rb).length > 0) out.reasoning_budget = rb;
  }
  if (isPlainObject(raw.loop_guard)) {
    const lg: Record<string, unknown> = {};
    assignDefined(lg, "span", nonNegInt(raw.loop_guard.span));
    assignDefined(lg, "repeats", nonNegInt(raw.loop_guard.repeats));
    assignDefined(lg, "window", nonNegInt(raw.loop_guard.window));
    assignDefined(lg, "max_closes", nonNegInt(raw.loop_guard.max_closes));
    assignDefined(lg, "interventions", nonNegInt(raw.loop_guard.interventions));
    if (typeof raw.loop_guard.ended_turn === "boolean") lg.ended_turn = raw.loop_guard.ended_turn;
    if (Object.keys(lg).length > 0) out.loop_guard = lg;
  }
  if (isPlainObject(raw.decision)) {
    const dec: Record<string, unknown> = {};
    assignDefined(dec, "confirm_below", nonNegFloat(raw.decision.confirm_below));
    assignDefined(dec, "decisions", nonNegInt(raw.decision.decisions));
    assignDefined(dec, "min_chosen_prob", nonNegFloat(raw.decision.min_chosen_prob));
    assignDefined(dec, "min_margin", nonNegFloat(raw.decision.min_margin));
    assignDefined(dec, "at_token", nonNegInt(raw.decision.at_token));
    if (typeof raw.decision.needs_confirmation === "boolean") dec.needs_confirmation = raw.decision.needs_confirmation;
    if (Object.keys(dec).length > 0) out.decision = dec;
  }
  if (isPlainObject(raw.closure)) {
    if (raw.closure.fields === null || raw.closure.fields === undefined) {
      out.closure = { fields: null };
    } else if (isPlainObject(raw.closure.fields)) {
      const syn: string[] = [];
      if (Array.isArray(raw.closure.fields.synthesized)) {
        for (const item of raw.closure.fields.synthesized) {
          const clean = safeClosurePointer(item);
          if (clean !== undefined && syn.length < MAX_CLOSURE_FIELDS) syn.push(clean);
        }
      }
      const comp: string[] = [];
      if (Array.isArray(raw.closure.fields.completed)) {
        for (const item of raw.closure.fields.completed) {
          const clean = safeClosurePointer(item);
          if (clean !== undefined && comp.length < MAX_CLOSURE_FIELDS) comp.push(clean);
        }
      }
      out.closure = { fields: { synthesized: syn, completed: comp } };
    }
  }
  if (isPlainObject(raw.speculation)) {
    const sp: Record<string, unknown> = {};
    assignDefined(sp, "source", sourceWord(raw.speculation.source));
    assignDefined(sp, "rounds", nonNegInt(raw.speculation.rounds));
    assignDefined(sp, "drafted", nonNegInt(raw.speculation.drafted));
    assignDefined(sp, "accepted", nonNegInt(raw.speculation.accepted));
    if (Object.keys(sp).length > 0) out.speculation = sp;
  }
  return out;
}

interface RawUsageCounts {
  promptTokens?: number;
  completionTokens?: number;
  outputTokens?: number;
  totalTokens?: number;
  reasoningTokens?: number;
}

interface ActiveRunnerRequest {
  requestId: string;
  runId: string | null;
  sessionId: string | null;
  modelId: string | undefined;
  contextWindow: number;
  sentMs: number;
  sentAt: string;
  firstVisibleAt: string | null;
  finishReason: string | null;
  sawStream: boolean;
  httpStatus?: number;
  rawUsage: RawUsageCounts;
  runnerTelemetry: Record<string, unknown> | null;
}

function mergeRawUsage(target: RawUsageCounts, raw: unknown): void {
  if (!isPlainObject(raw)) return;
  const prompt = nonNegInt(raw.prompt_tokens ?? raw.input_tokens);
  const completion = nonNegInt(raw.completion_tokens);
  const output = nonNegInt(raw.output_tokens);
  const total = nonNegInt(raw.total_tokens);
  const reasoning = nonNegInt(raw.output_tokens_details?.reasoning_tokens ?? raw.completion_tokens_details?.reasoning_tokens);
  if (prompt !== undefined) target.promptTokens = prompt;
  if (completion !== undefined) target.completionTokens = completion;
  if (output !== undefined) target.outputTokens = output;
  if (total !== undefined) target.totalTokens = total;
  if (reasoning !== undefined) target.reasoningTokens = reasoning;
}

function mapPiStopReason(reason: unknown): string | null {
  if (reason === "toolUse") return "tool_calls";
  if (reason === "stop" || reason === "length") return reason;
  return null;
}

export default async function (pi: any) {
  const instanceTag = `${Date.now().toString(36)}.${(process.pid || 0).toString(36)}.${++extensionLoadSeq}`;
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
  const registeredContextByModel = new Map<string, number>();
  const available = models.filter(m => {
    const limits = modelLimits(m, served);
    const problem = contextProblem(m.id, limits.contextWindow, layers);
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
    } else {
      registeredContextByModel.set(m.id, limits.contextWindow);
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

  let lastSelectedProvider = cliFlagValue("--provider") ?? "runner";
  let currentRunId: string | null = null;
  let inCompaction = false;
  let compactedPending = false;
  let activeRequest: ActiveRunnerRequest | undefined;
  let turnReported = false;

  function isRunnerProvider(ctx: any, explicitProvider?: unknown): boolean {
    if (typeof explicitProvider === "string" && explicitProvider.length > 0) {
      return explicitProvider === "runner";
    }
    if (typeof ctx?.model?.provider === "string" && ctx.model.provider.length > 0) {
      return ctx.model.provider === "runner";
    }
    return lastSelectedProvider === "runner";
  }

  function startRunnerRequest(requestId: string, ctx: any): void {
    const sentMs = Date.now();
    const sentAt = new Date(sentMs).toISOString();
    const modelId = typeof ctx?.model?.id === "string" ? ctx.model.id : cliFlagValue("--model");
    const contextWindow = positive(ctx?.model?.contextWindow, modelId ? registeredContextByModel.get(modelId) : 0);
    const sessionId = resolveSessionId(ctx);
    activeRequest = {
      requestId,
      runId: currentRunId,
      sessionId,
      modelId,
      contextWindow,
      sentMs,
      sentAt,
      firstVisibleAt: null,
      finishReason: null,
      sawStream: false,
      rawUsage: {},
      runnerTelemetry: null,
    };
    report("RunnerTurn", {
      turn: {
        request_id: requestId,
        run_id: currentRunId,
        session_id: sessionId,
        sent_at: sentAt,
      },
    });
  }

  function finalizeActiveRequest(ctx: any, opts: { message?: any; cutOff?: boolean }): void {
    const req = activeRequest;
    if (!req) return;
    activeRequest = undefined;

    const endedAt = isoAtOrAfter(req.sentMs);
    const msg = isPlainObject(opts.message) ? opts.message : undefined;
    const stopReason = msg?.stopReason;
    const abortedOrErrored = Boolean(opts.cutOff) ||
      stopReason === "aborted" ||
      stopReason === "error" ||
      Boolean(ctx?.signal?.aborted);

    let firstVisibleAt = req.firstVisibleAt;
    if (!firstVisibleAt && !req.sawStream && !abortedOrErrored && Array.isArray(msg?.content)) {
      const hasVisibleBlock = msg.content.some((b: any) =>
        isPlainObject(b) &&
        ((b.type === "text" && typeof b.text === "string" && b.text.length > 0) || b.type === "toolCall"));
      if (hasVisibleBlock) firstVisibleAt = endedAt;
    }

    if (!abortedOrErrored && isPlainObject(msg?.usage)) {
      const mu = msg.usage;
      const msgOut = nonNegInt(mu.output);
      const msgTotal = nonNegInt(mu.totalTokens) ||
        ((nonNegInt(mu.input) ?? 0) + (msgOut ?? 0) + (nonNegInt(mu.cacheRead) ?? 0) + (nonNegInt(mu.cacheWrite) ?? 0));
      if (req.rawUsage.completionTokens === undefined && req.rawUsage.outputTokens === undefined && msgOut !== undefined) {
        req.rawUsage.outputTokens = msgOut;
      }
      if (req.rawUsage.totalTokens === undefined && msgTotal > 0) {
        req.rawUsage.totalTokens = msgTotal;
      }
    }

    const finishReason = abortedOrErrored
      ? req.finishReason
      : (req.finishReason ?? shortWord(msg?.rawStopReason) ?? mapPiStopReason(stopReason));

    const usageObj: Record<string, unknown> = {};
    assignDefined(usageObj, "completion_tokens", req.rawUsage.completionTokens);
    assignDefined(usageObj, "output_tokens", req.rawUsage.outputTokens);
    if (req.rawUsage.reasoningTokens !== undefined) {
      usageObj.output_tokens_details = { reasoning_tokens: req.rawUsage.reasoningTokens };
    }
    const usage = Object.keys(usageObj).length > 0 ? usageObj : null;

    let contextTokens: number | null = null;
    const genFromUsage = req.rawUsage.completionTokens ?? req.rawUsage.outputTokens;
    if (req.rawUsage.totalTokens !== undefined && req.rawUsage.totalTokens > 0) {
      contextTokens = req.rawUsage.totalTokens;
    } else if (
      req.rawUsage.promptTokens !== undefined &&
      genFromUsage !== undefined &&
      req.rawUsage.promptTokens + genFromUsage > 0
    ) {
      contextTokens = req.rawUsage.promptTokens + genFromUsage;
    } else if (
      req.runnerTelemetry &&
      typeof req.runnerTelemetry.prompt_cached_tokens === "number" &&
      typeof req.runnerTelemetry.prompt_eval_tokens === "number"
    ) {
      const gen = req.rawUsage.completionTokens ??
        req.rawUsage.outputTokens ??
        (typeof req.runnerTelemetry.generation_tokens === "number" ? req.runnerTelemetry.generation_tokens : 0);
      const sum = req.runnerTelemetry.prompt_cached_tokens + req.runnerTelemetry.prompt_eval_tokens + gen;
      if (sum > 0) contextTokens = sum;
    } else if (typeof ctx?.getContextUsage === "function") {
      try {
        const cu = ctx.getContextUsage();
        const est = nonNegInt(cu?.tokens);
        if (est !== undefined) contextTokens = est;
      } catch {}
    }

    const modelId = typeof ctx?.model?.id === "string" ? ctx.model.id : req.modelId;
    const contextWindow = positive(ctx?.model?.contextWindow, req.contextWindow, modelId ? registeredContextByModel.get(modelId) : 0);
    const compPoint = compactionPointTokens(modelId, contextWindow, effectiveCompactionLayers(pi, ctx, layers));

    const harnessObj: Record<string, unknown> = {};
    if (compPoint !== undefined) harnessObj.compaction_point_tokens = compPoint;
    if (compactedPending) {
      harnessObj.compacted = true;
      compactedPending = false;
    }
    if (abortedOrErrored) harnessObj.cut_off = true;
    const harness = Object.keys(harnessObj).length > 0 ? harnessObj : null;

    const sessionId = req.sessionId ?? resolveSessionId(ctx);

    report("RunnerTurn", {
      turn: {
        request_id: req.requestId,
        run_id: req.runId,
        session_id: sessionId,
        sent_at: req.sentAt,
        first_visible_at: firstVisibleAt,
        ended_at: endedAt,
        finish_reason: finishReason ?? null,
        context_tokens: contextTokens,
        usage,
        harness,
        runner_telemetry: req.runnerTelemetry,
      },
    });
  }

  pi.on("session_start", async (event: any, ctx: any) => {
    if (typeof ctx?.model?.provider === "string") {
      lastSelectedProvider = ctx.model.provider;
    }
    if (activeRequest) finalizeActiveRequest(ctx, { cutOff: true });
    inCompaction = false;
    turnReported = false;
    currentRunId = null;
    if (event?.reason === "new" || event?.reason === "resume" || event?.reason === "fork") {
      compactedPending = false;
    }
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
  pi.on("model_select", async (event: any) => {
    if (typeof event?.model?.provider === "string") {
      lastSelectedProvider = event.model.provider;
    }
  });
  pi.on("session_before_compact", async () => {
    inCompaction = true;
  });
  pi.on("session_compact", async () => {
    inCompaction = false;
    compactedPending = true;
  });
  pi.on("session_compact_failed", async () => {
    inCompaction = false;
  });
  pi.on("before_provider_headers", async (event: any, ctx: any) => {
    if (!isLocalRunnerRole() || !isRunnerProvider(ctx)) return;
    const headers = event?.headers;
    if (!isPlainObject(headers)) return;
    for (const key of Object.keys(headers)) {
      if (key.toLowerCase() === "x-request-id" && key !== "X-Request-Id") {
        delete headers[key];
      }
    }
    const requestId = nextRequestId(instanceTag);
    headers["X-Request-Id"] = requestId;
    if (inCompaction) return;
    if (activeRequest) finalizeActiveRequest(ctx, { cutOff: true });
    turnReported = false;
    startRunnerRequest(requestId, ctx);
  });
  pi.on("after_provider_response", async (event: any) => {
    if (!activeRequest) return;
    if (typeof event?.status === "number") activeRequest.httpStatus = event.status;
  });
  pi.on("provider_stream_event", async (event: any, ctx: any) => {
    if (!activeRequest) return;
    if (typeof event?.provider === "string" && event.provider !== "runner") return;
    activeRequest.sawStream = true;
    const data = event?.data;
    if (!isPlainObject(data)) return;
    if (!activeRequest.firstVisibleAt && chunkHasVisibleOutput(data)) {
      activeRequest.firstVisibleAt = isoAtOrAfter(activeRequest.sentMs);
    }
    const choice = Array.isArray(data.choices) ? data.choices[0] : undefined;
    const reason = shortWord(choice?.finish_reason) ??
      (data.type === "response.completed" && data.response?.status === "completed" ? "stop" : undefined);
    if (reason) activeRequest.finishReason = reason;
    mergeRawUsage(activeRequest.rawUsage, data.usage ?? choice?.usage ?? data.response?.usage);
    const rawRt = isPlainObject(data.runner_telemetry)
      ? data.runner_telemetry
      : (isPlainObject(data.response?.runner_telemetry) ? data.response.runner_telemetry : undefined);
    if (rawRt) {
      activeRequest.runnerTelemetry = sanitizeRunnerTelemetry(rawRt);
      finalizeActiveRequest(ctx, {});
      turnReported = true;
    }
  });
  pi.on("turn_start", async () => {
    inCompaction = false;
    turnReported = false;
  });
  pi.on("message_start", async (event: any, ctx: any) => {
    if (event?.message?.role !== "assistant") return;
    inCompaction = false;
    if (!activeRequest && !turnReported && isLocalRunnerRole() && isRunnerProvider(ctx, event.message?.provider)) {
      startRunnerRequest(nextRequestId(instanceTag), ctx);
    }
  });
  pi.on("message_update", async (event: any) => {
    if (!activeRequest || event?.message?.role !== "assistant") return;
    activeRequest.sawStream = true;
    const ame = event?.assistantMessageEvent;
    if (
      !activeRequest.firstVisibleAt &&
      ((ame?.type === "text_delta" && typeof ame.delta === "string" && ame.delta.length > 0) ||
        ame?.type === "toolcall_start" ||
        ame?.type === "toolcall_delta")
    ) {
      activeRequest.firstVisibleAt = isoAtOrAfter(activeRequest.sentMs);
    }
  });
  pi.on("message_end", async (event: any, ctx: any) => {
    if (event?.message?.role !== "assistant") return;
    if (!isLocalRunnerRole() || !isRunnerProvider(ctx, event.message?.provider)) return;
    if (!activeRequest) {
      if (turnReported || inCompaction) return;
      startRunnerRequest(nextRequestId(instanceTag), ctx);
    }
    finalizeActiveRequest(ctx, { message: event.message });
    turnReported = true;
  });
  pi.on("turn_end", async (event: any, ctx: any) => {
    if (activeRequest) {
      const bad = event?.outcome === "aborted" || event?.outcome === "error";
      const normalStop = activeRequest.finishReason !== null ||
        event?.message?.stopReason === "stop" ||
        event?.message?.stopReason === "length" ||
        event?.message?.stopReason === "toolUse";
      finalizeActiveRequest(ctx, { message: event?.message, cutOff: bad || !normalStop });
    }
    turnReported = false;
  });
  let studioReply = "";
  pi.on("agent_start", async () => {
    studioReply = "";
    inCompaction = false;
    turnReported = false;
    currentRunId = `run-${instanceTag}-${++runSeq}`;
    report("UserPromptSubmit");
  });
  pi.on("agent_end", async (event: any, ctx: any) => {
    studioReply = "";
    const last = event?.messages?.at(-1);
    if (process.env.DOJO_STUDIO === "1" && last?.role === "assistant" && Array.isArray(last.content)) {
      const visible = last.content.filter((part: any) => part?.type === "text" && typeof part.text === "string")
        .map((part: any) => part.text).join("");
      if (Buffer.byteLength(visible) <= 32768) studioReply = visible;
    }
    if (activeRequest) finalizeActiveRequest(ctx, { cutOff: true });
    turnReported = false;
    currentRunId = null;
  });
  pi.on("agent_settled", async (_event: any, ctx: any) => {
    if (activeRequest) finalizeActiveRequest(ctx, { cutOff: true });
    turnReported = false;
    currentRunId = null;
    report("Stop", studioReply && !_event?.aborted ? { last_assistant_message: studioReply } : {});
    studioReply = "";
  });
  pi.on("session_shutdown", async (_event: any, ctx: any) => {
    if (activeRequest) finalizeActiveRequest(ctx, { cutOff: true });
    inCompaction = false;
    turnReported = false;
    currentRunId = null;
    await flushReports();
  });
  pi.on("ui_prompt_start", async () => report("PermissionRequest"));
  pi.on("ui_prompt_end", async () => report("PostToolUse"));
}
