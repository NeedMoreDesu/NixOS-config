/**
 * Compact footer — replaces pi's built-in footer stats line with:
 *
 *   ↑input ↓output <p>p <compute>/<ttft>s <d>d <decode>s <tokens>/<window> (<pct>%) $cost
 *
 * Differences from the built-in footer:
 * - no `R` (accumulated cache-read) column and no `CH` cache-hit rate
 * - `p` (prefill) and `d` (decode) tokens per second for the most recent
 *   assistant response, as raw integers. These are llama.cpp's `pp`
 *   (prompt processing) and `tg` (token generation) shortened to one letter
 *   each: the footer is the densest line on the screen and the two rates sit
 *   next to the token totals, so the letters earn their keep over the words;
 *   the prose and the docs keep the long names. The unit suffixes are the
 *   `PP`/`TG` constants below. A local llama.cpp/Radiance server
 *   reports both itself in a `timings` object (`prompt_per_second`,
 *   `predicted_per_second`) and that is preferred: it is compute over compute
 *   time, with cached prompt tokens excluded from the numerator. When a
 *   transport does not expose `timings`, the extension measures instead:
 *   `p` = prompt tokens (input + cache-write, i.e. tokens actually processed)
 *   divided by time to the first streamed token; `d` = output tokens divided
 *   by time from that first token to the end of the response.
 *
 *   `62/62.6s` is the engine's own decomposition of that wait: seconds of
 *   prefill compute / seconds to first token, and the `<decode>s` after `d`
 *   is how long the decode ran, so a whole turn's time is visible:
 *   `430p 6.9/6.9s 31d 104s` spent 6.9 s getting to the first token and
 *   104 s generating. It comes from the `timings`
 *   object llama.cpp and Radiance put on every response (`prompt_ms`,
 *   `ttft_ms`), which is also where `p` and `d` come from when it is
 *   present (`prompt_per_second`, `predicted_per_second`) - the true compute
 *   rate, not tokens-per-second-of-wait. When the two differ, the gap is
 *   everything that was not prefill: prefix-cache restore, admission
 *   queueing behind another request, step-sharing. Without `timings` (remote
 *   providers) `p` falls back to tokens-actually-processed over the measured
 *   time to first token and no pair is shown.
 *
 *   `p` is only reported when the model is served from this machine
 *   (localhost base URL). For remote providers the denominator is internet
 *   RTT plus routing/queueing rather than prefill, and cache accounting is
 *   unreliable — OpenRouter upstreams often report `cached_tokens` as 0 for
 *   prompts that are mostly cache hits, which divides a full 500k-token
 *   prompt by a sub-second TTFT and prints millions. `d` stays on for every
 *   provider: it is an end-to-end decode rate, dominated by the model even
 *   when the network adds a little.
 *   Providers report usage only at the end of the stream (it is zeros while
 *   tokens arrive), so both rates are computed on `message_end`. The line
 *   keeps the last measured rates while the next response streams; they are
 *   not cleared when a request starts, because clearing would blank them for
 *   the whole request and restore them only in the gap between responses.
 *   A response with no prose (a bare tool call, often one chunk in ~0 ms)
 *   does not overwrite `d`, which would otherwise read as an absurd rate.
 *
 *   Against Radiance specifically (the local engine on port 8092), the wait
 *   itself is made visible while a response streams: the extension asks the
 *   engine for `timings_per_token` (its `timings` object on every chunk)
 *   and `return_progress` (prefill progress chunks), and tags each request
 *   with the pi session's name or id (`session_id`), which the engine echoes
 *   per request on `/stats` and names on its dashboard — so the numbers are
 *   attributable to this session even with other sessions sharing the
 *   server. While a response is in flight the speed segment then shows this
 *   response's own numbers instead of the last response's: rates are
 *   averages over the last five seconds — prefill batches cut by their
 *   finish time (one that started 9 s ago counts if it just finished), and
 *   the decode steps of the same window — so they track the current speed
 *   rather than the request's average since start, and the seconds stay in
 *   `compute/wait` form the whole way through — `455p 1.3kp(50%) 2.7/2.9s`
 *   while prefilling (tokens computed so far with progress on the computed
 *   part of the prompt, then prefill clock so far over total wait so far, the gap
 *   being queueing and admission), `447p 5.8/5.9s 63d 1.2s` once decoding
 *   (the engine's pair, frozen, with the decode seconds ticking). `p` is kept
 *   through the whole decode: a prefill batch that finished more than a window
 *   ago leaves the window, and the request's own average prefill rate takes over
 *   rather than dropping the number. While
 *   prefill runs, the previous response's decode numbers stay on screen
 *   until this request's first token, so a chained request does not blank
 *   them for the whole wait. The windows are what stream: on completion the
 *   final rates are averages over the whole request instead — every prefill
 *   batch and every decode step of the response, not just the last window on
 *   screen — paired with the engine's own split of the wait. A Radiance response
 *   whose engine reported no timings at all keeps the last response's rates
 *   rather than inventing client-side ones. Any provider that is not
 *   Radiance keeps the behavior above unchanged: rates appear on
 *   `message_end` only.
 * - context usage shows used/window tokens, with the percentage in parens
 * - cost moves to the end of the line
 *
 * The pwd/branch line and extension status lines are preserved, so
 * `ctx.ui.setStatus()` from other extensions still shows up.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";

function formatTokens(count: number): string {
  if (count < 1000) return count.toString();
  if (count < 1e4) return `${(count / 1000).toFixed(1)}k`;
  if (count < 1e6) return `${Math.round(count / 1000)}k`;
  if (count < 1e7) return `${(count / 1e6).toFixed(1)}M`;
  return `${Math.round(count / 1e6)}M`;
}

type UsageLike = {
  input?: number;
  output?: number;
  cacheRead?: number;
  cacheWrite?: number;
  cost?: { total?: number };
};

type Totals = {
  input: number;
  output: number;
  cacheRead: number;
  cost: number;
};

function addUsage(totals: Totals, usage: UsageLike | undefined): void {
  if (!usage) return;
  totals.input += usage.input ?? 0;
  totals.output += usage.output ?? 0;
  totals.cacheRead += usage.cacheRead ?? 0;
  totals.cost += usage.cost?.total ?? 0;
}

function formatCwd(cwd: string): string {
  const home = process.env.HOME || process.env.USERPROFILE;
  if (!home) return cwd;
  if (cwd === home) return "~";
  if (cwd.startsWith(home + "/")) return `~${cwd.slice(home.length)}`;
  return cwd;
}

type Rates = {
  prefill?: number;
  decode?: number;
  /** Engine-reported: prefill compute, and time to first token, in ms. */
  computeMs?: number;
  ttftMs?: number;
  /** How long the decode ran, in ms, for the same rate. */
  decodeMs?: number;
};

