/**
 * Last reply age + prompt-cache state
 *
 * Footer status line (same segment as the task name — key sorts after
 * "task"), so a session at a glance reads:
 *
 *   "📋 <task> ● last reply 2h ago · cache ○ cold (≈$0.84 re-bill)"
 *
 * The cache half tells me whether the NEXT request will read the previous
 * prompt from the provider's prompt cache (cheap) or re-bill it at the full
 * input rate — the number that decides "compact a long context on an
 * expensive model first, or just send". The re-bill price replicates pi's
 * own `evaluateCacheWarming` math (pi-ai isn't importable from the
 * extensions' tsconfig): a miss is priced at the cache-WRITE rate when the
 * model has one (1.25× input on Anthropic, 2× for 1h writes) rather than
 * plain input, and long-context pricing tiers apply.
 *
 * Warm/cold is an estimate: an entry written or read by the last request
 * expires after the model's DECLARED `promptCache` lifetime. Only models
 * that declare one (a guarantee, e.g. Anthropic's) get a cache state — a
 * provider that caches but publishes no TTL (Fireworks: "at least several
 * minutes") shows `cache —`, since an assumed lifetime would be a guess.
 *
 * Warm anchors, newest wins: the request start of the last successful
 * assistant response (`message.timestamp`, not stream end), or the newest
 * persisted `cache_warm` usage entry (pi writes one only after a successful
 * warming refresh). The retention tier comes from the last real response
 * (a 1h-retention write outlives the short tier), so a 1h conversation
 * counts down against 1h, not 5m. State goes cold on model switches and
 * compactions (the cached prefix is rewritten) and warm again on every
 * successful assistant response, every accepted warming refresh (♨) and a
 * resume within TTL on the same model.
 *
 * - `session_start` (startup/resume/new) and `session_tree` (branch
 *   switch): recompute from the persisted session entries.
 * - `message_end` (assistant): the response just refreshed the entry —
 *   unless it failed or reported no usage, in which case the cache was
 *   never touched.
 * - `cache_warming_decision` with action "warm": a refresh is about to be
 *   sent ("stop" sends nothing and must not re-arm).
 * - `session_compact`: cold — the prefix was rewritten.
 * - `model_select`: cold when the model guarantees a TTL, else no state.
 * - `agent_settled`: last-reply timestamp (covers aborts — that's still
 *   "when the session paused").
 * - A boundary-aligned timer, re-armed by every update(), re-renders
 *   exactly when the text changes (minute ticks; every second in the last
 *   30s of a warm entry) and flips warm to cold at expiry. Timer callbacks
 *   never throw into pi.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

// Sorts after the "task" status key, so on the shared footer status line
// (statuses are joined sorted by key) the task name leads, followed by this
// indicator: "📋 <task name> ● last reply 2h ago · cache ● 3m".
const STATUS_KEY = "task-last-reply";
const IDLE_REFRESH_MS = 30_000;
/** Re-bill estimates below this are noise; hide them. */
const MISS_COST_FLOOR = 0.05;
/** How long after a warming ping the ♨ marker stays up. */
const WARMING_MARKER_MS = 60_000;
/** Assistant outcomes that never touched the provider cache. */
const FAILED_STOP_REASONS = ["error", "pending", "deferred"] as const;

interface CacheUsage {
	cacheRead?: number;
	cacheWrite?: number;
	cacheWrite1h?: number;
	input?: number;
}

type CacheState =
	| { kind: "warm"; warmUntil: number }
	| { kind: "cold" }
	| { kind: "none" };

function formatAgo(ms: number): string {
	const m = Math.max(0, Math.floor(ms / 60_000));
	if (m < 1) return "<1m ago";
	if (m < 60) return `${m}m ago`;
	const h = Math.floor(m / 60);
	if (h < 24) return `${h}h ago`;
	return `${Math.floor(h / 24)}d ago`;
}

/** Seconds countdown inside this window, whole minutes before it. */
const COUNTDOWN_MS = 30_000;

