/**
 * Compact footer — replaces pi's built-in footer stats line with:
 *
 *   ↑input ↓output <pp>pp <compute>/<ttft>s <tg>tg <decode>s <tokens>/<window> (<pct>%) $cost
 *
 * Differences from the built-in footer:
 * - no `R` (accumulated cache-read) column and no `CH` cache-hit rate
 * - `pp` (prompt processing / prefill) and `tg` (token generation / decode)
 *   tokens per second for the most recent assistant response, as raw
 *   integers, using llama.cpp's naming. A local llama.cpp/Radiance server
 *   reports both itself in a `timings` object (`prompt_per_second`,
 *   `predicted_per_second`) and that is preferred: it is compute over compute
 *   time, with cached prompt tokens excluded from the numerator. When a
 *   transport does not expose `timings`, the extension measures instead:
 *   `pp` = prompt tokens (input + cache-write, i.e. tokens actually processed)
 *   divided by time to the first streamed token; `tg` = output tokens divided
 *   by time from that first token to the end of the response.
 *
 *   `62/62.6s` is the engine's own decomposition of that wait: seconds of
 *   prefill compute / seconds to first token, and the `<decode>s` after `tg`
 *   is how long the decode ran, so a whole turn's time is visible:
 *   `430pp 6.9/6.9s 31tg 104s` spent 6.9 s getting to the first token and
 *   104 s generating. It comes from the `timings`
 *   object llama.cpp and Radiance put on every response (`prompt_ms`,
 *   `ttft_ms`), which is also where `pp` and `tg` come from when it is
 *   present (`prompt_per_second`, `predicted_per_second`) - the true compute
 *   rate, not tokens-per-second-of-wait. When the two differ, the gap is
 *   everything that was not prefill: prefix-cache restore, admission
 *   queueing behind another request, step-sharing. Without `timings` (remote
 *   providers) `pp` falls back to tokens-actually-processed over the measured
 *   time to first token and no pair is shown.
 *
 *   `pp` is only reported when the model is served from this machine
 *   (localhost base URL). For remote providers the denominator is internet
 *   RTT plus routing/queueing rather than prefill, and cache accounting is
 *   unreliable — OpenRouter upstreams often report `cached_tokens` as 0 for
 *   prompts that are mostly cache hits, which divides a full 500k-token
 *   prompt by a sub-second TTFT and prints millions. `tg` stays on for every
 *   provider: it is an end-to-end decode rate, dominated by the model even
 *   when the network adds a little.
 *   Providers report usage only at the end of the stream (it is zeros while
 *   tokens arrive), so both rates are computed on `message_end`. The line
 *   keeps the last measured rates while the next response streams; they are
 *   not cleared when a request starts, because clearing would blank them for
 *   the whole request and restore them only in the gap between responses.
 *   A response with no prose (a bare tool call, often one chunk in ~0 ms)
 *   does not overwrite `tg`, which would otherwise read as an absurd rate.
 *
 *   Against Radiance specifically (the local engine on port 8092), the wait
 *   itself is made visible while a response streams: the extension asks the
 *   engine for `timings_per_token` (its `timings` object on every chunk)
 *   and `return_progress` (prefill progress chunks), and tags each request
 *   with the pi session's name or id (`session_id`), which the engine echoes
 *   per request on `/stats` and names on its dashboard — so the numbers are
 *   attributable to this session even with other sessions sharing the
 *   server. While a response is in flight the speed segment then shows live
 *   numbers instead of the last response's: during prefill the computed
 *   tokens/s so far and the progress on the computed part of the prompt
 *   (`455pp 1.3k/2.6k`), once decoding the running engine rates
 *   (`447pp 63tg`). Both come from
 *   the engine's own per-chunk data; nothing is measured client-side while
 *   streaming. Any provider that is not Radiance — and Radiance responses
 *   before their first chunk — keep the behavior above unchanged: rates
 *   appear on `message_end`, from the final `timings` or the client-side
 *   measurement.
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
 * `return_progress` sends prefill progress chunks. Absent until the engine
 * reports something — a prefill whose first batch has not landed yet, or a
 * non-Radiance endpoint, has neither.
 */
type Live = {
  /** Prefill progress: computed tokens so far over the prompt, engine clock. */
  progress?: { processed: number; total: number; cached: number; timeMs: number };
  /** Engine `prompt_per_second` / `predicted_per_second` so far. */
  prefillRate?: number;
  decodeRate?: number;
};