/** The `timings` object llama.cpp and Radiance attach to a response. */
type EngineTimings = {
  prompt_n?: number;
  cache_n?: number;
  prompt_ms?: number;
  prompt_per_second?: number;
  predicted_n?: number;
  predicted_ms?: number;
  predicted_per_second?: number;
  ttft_ms?: number;
  preempted_ms?: number;
};

/**
 * Find a `timings` object anywhere in a parsed provider stream event. The
 * transport wraps it differently per API (a plain chunk, a `data` envelope),
 * so search shallowly rather than guess, and accept the flattened shape too.
 */
function findTimings(value: unknown, depth = 0): EngineTimings | undefined {
  if (depth > 5 || value === null || typeof value !== "object") return undefined;
  const obj = value as Record<string, unknown>;
  for (const candidate of [obj.timings, obj]) {
    if (!candidate || typeof candidate !== "object") continue;
    const t = candidate as EngineTimings;
    if (typeof t.prompt_ms === "number" && typeof t.prompt_per_second === "number") return t;
  }
  for (const nested of Object.values(obj)) {
    const found = findTimings(nested, depth + 1);
    if (found) return found;
  }
  return undefined;
}

type Pending = {
  startedAt: number;
  firstTokenAt?: number;
};

/**
 * Live data for the response in flight, from Radiance's per-chunk extras:
 * `timings_per_token` puts the engine's `timings` (so far) on every chunk,
 * `return_progress` sends prefill progress chunks. Rates are not taken as
 * the engine reports them — those are averages since the request started —
 * but sampled from the delta between successive chunks, so a recent window
 * can be averaged instead: the prefill batches that finished in the last
 * five seconds, and the decode steps of the last five seconds. The prefill
 * memory is cleared when a new
 * request starts; the finished response's decode numbers stay on screen
 * until the new request's first token (see `formatLive`).
 */
