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
 * An abort surfaces "Operation aborted" in two places: as the tool result of
 * every tool call it prevented from running (the model reads that result as
 * part of the context), and as the errorMessage of the aborted assistant
 * message. When the abort comes from this shortcut, both are rewritten to say
 * a priority message caused it (PRIORITY_ABORT_NOTE); a plain Esc abort keeps
 * the original wording.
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
 * with pi.sendUserMessage() — the programmatic equivalent of Enter. The wait
 * is generous because a non-abort-aware tool (e.g. a PDF ingest) can keep the
 * run alive for a while after ctx.abort(); once the agent is idle the send
 * always goes through and starts a fresh turn. We deliberately do NOT queue the
 * message as a steer while the abort is still unwinding: a steer is delivered
 * before the *next* LLM call, which an aborted run never reaches, so it would
 * sit in the queue undelivered. If the run is still unwinding after the settle
 * window, the text is left in the editor (nothing is dropped) and the user is
 * told to press Enter once the tool stops.
 *
 * A /interrupt-send command is registered alongside the shortcut so the logic
 * can be exercised without depending on the terminal delivering the key as a
 * distinct sequence.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

/**
 * Upper bound on how long we wait for an aborted run to settle before giving
 * up on automatic delivery. Generous on purpose: a non-abort-aware tool can
 * hold the run open for a long time, and the wait happens inside the (async,
 * non-blocking) shortcut handler, so waiting longer only ever helps — it turns
 * a "left in the editor" fallback into an automatic delivery.
 */
const SETTLE_TIMEOUT_MS = 300000;
/** Poll interval while waiting for the run to become idle. */
const POLL_MS = 40;

/**
 * An abort surfaces "Operation aborted" as the tool result of every tool call
 * it prevented from running (which the model reads as context) and as the
 * errorMessage of the aborted assistant message. When the abort was triggered
 * by interrupt-send we rewrite both so the transcript — and the model — show
 * the real reason. Change this string to reword the notice.
 */
const PRIORITY_ABORT_NOTE = "Priority message aborted the current action";

/**
 * True from the moment interrupt-send requests an abort until the aborted run
 * has fully settled (see the agent_settled hook). While set, the message_end
 * hook relabels the "Operation aborted" notices this abort produces (tool
 * results and the aborted assistant message), and nothing else — a plain Esc
 * abort leaves them untouched. It is held open across waitForIdle's timeout
 * because a non-abort-aware tool can keep the run alive for much longer than
 * the settle window.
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
		// "Operation aborted" notices it produces.
		priorityAbortActive = true;
		ctx.abort();

		if (typed.trim() || hadPending) {
			ctx.ui.notify(
				"Interrupting — your message will be sent once the current run stops.",
				"info",
			);
		}

		await waitForIdle(ctx);
		// Note: priorityAbortActive is deliberately NOT cleared here. The abort
		// can outlast SETTLE_TIMEOUT_MS when a non-abort-aware tool (e.g. a PDF
		// ingest) is still running, and pi only emits the "Operation aborted"
		// tool results when the run actually unwinds — possibly well after this
		// point. The agent_settled hook below holds the flag until the run is
		// truly done, so even a late relabel still fires.

		// "Enter": deliver whatever is now in the editor — the message you
		// typed plus any queued message the abort just returned.
		const finalText = ctx.ui.getEditorText();
		if (!finalText.trim()) {
			if (hadPending) {
				ctx.ui.notify(
					"Interrupted, but the queued message did not return to the editor.",
					"warning",
				);
			} else {
				ctx.ui.notify("Interrupted.", "info");
			}
			return;
		}

		if (ctx.isIdle()) {
			// Abort settled: deliver immediately (starts a new turn). Clear the
			// editor only after the text has been handed to the sender, so a
			// message that never made it out is never dropped.
			pi.sendUserMessage(finalText);
			ctx.ui.setEditorText("");
		} else {
			// The run is still unwinding. Do NOT queue it as a steer: a steer is
			// delivered before the *next* LLM call, which an aborted run never
			// reaches, so it would sit in the queue undelivered. Keep the text in
			// the editor instead — nothing is lost — and let the user send it once
			// the tool stops.
			ctx.ui.notify(
				"The run is still stopping — your message is kept in the editor. Press Enter to send it.",
				"warning",
			);
		}
	}

	// Relabel pi's generic "Operation aborted" notices when the abort came from
	// interrupt-send, so the context shows the real reason. Scoped by
	// priorityAbortActive so plain Esc aborts are untouched. pi applies the
	// returned message in place on the persisted message, so the model sees the
	// new tool-result text too.
	pi.on("message_end", async (event, _ctx) => {
		if (!priorityAbortActive) return;
		const message = event.message;
		// A tool call the abort prevented from running: pi fills it with an
		// isError tool result whose text is "Operation aborted".
		if (message.role === "toolResult" && message.isError === true) {
			const first = message.content[0];
			if (first?.type !== "text" || first.text !== "Operation aborted") return;
			return {
				message: {
					...message,
					content: [{ type: "text" as const, text: PRIORITY_ABORT_NOTE }],
				},
			};
		}
		// The aborted turn itself: pi records it as an assistant message with
		// stopReason "aborted". At message_end time its errorMessage is still the
		// underlying abort error (e.g. "Request was aborted" / "Request aborted") —
		// the generic "Operation aborted" wording is stamped on afterwards by the
		// TUI's own message_end handler, so matching on errorMessage here could
		// never fire. Match on stopReason instead and set a clearer errorMessage.
		if (message.role === "assistant" && message.stopReason === "aborted") {
			return {
				message: { ...message, errorMessage: PRIORITY_ABORT_NOTE },
			};
		}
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