function formatIn(ms: number): string {
	if (ms <= COUNTDOWN_MS) return `${Math.max(0, Math.ceil(ms / 1000))}s`;
	const m = Math.ceil(ms / 60_000);
	if (m < 60) return `${m}m`;
	return `${Math.floor(m / 60)}h`;
}

/** Guaranteed TTL (ms) of the entry the given request leaves behind, from
 * the model's declared `promptCache` tiers. Undefined when the model
 * guarantees no lifetime — such models show no cache state at all. */
function entryTtlMs(
	model: ExtensionContext["model"],
	usage: CacheUsage | undefined,
): number | undefined {
	const pc = model?.promptCache;
	// A 1h-retention write outlives the short tier when the model declares one.
	if ((usage?.cacheWrite1h ?? 0) > 0 && pc?.long) return pc.long * 1000;
	if (pc?.short) return pc.short * 1000;
	return undefined;
}

/** $ per million tokens for `kind` at the given request size, applying the
 * model's long-context pricing tiers (the highest threshold below the
 * request size wins, exactly like pi's `calculateCost`). */
function pricePerMTokens(
	model: ExtensionContext["model"],
	tokens: number,
	kind: "input" | "cacheRead" | "cacheWrite",
): number | undefined {
	const cost = model?.cost;
	if (!cost) return undefined;
	let rates: { input: number; cacheRead: number; cacheWrite: number } = cost;
	for (const tier of cost.tiers ?? []) {
		if (tokens > tier.inputTokensAbove) rates = tier;
	}
	return rates[kind];
}

/** Extra dollars the next request pays when the entry is lost, replicating
 * pi's `evaluateCacheWarming`: a miss re-bills at the cache-write rate when
 * the model has one, else at the input rate, minus what a hit would have
 * cost. Undefined when pricing is unknown. */
function missCostUsd(
	model: ExtensionContext["model"],
	promptTokens: number,
): number | undefined {
	const hit = pricePerMTokens(model, promptTokens, "cacheRead");
	const missKind = (model?.cost?.cacheWrite ?? 0) > 0 ? "cacheWrite" : "input";
	const miss = pricePerMTokens(model, promptTokens, missKind);
	if (hit === undefined || miss === undefined) return undefined;
	return Math.max(0, ((miss - hit) * promptTokens) / 1e6);
}

interface LastReply {
	at: number;
	provider?: string;
	model?: string;
	usage?: CacheUsage;
}

/** Newest of each, scanning the branch backwards: the last assistant
 * message, the last successful warming refresh (pi persists a
 * `kind: "cache_warm"` usage entry only after one), and the most recent
 * compaction. Indices are -1 when absent. */
function scanBranch(ctx: ExtensionContext): {
	reply: LastReply | undefined;
	replyIdx: number;
	warmPingAt: number | undefined;
	warmIdx: number;
	compactionIdx: number;
} {
	const entries = ctx.sessionManager.getBranch();
	let reply: LastReply | undefined;
	let replyIdx = -1;
	let warmPingAt: number | undefined;
	let warmIdx = -1;
	let compactionIdx = -1;
	for (let i = entries.length - 1; i >= 0; i--) {
		const entry = entries[i];
		if (replyIdx === -1 && entry.type === "message" && entry.message.role === "assistant") {
			const m = entry.message;
			reply = {
				at: typeof m.timestamp === "number" ? m.timestamp : Date.parse(entry.timestamp),
				provider: m.provider,
				model: m.model,
				usage: m.usage,
			};
			replyIdx = i;
		} else if (warmIdx === -1 && entry.type === "usage" && entry.kind === "cache_warm") {
			warmPingAt = Date.parse(entry.timestamp);
			warmIdx = i;
		} else if (compactionIdx === -1 && entry.type === "compaction") {
			compactionIdx = i;
		}
		if (replyIdx !== -1 && warmIdx !== -1 && compactionIdx !== -1) break;
	}
	return { reply, replyIdx, warmPingAt, warmIdx, compactionIdx };
}

