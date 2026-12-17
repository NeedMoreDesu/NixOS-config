/**
 * interrupt-send — "Esc then Enter" in a single keystroke.
 *
 * Default Pi behavior while the agent is busy:
 *   - Enter queues your text as a *steer* (delivered only after the current
 *     assistant turn + its tool calls finish), or as a *follow-up* (Alt+Enter,
 *     delivered after the whole task).
 *   - Esc aborts the run and drops queued messages back into the editor.
 *
 * This extension binds Ctrl+Q (and Ctrl+Enter) to do both at once:
 *
 *   - Agent busy, you have typed something:
 *       aborts the current run and sends your text immediately, instead of
 *       letting it wait in the steer queue.
 *   - Agent busy, a message is already queued (sent with Enter), editor empty:
 *       aborts the current run and force-delivers the queued message right
 *       away — even though you have not typed anything new.
 *   - Agent idle: behaves like Enter (sends the editor text, if any), so the
 *     shortcut is a superset of "submit now".
 *
 * Once the text has been handed to pi.sendUserMessage() the editor is cleared,
 * so the shortcut leaves no leftover text. The clear is strictly coupled to a
 * hand-off: if there is nothing to send, nothing is cleared — a message that
 * never made it out is never dropped.
 *
 * Pi fills every tool call an abort prevented from running with a generic
 * "Operation aborted" tool result, and the model reads that result as part of
 * the context. When the abort comes from this shortcut, the text is rewritten
 * to say a priority message caused it (PRIORITY_ABORT_NOTE); a plain Esc
 * abort keeps the original wording.
 *
 * Key delivery — why ctrl+q (plus ctrl+enter):
 *   seance embeds a patched libghostty (no1msd/ghostty@seance-patches) whose
 *   key encoder mis-handles Ctrl+Return: it reports the Left-Control PUA
 *   codepoint U+E062 instead of Enter's 13, so Ctrl+Enter never reaches the
 *   pty as a usable key inside seance (Ctrl+<printable> keys encode fine —
 *   Ctrl+G arrives as ESC[103;5u). Ctrl+Q is the chosen substitute: Pi leaves
 *   it unbound on Linux (follow-up uses alt+enter there; ctrl+q is the
 *   Windows/WSL binding) and seance does not grab it, so it reaches Pi cleanly
 *   as ESC[113;5u. xremap remaps CapsLock+Enter -> Ctrl+Q in seance only
 *   (assets/xremap/xremap.yml) to keep that habit working; konsole/ghostty have
 *   no such bug and deliver native Ctrl+Enter, so that is bound too.
 *
 * How it works: the shortcut calls ctx.abort() (the programmatic equivalent of
 * Esc). As part of the abort, Pi returns any queued steer/follow-up messages
 * to the editor. We then wait for the run to settle, read the editor (which
 * now holds your typed text plus anything the abort returned), and deliver it
 * with pi.sendUserMessage() — the programmatic equivalent of Enter. If the
 * abort has not settled by then (a long-running, non-abort-aware tool is still
 * executing), the message is queued with deliverAs:"steer" rather than being
 * rejected, so Pi delivers it once the run stops and nothing is dropped.
 *
 * A /interrupt-send command is registered alongside the shortcut so the logic
 * can be exercised without depending on the terminal delivering the key as a
 * distinct sequence.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

/** Upper bound on how long we wait for an aborted run to settle. */
const SETTLE_TIMEOUT_MS = 5000;
/** Poll interval while waiting for the run to become idle. */
const POLL_MS = 40;

/**
 * Pi marks every tool call an abort prevented from running with this generic
 * tool-result text. When the abort was triggered by interrupt-send we rewrite
 * it so the transcript — and the model, which reads the same tool result —
 * shows the real reason. Change this string to reword the notice.
 */
const PRIORITY_ABORT_NOTE = "Priority message aborted the current action";

/**
 * True from the moment interrupt-send requests an abort until the aborted run
 * has fully settled (see the agent_settled hook). While set, the message_end
 * hook relabels the "Operation aborted" tool results that this abort produces,
 * and nothing else — a plain Esc abort leaves them untouched. It is held open
 * across waitForIdle's timeout because a non-abort-aware tool can keep the run
 * alive for much longer than the settle window.
 */
