/**
 * Compact footer — replaces pi's built-in footer stats line with:
 *
 *   ↑input ↓output CH<hit>% <tokens>/<window> (<pct>%) $cost
 *
 * Differences from the built-in footer:
 * - no `R` (accumulated cache-read) column; only the latest cache-hit rate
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
  cacheWrite: number;
  cost: number;
};

function addUsage(totals: Totals, usage: UsageLike | undefined): void {
  if (!usage) return;
  totals.input += usage.input ?? 0;
  totals.output += usage.output ?? 0;
  totals.cacheRead += usage.cacheRead ?? 0;
  totals.cacheWrite += usage.cacheWrite ?? 0;
  totals.cost += usage.cost?.total ?? 0;
}

function formatCwd(cwd: string): string {
  const home = process.env.HOME || process.env.USERPROFILE;
  if (!home) return cwd;
  if (cwd === home) return "~";
  if (cwd.startsWith(home + "/")) return `~${cwd.slice(home.length)}`;
  return cwd;
}

export default function (pi: ExtensionAPI) {
  pi.on("session_start", async (_event, ctx) => {
    ctx.ui.setFooter((tui, theme, footerData) => {
      const unsubscribe = footerData.onBranchChange(() => tui.requestRender());

      return {
        dispose: unsubscribe,
        invalidate() {},
        render(width: number): string[] {
          const totals: Totals = {
            input: 0,
            output: 0,
            cacheRead: 0,
            cacheWrite: 0,
            cost: 0,
          };
          // Hit rate of the most recent assistant message, like the built-in
          // footer (it is a per-request figure, not a session average).
          let latestHitRate: number | undefined;

          for (const entry of ctx.sessionManager.getEntries() as any[]) {
            if (entry.type === "message") {
              const message = entry.message;
              const usage: UsageLike | undefined = message?.usage;
              if (!usage) continue;
              addUsage(totals, usage);
              if (message.role === "assistant") {
                const promptTokens =
                  (usage.input ?? 0) + (usage.cacheRead ?? 0) + (usage.cacheWrite ?? 0);
                if (promptTokens > 0) {
                  latestHitRate = ((usage.cacheRead ?? 0) / promptTokens) * 100;
                }
              }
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
          if (latestHitRate !== undefined && (totals.cacheRead > 0 || totals.cacheWrite > 0)) {
            parts.push(`CH${latestHitRate.toFixed(1)}%`);
          }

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
