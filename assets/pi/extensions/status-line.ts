/**
 * Compact footer — replaces pi's built-in footer stats line with:
 *
 *   ↑input ↓output <pp>pp(<pp-all>) <tg>tg <tokens>/<window> (<pct>%) $cost
 *
 * Differences from the built-in footer:
 * - no `R` (accumulated cache-read) column and no `CH` cache-hit rate
 * - `pp` (prompt processing / prefill) and `tg` (token generation / decode)
 *   tokens per second for the most recent assistant response, as raw
 *   integers, using llama.cpp's naming. Pi records no timing, so this
 *   extension measures it: `pp` = prompt tokens (input + cache-write, i.e.
 *   tokens actually processed) divided by time to the first streamed token;
 *   `tg` = output tokens divided by time from that first token to the end of
 *   the response. Cached prompt tokens are excluded, so a warm
 *   prefix reports the rate of the tokens that were really processed.
 *
 *   `pp(N)` in parens is the same span divided the other way: the *whole*
 *   prompt, cached tokens included, over the same time to first token. It is
 *   shown only when the response had cache reads and the two differ (a warm
 *   prefix of 35k plus a 3k tail reads `430pp(5.4k)`), because the pair is
 *   what tells you the wait was mostly prefix restore plus a short tail
 *   rather than a slow prefill. Both are closed-loop achieved rates: the
 *   denominator includes the prefix restore, admission/queueing and any
 *   step-sharing with other requests the server is running, so they sit
 *   below a quiet single-stream benchmark. `tg` has no cache term - it is
 *   every generated token (reasoning included) over first-to-last content
 *   chunk, so a decode step shared with another request's prefill lowers it.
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
  /** The same span with cached prompt tokens counted: whole prompt over TTFT. */
  prefillAll?: number;
  decode?: number;
};

type Pending = {
  startedAt: number;
  firstTokenAt?: number;
};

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

function formatRates(rates: Rates): string {
  let pp = rates.prefill === undefined ? "" : `${rates.prefill}pp`;
  // Only worth the width when cache reads made the two rates differ; on a cold
  // prompt they are the same number and the parens would just repeat it.
  if (pp && rates.prefillAll !== undefined && rates.prefill !== undefined &&
      rates.prefillAll > rates.prefill) {
    pp += `(${rates.prefillAll})`;
  }
  const tg = rates.decode === undefined ? "" : `${rates.decode}tg`;
  return [pp, tg].filter(Boolean).join(" ");
}

export default function (pi: ExtensionAPI) {
  // Speeds for the most recent assistant response. These are live measurements,
  // not session entries, so they reset when pi restarts.
  const rates: Rates = {};
  let pending: Pending | null = null;
  let requestRender: (() => void) | undefined;

  pi.on("message_start", async (event) => {
    if (event.message?.role !== "assistant") return;
    pending = { startedAt: performance.now() };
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
    pending = null;
    if (firstTokenAt === undefined) return;

    // Usage is only populated at the end of the stream, so this is the only
    // place a prompt-processing rate can be measured. Remote providers are
    // excluded: their "pp" would be network latency and cache-accounting
    // noise, not prefill throughput.
    const local = isLocalEndpoint(modelEndpoint(ctx));
    const ttftMs = firstTokenAt - startedAt;
    rates.prefill = local ? perSecond(promptTokens(usage), ttftMs) : undefined;
    rates.prefillAll = local
      ? perSecond(promptTokens(usage) + (usage?.cacheRead ?? 0), ttftMs)
      : undefined;

    // A tool-call-only response arrives as one chunk: its handful of output
    // tokens over a sub-millisecond span is not a decode rate.
    const decodeMs = performance.now() - firstTokenAt;
    if (hasProse(event.message) && decodeMs >= 50) {
      rates.decode = perSecond(usage?.output ?? 0, decodeMs);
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
          const speed = formatRates(rates);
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