let priorityAbortActive = false;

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
				ctx.ui.setEditorText("");
			} else {
				ctx.ui.notify("Pi is idle — nothing to interrupt.", "info");
			}
			return;
		}

		const hadPending = ctx.hasPendingMessages();

		// "Esc": abort the current run. Queued steer/follow-up messages are
		// returned to the editor as part of the abort. The flag marks this
		// abort as priority-driven so the message_end hook can relabel the
		// "Operation aborted" tool results it produces.
		priorityAbortActive = true;
		ctx.abort();
		await waitForIdle(ctx);
		// Note: priorityAbortActive is deliberately NOT cleared here. The abort
		// can outlast SETTLE_TIMEOUT_MS when a non-abort-aware tool (e.g. a PDF
		// ingest) is still running, and pi only emits the "Operation aborted"
		// tool results when the run actually unwinds — possibly well after this
		// point. The agent_settled hook below holds the flag until the run is
		// truly done, so even a late relabel still fires.

		// "Enter": deliver whatever is now in the editor — the message you
		// typed plus any queued message the abort just returned. Clear the
		// editor only after the text has been handed to the sender, so a
		// message that never made it out is never dropped.
		const finalText = ctx.ui.getEditorText();
		if (finalText.trim()) {
			if (ctx.isIdle()) {
				// Abort settled: deliver immediately (starts a new turn).
				pi.sendUserMessage(finalText);
			} else {
				// Abort is still unwinding. sendUserMessage with no delivery mode
				// is rejected while pi is processing ("Agent is already
				// processing"), so queue it as a steer instead; pi delivers it
				// once the current run stops.
				pi.sendUserMessage(finalText, { deliverAs: "steer" });
				ctx.ui.notify(
					"Message queued — it will be delivered once the current run stops.",
					"info",
				);
			}
			ctx.ui.setEditorText("");
		} else if (hadPending) {
			ctx.ui.notify(
				"Interrupted, but the queued message did not return to the editor.",
				"warning",
			);
		} else {
			ctx.ui.notify("Interrupted.", "info");
		}
	}

	// Relabel pi's generic "Operation aborted" tool result when the abort came
	// from interrupt-send, so the context shows the real reason. Scoped by
	// priorityAbortActive so plain Esc aborts are untouched. pi applies the
	// returned message in place on the persisted toolResult, so the model sees
	// the new text too.
	pi.on("message_end", async (event, _ctx) => {
		if (!priorityAbortActive) return;
		const message = event.message;
		if (message.role !== "toolResult" || message.isError !== true) return;
		const first = message.content[0];
		if (first?.type !== "text" || first.text !== "Operation aborted") return;
		return {
			message: {
				...message,
				content: [{ type: "text" as const, text: PRIORITY_ABORT_NOTE }],
			},
		};
	});

	// Clear the relabel flag once the aborted run is truly done. pi emits tool
	// results (including any "Operation aborted") before agent_end, and
	// agent_settled fires after that — so the flag stays true for the whole
	// unwind, even when a long-running tool delays the abort past waitForIdle's
	// timeout. Clearing it earlier would leave late "Operation aborted" results
	// with the generic wording.
	pi.on("agent_settled", async () => {
		priorityAbortActive = false;
	});

	const handler = async (ctx: ExtensionContext) => interruptAndSend(ctx);
	const description =
		"Interrupt the current run and send the pending message immediately (Esc+Enter)";

	// ctrl+q is unbound by pi on Linux and reaches pi cleanly inside seance
	// (xremap remaps CapsLock+Enter -> Ctrl+Q there; see assets/xremap/
	// xremap.yml). konsole/ghostty deliver native Ctrl+Enter. Bind both.
	pi.registerShortcut("ctrl+q", { description, handler });
	pi.registerShortcut("ctrl+enter", { description, handler });

	// Command form: lets the logic be tested without relying on the terminal
	// reporting Ctrl+Enter as a distinct key.
	pi.registerCommand("interrupt-send", {
		description:
			"Interrupt the current run and send the pending/queued message immediately",
		handler: async (_args, ctx) => interruptAndSend(ctx),
	});
}