export default function (pi: ExtensionAPI) {
	let lastAt: number | undefined;
	let cache: CacheState = { kind: "none" };
	/** Retention tier of the last real response, reused by warming pings. */
	let lastTtlMs: number | undefined;
	let lastWarmPing: number | undefined;
	let timer: ReturnType<typeof setTimeout> | undefined;
	let currentCtx: ExtensionContext | undefined;

	const stopTimer = () => {
		if (timer) clearTimeout(timer);
		timer = undefined;
	};

	/** Time until the rendered text next changes: the next minute boundary
	 * of "last reply", or of the cache countdown (every second in its last
	 * 30s), whichever comes first. */
	const tickDelayMs = (): number => {
		const now = Date.now();
		let delay = Infinity;
		if (lastAt !== undefined) {
			const elapsed = Math.max(0, now - lastAt);
			// "ago" changes at the boundary of its displayed unit.
			const unit = elapsed < 3_600_000 ? 60_000 : elapsed < 86_400_000 ? 3_600_000 : 86_400_000;
			delay = unit - (elapsed % unit);
		}
		if (lastWarmPing !== undefined) {
			const d = lastWarmPing + WARMING_MARKER_MS - now;
			if (d > 0) delay = Math.min(delay, d);
		}
		if (cache.kind === "warm") {
			const left = cache.warmUntil - now;
			if (left <= 0) {
				delay = Math.min(delay, 1000);
			} else if (left <= COUNTDOWN_MS) {
				delay = Math.min(delay, left % 1000 || 1000);
			} else {
				delay = Math.min(delay, left - COUNTDOWN_MS, left % 60_000 || 60_000);
			}
		}
		if (!Number.isFinite(delay)) delay = IDLE_REFRESH_MS;
		return Math.max(50, delay + 30);
	};

	const tick = () => {
		try {
			update();
		} catch {
			// A timer callback must never crash pi; the next tick retries.
			scheduleTick();
		}
	};

	const scheduleTick = () => {
		stopTimer();
		timer = setTimeout(tick, tickDelayMs());
	};

	const renderCache = (ctx: ExtensionContext): string => {
		const theme = ctx.ui.theme;
		// No guaranteed TTL → no cache state, whatever the internal state says.
		if (entryTtlMs(ctx.model, undefined) === undefined) {
			return theme.fg("dim", "cache —");
		}
		// Flip an expired entry to cold (the timer tick lands here too).
		if (cache.kind === "warm" && Date.now() >= cache.warmUntil) cache = { kind: "cold" };

		if (cache.kind === "none") return theme.fg("dim", "cache —");

		if (cache.kind === "warm") {
			const left = cache.warmUntil - Date.now();
			const warming =
				lastWarmPing !== undefined && Date.now() - lastWarmPing < WARMING_MARKER_MS;
			const sym = warming ? "♨" : "●";
			const color = left < 60_000 ? "warning" : "success";
			return theme.fg(color, `cache ${sym} ${formatIn(left)}`);
		}

		// Cold: show the estimated re-bill price of the next request.
		let text = theme.fg("warning", "cache ○ cold");
		const usage = ctx.getContextUsage();
		if (usage?.tokens != null) {
			const miss = missCostUsd(ctx.model, usage.tokens);
			if (miss !== undefined && miss >= MISS_COST_FLOOR) {
				text += theme.fg("dim", ` (≈$${miss.toFixed(2)} re-bill)`);
			}
		}
		return text;
	};

	const update = () => {
		if (!currentCtx || currentCtx.mode !== "tui") return;
		const theme = currentCtx.ui.theme;
		const parts: string[] = [];
		if (lastAt !== undefined) {
			parts.push(`${theme.fg("dim", "●")} ${theme.fg("dim", `last reply ${formatAgo(Date.now() - lastAt)}`)}`);
		}
		parts.push(renderCache(currentCtx));
		currentCtx.ui.setStatus(STATUS_KEY, parts.join(theme.fg("dim", " · ")));
		// Every state change goes through here; re-arm for the new state.
		scheduleTick();
	};

	/** Recompute the whole state from the persisted session entries. */
	const recomputeFromEntries = (ctx: ExtensionContext) => {
		currentCtx = ctx;
		lastWarmPing = undefined;
		const scan = scanBranch(ctx);
		// "Last reply" shows regardless of what followed it.
		lastAt = scan.reply?.at;
		if (!scan.reply) {
			lastTtlMs = undefined;
			cache = { kind: "none" };
			return;
		}
		const ttl = entryTtlMs(ctx.model, scan.reply.usage);
		lastTtlMs = ttl;
		if (!ttl) {
			cache = { kind: "none" };
			return;
		}
		const sameModel =
			ctx.model !== undefined &&
			scan.reply.provider === ctx.model.provider &&
			scan.reply.model === ctx.model.id;
		// Warm anchor: the newest of the last reply and the last warming
		// refresh; a compaction newer than that rewrote the prefix.
		const anchorAt =
			scan.warmIdx > scan.replyIdx && scan.warmPingAt !== undefined
				? scan.warmPingAt
				: scan.reply.at;
		const compacted = scan.compactionIdx > Math.max(scan.replyIdx, scan.warmIdx);
		if (!compacted && sameModel && anchorAt + ttl > Date.now()) {
			cache = { kind: "warm", warmUntil: anchorAt + ttl };
		} else {
			cache = { kind: "cold" };
		}
	};

	pi.on("session_start", (_event, ctx) => {
		recomputeFromEntries(ctx);
		update();
		stopTimer();
		if (ctx.mode === "tui") {
			scheduleTick();
		}
	});

	pi.on("session_tree", (_event, ctx) => {
		// A branch switch (with or without a summary) changes the prefix.
		recomputeFromEntries(ctx);
		update();
	});

	pi.on("message_end", (event, ctx) => {
		const m = event.message;
		if (m.role !== "assistant") return;
		currentCtx = ctx;
		const u = m.usage;
		// Failed/aborted responses never touched the cache; neither do
		// responses that report no token usage at all.
		if ((FAILED_STOP_REASONS as readonly string[]).includes(m.stopReason)) return;
		if (!u || (u.input ?? 0) + (u.cacheRead ?? 0) + (u.cacheWrite ?? 0) === 0) return;
		const ttl = entryTtlMs(ctx.model, u);
		lastTtlMs = ttl;
		if (ttl === undefined) {
			cache = { kind: "none" };
		} else {
			// The entry was written when the request STARTED, not when the
			// stream ended; anchor the countdown at the request start.
			const at = typeof m.timestamp === "number" ? m.timestamp : Date.now();
			cache = { kind: "warm", warmUntil: at + ttl };
		}
		update();
	});

	pi.on("cache_warming_decision", (event, ctx) => {
		// Only an accepted decision sends a refresh; "stop" (pi's own or
		// another extension's override) must not re-arm the countdown.
		if (event.action !== "warm") return;
		currentCtx = ctx;
		lastWarmPing = Date.now();
		// The refresh re-arms the entry just before it would expire, keeping
		// the retention tier of the last real response (a 1h conversation
		// pings at 1h cadence, not 5m).
		const ttl = lastTtlMs ?? entryTtlMs(ctx.model, undefined);
		if (ttl) cache = { kind: "warm", warmUntil: Date.now() + ttl };
		update();
	});

	pi.on("model_select", (_event, ctx) => {
		currentCtx = ctx;
		lastWarmPing = undefined;
		// Cache entries are per-model; the new model starts cold when it
		// guarantees a TTL, else it shows no cache state at all.
		cache = entryTtlMs(ctx.model, undefined) ? { kind: "cold" } : { kind: "none" };
		update();
	});

	pi.on("session_compact", (_event, ctx) => {
		currentCtx = ctx;
		lastWarmPing = undefined;
		// The compacted prefix differs from anything cached.
		cache = entryTtlMs(ctx.model, undefined) ? { kind: "cold" } : { kind: "none" };
		update();
	});

	pi.on("agent_settled", (_event, ctx) => {
		currentCtx = ctx;
		lastAt = Date.now();
		update();
	});

	pi.on("session_shutdown", (_event, ctx) => {
		stopTimer();
		lastAt = undefined;
		cache = { kind: "none" };
		lastTtlMs = undefined;
		lastWarmPing = undefined;
		currentCtx = undefined;
		ctx.ui.setStatus(STATUS_KEY, undefined);
	});
}