type Live = {
  /** Rate of each finished prefill batch (tokens/s), with the client clock
   *  of its completion — the window cuts by finish time. */
  prefillSamples: { t: number; r: number }[];
  /** Decode-step rates (tokens/s), with the client clock of each sample. */
  decodeSamples: { t: number; r: number }[];
  /** Progress on the computed part of the prompt, from the latest chunk.
   *  `computed` is `processed - cached`: the engine counts the cached prefix
   *  as resolved at admission, so only the difference is work in flight.
   *  `clientMs` is the client clock at the chunk's receipt, to interpolate
   *  the engine's clock between the ~9 s batch reports. */
  progress?: { computed: number; total: number; cached: number; timeMs: number; clientMs: number };
  /** Previous progress sample, for the batch delta. */
  lastProgress?: { computed: number; timeMs: number };
  /** Previous `timings` counts, for the step delta. */
  lastTimings?: { predictedN: number; predictedMs: number };
  /** First progress sample and first `timings` counts of the request: with
   *  the last ones, the whole-request average (all prefill batches, all
   *  decode steps) computed at `message_end`, past the on-screen windows. */
  firstProgress?: { computed: number; timeMs: number };
  firstTimings?: { predictedN: number; predictedMs: number };
};

/**
 * Unit suffixes for the two rates: `p` for prefill, `d` for decode. They are
 * llama.cpp's `pp` (prompt processing) and `tg` (token generation) cut to one
 * letter each — the footer is dense and `pp`/`tg` read as opaque next to the
 * token totals, so the short forms won; prose, docs and bench tables keep the
 * engine's names. Change them here and nothing else moves.
 */
const PP = "p";
const TG = "d";

/** How often a live re-render may fire; the engine streams token by token. */
const LIVE_RENDER_INTERVAL_MS = 250;
/** Wall-clock averaging window for both rates. A prefill batch is sampled
 *  when it finishes (~9 s for a cold one here), so its finish time is what
 *  the window cuts by: a batch that started 9 s ago counts if it just
 *  finished, one that finished 9 s ago does not. Between batch reports the
 *  window can hold nothing; the display then falls back to the request's own
 *  average so far. */
const WINDOW_MS = 5000;

function mean(xs: number[]): number | undefined {
  if (xs.length === 0) return undefined;
  return Math.round(xs.reduce((a, b) => a + b, 0) / xs.length);
}

function windowMean(samples: { t: number; r: number }[], now: number): number | undefined {
  return mean(samples.filter((s) => now - s.t <= WINDOW_MS).map((s) => s.r));
}

/**
 * The response's own prefill average, from the engine's first and last
 * progress reports: every prefill batch of the request, over the engine's
 * clock across the same span. This is what the final line reports, and what
 * the live line falls back to once a prefill batch has fallen out of the
 * window — during a long decode the window holds no prefill samples at all,
 * and dropping `p` there would hide a rate that is still this response's.
 */
function wholeRequestPrefill(l: Live): number | undefined {
  const fp = l.firstProgress;
  const lastP = l.progress;
  if (!fp || !lastP || lastP.computed <= fp.computed || lastP.timeMs <= fp.timeMs) return undefined;
  return Math.round(((lastP.computed - fp.computed) / (lastP.timeMs - fp.timeMs)) * 1000);
}

/**
 * Radiance specifically: the local engine that accepts `timings_per_token`,
 * `return_progress` and `session_id` in the request body. Identified by its
 * documented port (8092) or a provider key naming it. Everything else — the
 * other local engines (LFM-VL), remote providers — keeps the old
 * behavior exactly.
 */
function isRadiance(ctx: any): boolean {
  const url = modelEndpoint(ctx);
  if (!url) {
    // No endpoint resolvable (a virtual/router model): the provider name is
    // all there is to go on.
    const provider = ctx.model?.provider;
    const id = typeof provider === "string" ? provider : (provider?.id ?? provider?.name ?? "");
    return /radiance/i.test(String(id));
  }
  if (!isLocalEndpoint(url)) return false;
  try {
    return new URL(url).port === "8092";
  } catch {
    return false;
  }
}