/** How often a live re-render may fire; the engine streams token by token. */
const LIVE_RENDER_INTERVAL_MS = 250;

/**
 * Radiance specifically: the local engine that accepts `timings_per_token`,
 * `return_progress` and `session_id` in the request body. Identified by its
 * documented port (8092) or a provider key naming it. Everything else — the
 * other local engines (Inkling, LFM-VL), remote providers — keeps the old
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
 * The in-flight speed segment, all from the engine's per-chunk data: during
 * prefill, the computed tokens/s so far (`processed` over the engine's own
 * admission clock) and the progress on the computed part of the prompt
 * (`processed` over `total - cached` — the cached prefix is restored, not
 * computed, and a display over the whole prompt would barely move on a warm
 * turn, which is when the wait matters); once the first token has landed,
 * the running engine rates. Empty until the engine reports anything, so the
 * caller can fall back to the last response's rates.
 */
function formatLive(l: Live): string {
  if (l.decodeRate !== undefined) {
    const pp = l.prefillRate === undefined ? "" : `${l.prefillRate}pp `;
    return `${pp}${l.decodeRate}tg`;
  }
  const p = l.progress;
  if (p && p.timeMs > 0) {
    const compute = Math.max(p.total - p.cached, 0);
    if (compute === 0) return ""; // fully cached: nothing computed to show
    const done = Math.min(p.processed, compute);
    if (done <= 0) return "";
    const rate = Math.round(done / (p.timeMs / 1000));
    return `${rate}pp ${formatTokens(done)}/${formatTokens(compute)}`;
  }
  return "";
}

function formatRates(rates: Rates): string {
  const pp = rates.prefill === undefined ? "" : `${rates.prefill}pp`;
  const split =
    rates.computeMs === undefined || rates.ttftMs === undefined
      ? ""
      : `${formatSeconds(rates.computeMs)}/${formatSeconds(rates.ttftMs)}s`;
  const tg =
    rates.decode === undefined
      ? ""
      : `${rates.decode}tg${rates.decodeMs === undefined ? "" : ` ${formatSeconds(rates.decodeMs)}s`}`;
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
    if (found) {
      engineTimings = found;
      // With `timings_per_token` every chunk carries the engine's rates so
      // far; keep them live for the footer while the response streams.
      if (pending) {
        live = live ?? {};
        if (typeof found.prompt_per_second === "number") {
          live.prefillRate = Math.round(found.prompt_per_second);
        }
        if (typeof found.predicted_per_second === "number" && found.predicted_per_second > 0) {
          live.decodeRate = Math.round(found.predicted_per_second);
        }
        renderLiveThrottled();
      }
    }
    const progress = (data as { prompt_progress?: unknown } | undefined)?.prompt_progress;
    if (pending && progress && typeof progress === "object") {
      const p = progress as {
        processed?: unknown;
        total?: unknown;
        cache?: unknown;
        time_ms?: unknown;
      };
      if (typeof p.processed === "number" && typeof p.total === "number") {
        live = live ?? {};
        live.progress = {
          processed: p.processed,
          total: p.total,
          cached: typeof p.cache === "number" ? p.cache : 0,
          timeMs: typeof p.time_ms === "number" ? p.time_ms : 0,
        };
        renderLiveThrottled();
      }
    }
  });

  pi.on("message_start", async (event) => {
    if (event.message?.role !== "assistant") return;
    pending = { startedAt: performance.now() };
    engineTimings = undefined;
    live = undefined;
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
    pending = null;
    engineTimings = undefined;
    live = undefined;
    if (firstTokenAt === undefined) return;

    // Usage is only populated at the end of the stream, so this is the only
    // place a prompt-processing rate can be measured. Remote providers are
    // excluded: their "pp" would be network latency and cache-accounting
    // noise, not prefill throughput.
    const local = isLocalEndpoint(modelEndpoint(ctx));
    const ttftMs = firstTokenAt - startedAt;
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
          // While a response streams, prefer the live engine numbers (Radiance);
          // otherwise — and until the engine reports anything — keep showing the
          // last response's rates.
          const speed = (pending ? formatLive(live ?? {}) : "") || formatRates(rates);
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
    ctx.ui.setFooter(undefined);
  });
}
