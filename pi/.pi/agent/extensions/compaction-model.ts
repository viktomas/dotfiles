/**
 * Compaction model (global)
 *
 * Routes every compaction (manual /compact, automatic threshold, overflow
 * recovery) to a fixed Sonnet model instead of the active conversation model,
 * via pi's native compact() — prompts, cut points, split-turn summaries, and
 * file tracking are unchanged. If Sonnet is missing, unauthenticated, or fails,
 * returns nothing so pi compacts with the active model.
 *
 * Based on JMHSV/pi-compaction-model v0.1.0 (MIT); simplified to a fixed model.
 */
import { compact, type ExtensionAPI, type ExtensionContext } from "@earendil-works/pi-coding-agent";

// Mirrors pi-ai's RetryPolicy (not re-exported by pi-coding-agent's index).
interface RetryPolicy {
	enabled: boolean;
	maxRetries: number;
	baseDelayMs: number;
	maxAgentDelayMs?: number;
}

const PROVIDER = "anthropic";
const MODEL_ID = "claude-sonnet-5-5";
const THINKING_LEVEL = "medium";

function warn(ctx: ExtensionContext, message: string, error?: unknown): void {
	// console.warn while the TUI runs can garble the screen.
	if (ctx.hasUI) ctx.ui.notify(message, "warning");
	else console.warn(`[compaction-model] ${message}`, error);
}

/** Mirrors SettingsManager.getRetrySettings(): pi's native compaction retries by default. */
function retryPolicy(pi: ExtensionAPI): RetryPolicy | undefined {
	const retry = pi.getSettings().retry;
	if (retry?.enabled === false) return undefined;
	return {
		enabled: true,
		maxRetries: retry?.maxRetries ?? 3,
		baseDelayMs: retry?.baseDelayMs ?? 2000,
		// Optional; pi-ai defaults it to 60s.
		maxAgentDelayMs: retry?.maxAgentDelayMs,
	};
}

/**
 * Hook-provided compactions are marked extension-generated, so pi's preparation
 * will not carry their file lists into the next compaction. Since this
 * extension handles every compaction, restore the lists here to keep file
 * tracking cumulative. Harmless for native previous entries too.
 */
function restorePreviousFileOperations(
	preparation: { fileOps: { read: Set<string>; edited: Set<string> } },
	branchEntries: Array<{ type: string; details?: unknown }>,
): void {
	const previous = [...branchEntries].reverse().find((entry) => entry.type === "compaction");
	if (!previous || typeof previous.details !== "object" || previous.details === null) return;

	const details = previous.details as { readFiles?: unknown; modifiedFiles?: unknown };

	if (Array.isArray(details.readFiles)) {
		for (const path of details.readFiles) {
			if (typeof path === "string") preparation.fileOps.read.add(path);
		}
	}
	if (Array.isArray(details.modifiedFiles)) {
		for (const path of details.modifiedFiles) {
			if (typeof path === "string") preparation.fileOps.edited.add(path);
		}
	}
}

export default function compactionModel(pi: ExtensionAPI): void {
	pi.on("session_before_compact", async (event, ctx) => {
		const model = ctx.modelRegistry.find(PROVIDER, MODEL_ID);
		if (!model) {
			warn(ctx, `Model not found: ${PROVIDER}/${MODEL_ID}; using pi's active model.`);
			return;
		}

		try {
			const auth = await ctx.modelRegistry.getApiKeyAndHeaders(model);
			if (!auth.ok) {
				warn(ctx, `Authentication failed for ${PROVIDER}/${MODEL_ID}: ${auth.error}; using pi's active model.`);
				return;
			}

			// ProviderHeaders allows null values; native compact() expects string-only headers.
			const headers = auth.headers
				? (Object.fromEntries(
						Object.entries(auth.headers).filter((entry): entry is [string, string] => entry[1] !== null),
					) as Record<string, string>)
				: undefined;

			restorePreviousFileOperations(event.preparation, event.branchEntries);

			// Reuse the session's retry policy and any auth-provided baseUrl (proxy/OAuth).
			const summarizerModel = auth.baseUrl ? { ...model, baseUrl: auth.baseUrl } : model;
			const result = await compact(
				event.preparation,
				summarizerModel,
				auth.apiKey,
				headers,
				event.customInstructions,
				event.signal,
				THINKING_LEVEL,
				undefined,
				auth.env,
				retryPolicy(pi),
			);
			return { compaction: result };
		} catch (error) {
			if (event.signal.aborted) {
				// Cancel instead of falling back: pi's default path would run its own
				// auth resolution before noticing the abort.
				return { cancel: true };
			}
			warn(ctx, `Compaction with ${PROVIDER}/${MODEL_ID} failed; using pi's active model.`, error);
			return;
		}
	});
}