/** The label the engine shows for this request on /stats and its dashboard. */
function sessionLabel(ctx: any): string | undefined {
  try {
    return ctx.sessionManager?.getSessionName?.() || ctx.sessionManager?.getSessionId?.();
  } catch {
    return undefined;
  }
}

function promptTokens(usage: UsageLike | undefined): number {
  return (usage?.input ?? 0) + (usage?.cacheWrite ?? 0);
}

function perSecond(tokens: number, ms: number): number | undefined {
  if (tokens <= 0 || ms <= 0) return undefined;
  return Math.round(tokens / (ms / 1000));
}

function isLocalEndpoint(url: string | undefined): boolean {
  if (!url) return false;
  try {
    const host = new URL(url).hostname.replace(/^\[|\]$/g, "").toLowerCase();
    return (
      host === "localhost" ||
      host === "::1" ||
      host === "0.0.0.0" ||
      host.startsWith("127.") ||
      host.endsWith(".localhost")
    );
  } catch {
    return false;
  }
}

// A model's own baseUrl wins; fall back to the provider endpoint for models
// that only inherit it. A virtual/router model has neither and reports no pp.
function modelEndpoint(ctx: any): string | undefined {
  const model = ctx.model;
  if (typeof model?.baseUrl === "string") return model.baseUrl;
  try {
    const provider = ctx.modelRegistry?.getProvider?.(model?.provider);
    if (typeof provider?.baseUrl === "string") return provider.baseUrl;
  } catch {
    // ignore: no provider resolution, treat as remote
  }
  return undefined;
}

function hasProse(message: unknown): boolean {
  const parts = (message as { content?: unknown })?.content;
  if (!Array.isArray(parts)) return false;
  return parts.some(
    (part) => part?.type === "text" || part?.type === "thinking",
  );
}

/** `0.3`, `8.2`, `62`, `62.6`: the decimal is what shows the gap, so keep it. */
function formatSeconds(ms: number): string {
  const one = (ms / 1000).toFixed(1);
  return one.endsWith(".0") ? one.slice(0, -2) : one;
}

/**
 * The in-flight speed segment, all from the engine's per-chunk data and this
 * response's own samples: during prefill, the recent-batch average (window
 * cut by batch finish time) and the
 * progress on the computed part of the prompt (`processed - cached` over
 * `total - cached` — the cached prefix is restored, not computed, and a
 * display over the whole prompt would barely move on a warm turn, which is
 * when the wait matters); once the first token has landed, the windowed
 * decode average, and the seconds in `compute/wait` form at every point: a
 * prefilling request shows the engine's prefill clock interpolated between
 * batch reports over the total wait so far, a decoding one the engine's
 * frozen prefill pair with the decode seconds ticking.
 */
