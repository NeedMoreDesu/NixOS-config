/**
 * interrupt-send — "Esc then Enter" in a single keystroke.
 *
 * Default Pi behavior while the agent is busy:
 *   - Enter queues your text as a *steer* (delivered only after the current
 *     assistant turn + its tool calls finish), or as a *follow-up* (Alt+Enter,
 *     delivered after the whole task).
 *   - Esc aborts the run and drops queued messages back into the editor.
 *
 * This extension binds Ctrl+Enter to do both at once:
 *
 *   - Agent busy, you have typed something:
 *       aborts the current run and sends your text immediately, instead of
 *       letting it wait in the steer queue.
 *   - Agent busy, a message is already queued (sent with Enter), editor empty:
 *       aborts the current run and force-delivers the queued message right
 *       away — even though you have not typed anything new.
 *   - Agent idle: behaves like Enter (sends the editor text, if any), so
 *       Ctrl+Enter is a superset of "submit now".
 *
 * How it works: Ctrl+Enter calls ctx.abort() (the programmatic equivalent of
 * Esc). As part of the abort, Pi returns any queued steer/follow-up messages
 * to the editor. We then wait for the run to settle, read the editor (which
 * now holds your typed text plus anything the abort returned), and deliver it
 * with pi.sendUserMessage() — the programmatic equivalent of Enter.
 *
 * A /interrupt-send command is registered alongside the shortcut so the logic
 * can be exercised without depending on the terminal delivering Ctrl+Enter as
 * a distinct key (see caveat below).
 *
 * Caveat — Ctrl+Enter must reach Pi as its own key:
 *   Some terminals (xfce4-terminal, Terminator) and tmux < 3.5 (or tmux without
 *   extended keys) report Ctrl+Enter, Shift+Enter and plain Enter identically.
 *   For tmux 3.5+ add to ~/.tmux.conf:
 *       set -g extended-keys on
 *       set -g extended-keys-format csi-u
 *   then restart the tmux server. If the shortcut never fires, the key is being
 *   collapsed to plain Enter upstream — use /interrupt-send to confirm the
 *   logic itself works, and fix the terminal/tmux key reporting.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

/** Upper bound on how long we wait for an aborted run to settle. */
const SETTLE_TIMEOUT_MS = 5000;
/** Poll interval while waiting for the run to become idle. */
const POLL_MS = 40;

async function waitForIdle(ctx: ExtensionContext): Promise<void> {
	const deadline = Date.now() + SETTLE_TIMEOUT_MS;
	while (!ctx.isIdle() && Date.now() < deadline) {
		await new Promise((resolve) => setTimeout(resolve, POLL_MS));
	}
}

export default function (pi: ExtensionAPI) {
	async function interruptAndSend(ctx: ExtensionContext): Promise<void> {
		const busy = !ctx.isIdle();
		const typed = ctx.ui.getEditorText();

		if (!busy) {
			// Nothing to interrupt; act as "submit now" if there is text.
			if (typed.trim()) {
				pi.sendUserMessage(typed);
			} else {
				ctx.ui.notify("Pi is idle — nothing to interrupt.", "info");
			}
			return;
		}

		const hadPending = ctx.hasPendingMessages();

		// "Esc": abort the current run. Queued steer/follow-up messages are
		// returned to the editor as part of the abort.
		ctx.abort();
		await waitForIdle(ctx);

		// "Enter": deliver whatever is now in the editor — the message you
		// typed plus any queued message the abort just returned.
		const finalText = ctx.ui.getEditorText();
		if (finalText.trim()) {
			pi.sendUserMessage(finalText);
		} else if (hadPending) {
			ctx.ui.notify(
				"Interrupted, but the queued message did not return to the editor.",
				"warning",
			);
		} else {
			ctx.ui.notify("Interrupted.", "info");
		}
	}

	pi.registerShortcut("ctrl+enter", {
		description:
			"Interrupt the current run and send the pending message immediately (Esc+Enter)",
		handler: async (ctx) => interruptAndSend(ctx),
	});

	// Command form: lets the logic be tested without relying on the terminal
	// reporting Ctrl+Enter as a distinct key.
	pi.registerCommand("interrupt-send", {
		description:
			"Interrupt the current run and send the pending/queued message immediately",
		handler: async (_args, ctx) => interruptAndSend(ctx),
	});
}