function formatLive(
  l: Live,
  pending: Pending | undefined,
  engineTimings: EngineTimings | undefined,
  rates: Rates,
): string {
  const now = performance.now();
  // A prefill batch that finished more than a window ago has left the window;
  // fall back to this response's own average prefill rate, and the engine's
  // last resort, so `p` stays on screen through the whole decode.
  const prefillAvg =
    windowMean(l.prefillSamples, now) ??
    wholeRequestPrefill(l) ??
    (typeof engineTimings?.prompt_per_second === "number" && engineTimings.prompt_per_second > 0
      ? Math.round(engineTimings.prompt_per_second)
      : undefined);
  if (l.lastTimings) {
    // Decoding: the windowed step average, the engine's cumulative rate
    // until a window of step deltas exists.
    const cum = engineTimings?.predicted_per_second;
    const tg =
      windowMean(l.decodeSamples, now) ??
      (typeof cum === "number" && cum > 0 ? Math.round(cum) : undefined);
    const parts: string[] = [];
    if (prefillAvg !== undefined) parts.push(`${prefillAvg}${PP}`);
    // The engine's pair, frozen once prefill completes: compute seconds over
    // seconds to first token — the same decomposition the final line keeps.
    const promptMs = engineTimings?.prompt_ms;
    const ttft = engineTimings?.ttft_ms;
    if (typeof promptMs === "number" && typeof ttft === "number") {
      parts.push(`${formatSeconds(promptMs)}/${formatSeconds(ttft)}s`);
    }
    if (tg !== undefined) parts.push(`${tg}${TG}`);
    if (pending?.firstTokenAt !== undefined) {
      parts.push(`${((now - pending.firstTokenAt) / 1000).toFixed(1)}s`);
    }
    return parts.join(" ");
  }
  // Prefill: the seconds in the same `compute/wait` form as everywhere else
  // — the engine's prefill clock (interpolated between batch reports, since
  // a cold batch takes ~9 s to report) over the total wait since the request
  // started; the gap is queueing and admission. They show even before the
  // first batch completes — the wait itself is what is being watched.
  const parts: string[] = [];
  const p = l.progress;
  if (p && p.total > p.cached) {
    const compute = p.total - p.cached;
    // While nothing has been computed yet (no finished batch, no progress
    // past the cached prefix), keep the previous response's p on screen
    // instead of printing an absurd `0p(0%)`.
    const measured =
      prefillAvg ??
      (p.computed > 0 && p.timeMs > 0
        ? Math.round(p.computed / (p.timeMs / 1000))
        : undefined);
    const rate = measured ?? rates.prefill;
    const pct = Math.round((p.computed / compute) * 100);
    parts.push(
      rate !== undefined
        ? `${rate}${PP}(${pct}%)`
        : `${formatTokens(p.computed)}${PP}(${pct}%)`,
    );
  }
  if (pending) {
    const elapsed = (now - pending.startedAt) / 1000;
    if (p && p.total > p.cached) {
      const prefillS = (p.timeMs + (now - p.clientMs)) / 1000;
      parts.push(`${prefillS.toFixed(1)}/${elapsed.toFixed(1)}s`);
    } else {
      parts.push(`${elapsed.toFixed(1)}s`);
    }
  }
  // Decode carry-over: until this request decodes, keep the previous
  // response's decode numbers on screen — a chained request would otherwise
  // blank them for the whole prefill.
  if (rates.decode !== undefined) {
    parts.push(
      `${rates.decode}${TG}${rates.decodeMs === undefined ? "" : ` ${formatSeconds(rates.decodeMs)}s`}`,
    );
  }
  return parts.join(" ");
}

function formatRates(rates: Rates): string {
  const pp = rates.prefill === undefined ? "" : `${rates.prefill}${PP}`;
  const split =
    rates.computeMs === undefined || rates.ttftMs === undefined
      ? ""
      : `${formatSeconds(rates.computeMs)}/${formatSeconds(rates.ttftMs)}s`;
  const tg =
    rates.decode === undefined
      ? ""
      : `${rates.decode}${TG}${rates.decodeMs === undefined ? "" : ` ${formatSeconds(rates.decodeMs)}s`}`;
  return [pp, split, tg].filter(Boolean).join(" ");
}

export default function (pi: ExtensionAPI) {
  // Speeds for the most recent assistant response. These are live measurements,
  // not session entries, so they reset when pi restarts.
  const rates: Rates = {};
  let pending: Pending | null = null;
  // The last `timings` object seen for the response in flight: the engine's own
  // prefill/decode measurement, which the client otherwise cannot know.
  let engineTimings: EngineTimings | undefined;
  let requestRender: (() => void) | undefined;
  // Live per-chunk data for the response in flight (Radiance only).
  let live: Live | undefined;
  let lastLiveRender = 0;
  // Ticks the elapsed-seconds counters between engine chunks (Radiance only).
  let liveTimer: ReturnType<typeof setInterval> | undefined;

  function renderLiveThrottled(): void {
    const now = performance.now();
    if (now - lastLiveRender < LIVE_RENDER_INTERVAL_MS) return;
    lastLiveRender = now;
    requestRender?.();
  }

  // Radiance only: make the wait visible and the request attributable. The
  // engine accepts these body fields (`timings_per_token`: its timings on
  // every chunk; `return_progress`: prefill progress chunks; `session_id`:
  // a label it echoes per request on /stats and shows on its dashboard).
  // Other endpoints keep the payload untouched.
  pi.on("before_provider_request", (event, ctx) => {
    if (!isRadiance(ctx)) return;
    const payload = { ...(event.payload as Record<string, unknown>) };
    payload.timings_per_token = true;
    payload.return_progress = true;
    const label = sessionLabel(ctx);
    if (label) payload.session_id = label;
    return payload;
  });

  pi.on("provider_stream_event", (event) => {
    const data = (event as { data?: unknown }).data;
    const found = findTimings(data);
    if (found) engineTimings = found;
    if (!pending || !live) return;
    const now = performance.now();
    if (found) {
      const n = found.predicted_n;
      const ms = found.predicted_ms;
      if (typeof n === "number" && typeof ms === "number") {
        const prev = live.lastTimings;
        // A step's own rate: the delta between this chunk and the previous
        // one, not the engine's average since the first token.
        if (prev && n > prev.predictedN && ms > prev.predictedMs) {
          live.decodeSamples.push({
            t: now,
            r: ((n - prev.predictedN) / (ms - prev.predictedMs)) * 1000,
          });
        }
        if (!live.firstTimings) live.firstTimings = { predictedN: n, predictedMs: ms };
        live.lastTimings = { predictedN: n, predictedMs: ms };
      }
    }
    const progress = (data as { prompt_progress?: unknown } | undefined)?.prompt_progress;
    if (progress && typeof progress === "object") {
      const p = progress as {
        processed?: unknown;
        total?: unknown;
        cache?: unknown;
        time_ms?: unknown;
      };
      if (typeof p.processed === "number" && typeof p.total === "number") {
        const cached = typeof p.cache === "number" ? p.cache : 0;
        const timeMs = typeof p.time_ms === "number" ? p.time_ms : 0;
        // `processed` includes the cached prefix — the engine counts it as
        // resolved at admission — so the computed tail is the only thing a
        // rate or a progress display should be measured over.
        const computed = Math.max(0, Math.min(p.processed - cached, p.total - cached));
        const prev = live.lastProgress;
        if (prev && computed > prev.computed && timeMs > prev.timeMs) {
          // Sampled at the batch's completion; the window cuts by that.
          live.prefillSamples.push({
            t: now,
            r: ((computed - prev.computed) / (timeMs - prev.timeMs)) * 1000,
          });
        }
        if (!live.firstProgress) live.firstProgress = { computed, timeMs };
        live.lastProgress = { computed, timeMs };
        live.progress = { computed, total: p.total, cached, timeMs, clientMs: now };
      }
    }
    // Drop samples that fell out of the window (prefill by batch finish,
    // decode by step time).
    while (live.decodeSamples.length > 0 && now - live.decodeSamples[0].t > WINDOW_MS) {
      live.decodeSamples.shift();
    }
    while (live.prefillSamples.length > 0 && now - live.prefillSamples[0].t > WINDOW_MS) {
      live.prefillSamples.shift();
    }
    renderLiveThrottled();
  });

  pi.on("message_start", async (event, ctx) => {
    if (event.message?.role !== "assistant") return;
    pending = { startedAt: performance.now() };
    engineTimings = undefined;
    // Radiance only: a fresh window for this request, and a timer so the
    // elapsed seconds keep ticking between engine chunks.
    live = isRadiance(ctx) ? { prefillSamples: [], decodeSamples: [] } : undefined;
    if (live) {
      clearInterval(liveTimer);
      liveTimer = setInterval(() => {
        if (!pending) {
          clearInterval(liveTimer);
          liveTimer = undefined;
          return;
        }
        requestRender?.();
      }, LIVE_RENDER_INTERVAL_MS);
    }
  });

  pi.on("message_update", async (event) => {
    if (!pending || pending.firstTokenAt !== undefined) return;
    const streamEvent = event.assistantMessageEvent as { type?: string } | undefined;
    if (!/^(text|thinking|toolcall)_(start|delta)$/.test(streamEvent?.type ?? "")) return;
    pending.firstTokenAt = performance.now();
  });

  pi.on("message_end", async (event, ctx) => {
    if (event.message?.role !== "assistant" || !pending) return;
    const usage = event.message.usage as UsageLike | undefined;
    const firstTokenAt = pending.firstTokenAt;
    const startedAt = pending.startedAt;
    const timings = engineTimings;
    const l = live;
    pending = null;
    engineTimings = undefined;
    live = undefined;
    clearInterval(liveTimer);
    liveTimer = undefined;
    if (firstTokenAt === undefined) return;

    const ttftMs = firstTokenAt - startedAt;

    if (l && timings) {
      // Radiance with engine timings: one measurement path, live and final
      // alike; the seconds are the engine's own split of the wait. The final
      // rates are whole-request averages — every prefill batch, every decode
      // step — while the five-second windows are only what streamed. No
      // client-side invention: everything is measured off the engine's own
      // counts.
      // Prefill over the whole request: tokens computed from the first to
      // the last batch report, over the engine's clock across the same span.
      const prefillAll = wholeRequestPrefill(l);
      rates.prefill =
        prefillAll ??
        windowMean(l.prefillSamples, performance.now()) ??
        (typeof timings.prompt_per_second === "number"
          ? Math.round(timings.prompt_per_second)
          : undefined);
      rates.computeMs = typeof timings.prompt_ms === "number" ? timings.prompt_ms : undefined;
      rates.ttftMs = typeof timings.ttft_ms === "number" ? timings.ttft_ms : ttftMs;
      // A tool-call-only response arrives as one chunk: its handful of output
      // tokens over a sub-millisecond span is not a decode rate.
      if (
        hasProse(event.message) &&
        typeof timings.predicted_ms === "number" &&
        timings.predicted_ms >= 50
      ) {
        // Decode over the whole request: all predicted tokens between the
        // first and last chunk's timings, over their time span.
        const ft = l.firstTimings;
        const lt = l.lastTimings;
        const decodeAll =
          ft && lt && lt.predictedN > ft.predictedN && lt.predictedMs > ft.predictedMs
            ? Math.round(
                ((lt.predictedN - ft.predictedN) / (lt.predictedMs - ft.predictedMs)) * 1000,
              )
            : undefined;
        rates.decode =
          decodeAll ??
          windowMean(l.decodeSamples, performance.now()) ??
          (typeof timings.predicted_per_second === "number" && timings.predicted_per_second > 0
            ? Math.round(timings.predicted_per_second)
            : undefined);
        rates.decodeMs = timings.predicted_ms;
      }
      requestRender?.();
      return;
    }
    if (l) {
      // Radiance that reported no timings at all (a stream that died before
      // the first chunk): keep the last response's rates rather than invent
      // client-side ones — on Radiance the engine's numbers are the only
      // honest ones.
      requestRender?.();
      return;
    }

    // Usage is only populated at the end of the stream, so this is the only
    // place a prompt-processing rate can be measured. Remote providers are
    // excluded: their "pp" would be network latency and cache-accounting
    // noise, not prefill throughput.
    const local = isLocalEndpoint(modelEndpoint(ctx));
    const engineRate =
      local && timings && typeof timings.prompt_per_second === "number"
        ? Math.round(timings.prompt_per_second)
        : undefined;
    rates.prefill = local ? (engineRate ?? perSecond(promptTokens(usage), ttftMs)) : undefined;
    // The engine's split of the wait, not the client's: prefill compute versus
    // time to first token. Only prefill carries this; without it there is
    // nothing honest to show in the pair.
    rates.computeMs = engineRate === undefined ? undefined : timings?.prompt_ms;
    rates.ttftMs = engineRate === undefined ? undefined : (timings?.ttft_ms ?? ttftMs);

    // A tool-call-only response arrives as one chunk: its handful of output
    // tokens over a sub-millisecond span is not a decode rate.
    const decodeMs = performance.now() - firstTokenAt;
    if (hasProse(event.message) && decodeMs >= 50) {
      const engineDecode =
        local && timings && typeof timings.predicted_per_second === "number" &&
        timings.predicted_per_second > 0
          ? Math.round(timings.predicted_per_second)
          : undefined;
      rates.decode = engineDecode ?? perSecond(usage?.output ?? 0, decodeMs);
      // Same span the rate was computed over, engine-preferred, so the footer
      // says where the turn's time went: prefill seconds, TTFT, decode seconds.
      const engineDecodeMs =
        engineDecode !== undefined && typeof timings?.predicted_ms === "number" &&
        timings.predicted_ms > 0
          ? timings.predicted_ms
          : undefined;
      rates.decodeMs = engineDecodeMs ?? decodeMs;
    }
    requestRender?.();
  });

  pi.on("session_start", async (_event, ctx) => {
    ctx.ui.setFooter((tui, theme, footerData) => {
      requestRender = () => tui.requestRender();
      const unsubscribe = footerData.onBranchChange(() => tui.requestRender());

      return {
        dispose() {
          requestRender = undefined;
          unsubscribe();
        },
        invalidate() {},
        render(width: number): string[] {
          const totals: Totals = {
            input: 0,
            output: 0,
            cacheRead: 0,
            cost: 0,
          };
          for (const entry of ctx.sessionManager.getEntries() as any[]) {
            if (entry.type === "message") {
              addUsage(totals, entry.message?.usage);
            } else if (
              entry.type === "usage" ||
              entry.type === "compaction" ||
              entry.type === "branch_summary"
            ) {
              addUsage(totals, entry.usage);
            }
          }

          const parts: string[] = [];
          if (totals.input) parts.push(`↑${formatTokens(totals.input)}`);
          if (totals.output) parts.push(`↓${formatTokens(totals.output)}`);
          // While a Radiance response streams, show its own live numbers;
          // otherwise — and until the engine reports anything — keep showing
          // the last response's rates.
          const speed =
            (pending && live ? formatLive(live, pending, engineTimings, rates) : "") ||
            formatRates(rates);
          if (speed) parts.push(speed);

          let contextStr = "";
          const contextUsage = ctx.getContextUsage();
          const contextWindow = contextUsage?.contextWindow ?? ctx.model?.contextWindow ?? 0;
          if (contextWindow > 0) {
            const tokens = contextUsage?.tokens;
            const percent = contextUsage?.percent;
            const tokensStr = tokens == null ? "?" : formatTokens(tokens);
            const percentStr = percent == null ? "?" : percent.toFixed(1);
            contextStr = `${tokensStr}/${formatTokens(contextWindow)} (${percentStr}%)`;
            if (percent != null && percent > 90) {
              contextStr = theme.fg("error", contextStr);
            } else if (percent != null && percent > 70) {
              contextStr = theme.fg("warning", contextStr);
            }
          }

          const costPart = totals.cost ? `$${totals.cost.toFixed(3)}` : "";

          // Dim by prefix; a warning/error percent overrides it for its span.
          const statsText = [parts.join(" "), contextStr, costPart].filter(Boolean).join(" ");
          const left = theme.fg("dim", statsText);

          // Right side: model + thinking level, provider-prefixed when scoping
          // makes more than one provider usable.
          let right = ctx.model?.id || "no-model";
          if (ctx.model?.reasoning) {
            const level = ctx.thinkingLevel || "off";
            right += level === "off" ? " • thinking off" : ` • ${level}`;
          }
          const providerCount =
            (footerData as any).getAvailableProviderCount?.() ?? 1;
          if (providerCount > 1 && ctx.model) {
            const prefixed = `(${ctx.model.provider}) ${right}`;
            if (visibleWidth(left) + 2 + visibleWidth(prefixed) <= width) right = prefixed;
          }

          const dimRight = (text: string) => theme.fg("dim", text);

          let line: string;
          const padding = width - visibleWidth(left) - visibleWidth(right);
          if (padding >= 2) {
            line = left + " ".repeat(padding) + dimRight(right);
          } else {
            const availableForRight = width - visibleWidth(left) - 2;
            if (availableForRight > 0) {
              const truncatedRight = truncateToWidth(right, availableForRight, "");
              line =
                left +
                " ".repeat(Math.max(0, width - visibleWidth(left) - visibleWidth(truncatedRight))) +
                dimRight(truncatedRight);
            } else {
              line = left;
            }
          }

          // pwd line: cwd, git branch, session name
          let pwd = formatCwd(ctx.sessionManager.getCwd());
          const branch = footerData.getGitBranch();
          if (branch) pwd += ` (${branch})`;
          const sessionName = ctx.sessionManager.getSessionName();
          if (sessionName) pwd += ` • ${sessionName}`;

          const lines = [
            truncateToWidth(theme.fg("dim", pwd), width, theme.fg("dim", "...")),
            truncateToWidth(line, width, theme.fg("dim", "...")),
          ];

          const statuses = footerData.getExtensionStatuses();
          if (statuses.size > 0) {
            const statusLine = Array.from(statuses.entries())
              .sort(([a], [b]) => a.localeCompare(b))
              .map(([, text]) => text.replace(/[\r\n\t]/g, " ").replace(/ +/g, " ").trim())
              .join(" ");
            lines.push(truncateToWidth(statusLine, width, theme.fg("dim", "...")));
          }

          return lines;
        },
      };
    });
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    clearInterval(liveTimer);
    liveTimer = undefined;
    ctx.ui.setFooter(undefined);
  });
}
