/**
 * Zero the inherited usage cost of forked sessions — once, automatically.
 *
 * `pi --fork`, `/fork` and `/clone` copy the parent session's entries —
 * including their `usage.cost` — into a new session file. Pi's per-session
 * cost totals sum the stored cost fields, so every fork double-counts its
 * inherited history (as long as the parent file still exists to be counted
 * too), which poisons the approximate cost reporting done over the session
 * files.
 *
 * This hooks session_start for every reason: the interactive /fork and
 * /clone flows fire it with reason "fork", but a CLI `pi --fork` boots the
 * forked session like any other, so the event reason can't be trusted. The
 * reliable discriminator is the header: every fork path (SessionManager
 * forkFrom, createBranchedSession) records `parentSession` there. A plain
 * session has no parentSession and returns after one header check.
 *
 * Once-only: after processing, a `fork-cost-zeroed` custom entry is appended
 * (pi.appendEntry — persisted, never sent to LLM context). Every later
 * revival of the fork — reopen, --print run, /reload — sees a native marker
 * (its entry postdates the fork header, so it was appended in this session)
 * and returns immediately, without reading the parent file, so the fork's
 * own subsequent spend can never be touched. A marker that predates the
 * fork header was inherited: forking a processed fork copies its marker, and
 * the grand-fork still needs its own pass — only the entries it inherited
 * from the intermediate fork (the intermediate's own spend) get zeroed.
 * Custom entries are ordinary tree entries, so markers survive /tree
 * navigation to other branches.
 *
 * Semantics of the one pass:
 * - An entry is inherited iff its id exists in the parent file, counting
 *   only parent entries older than the fork header (a parent keeps growing
 *   after the fork, and 8-hex ids can collide across sessions, so parent
 *   entries created later must not match). No timestamp rule on the fork
 *   side: a backward clock step must never zero the fork's own spend.
 * - If the parent file no longer exists, nothing is zeroed: the fork's copy
 *   is then the only record of that spend, so keeping it is the correct
 *   accounting. The marker is still appended — the decision is final.
 * - Cost is zeroed in memory (getEntries() returns the live entry objects
 *   behind /session and the footer) and, when the file exists, on disk via
 *   write-tmp + rename (SessionManager appends with per-call appendFileSync,
 *   no persistent handle, so an atomic rename over the path is safe). The
 *   memory pass gates the disk pass, so the file is rewritten at most once,
 *   on the first open.
 * - totalFromProvider is set to true on zeroed costs so usage aggregation
 *   treats the $0 as final rather than an estimate to recompute.
 * - Token counts are kept — a fork really does re-send that context.
 * - A throw anywhere before the marker is appended leaves the fork
 *   unmarked, so the next revival retries the pass.
 */

import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const MARKER_TYPE = "fork-cost-zeroed";

const ZERO_COST = {
	input: 0,
	output: 0,
	cacheRead: 0,
	cacheWrite: 0,
	total: 0,
	totalFromProvider: true,
};

/**
 * Zero the cost object of a usage record, in place. Returns true only when a
 * non-zero value was actually zeroed, so already-zero entries don't count as
 * changed.
 */
function zeroUsageCost(usage: unknown): boolean {
	if (!usage || typeof usage !== "object" || !("cost" in usage)) return false;
	const cost = (usage as { cost: unknown }).cost;
	if (!cost || typeof cost !== "object") return false;
	const hasSpend = Object.values(cost).some((value) => typeof value === "number" && value !== 0);
	if (!hasSpend) return false;
	(usage as { cost: unknown }).cost = { ...ZERO_COST };
	return true;
}

/** Best-effort JSON.parse: undefined on malformed input. */
function tryParse(line: string): { id?: unknown; timestamp?: unknown; message?: { usage?: unknown }; usage?: unknown } | undefined {
	try {
		return JSON.parse(line);
	} catch {
		return undefined;
	}
}

/**
 * Ids of the parent's entries that predate the fork — the entries a fork
 * copied. Parent entries created after the fork are excluded: their ids may
 * collide with the fork's own entries.
 */
function inheritedIdSet(parent: string, forkTs: string): Set<string> {
	const ids = new Set<string>();
	for (const line of readFileSync(parent, "utf8").split("\n")) {
		const entry = tryParse(line);
		if (typeof entry?.id === "string" && typeof entry.timestamp === "string" && entry.timestamp < forkTs) {
			ids.add(entry.id);
		}
	}
	return ids;
}

/**
 * Zero inherited cost in the session file on disk. Malformed lines pass
 * through untouched (pi's loader skips them too). Returns how many entries
 * were changed; 0 leaves the file as-is.
 */
function rewriteFile(file: string, ids: Set<string>): number {
	const lines = readFileSync(file, "utf8").split("\n");
	let changed = 0;
	const out = lines.map((line, i) => {
		if (i === 0 || !line.trim()) return line;
		const entry = tryParse(line);
		if (!entry || typeof entry.id !== "string" || !ids.has(entry.id)) return line;
		if (!zeroUsageCost(entry.message?.usage) && !zeroUsageCost(entry.usage)) return line;
		changed++;
		return JSON.stringify(entry);
	});
	if (changed > 0) {
		const tmp = `${file}.zerocost.tmp`;
		try {
			writeFileSync(tmp, out.join("\n"));
			renameSync(tmp, file);
		} catch (error) {
			try {
				rmSync(tmp);
			} catch {
				// Best effort — a leftover tmp file is harmless.
			}
			throw error;
		}
	}
	return changed;
}

function zeroForkCost(pi: ExtensionAPI, ctx: ExtensionContext): void {
	const manager = ctx.sessionManager;
	const header = manager.getHeader();
	const forkTs = header?.timestamp;
	const parent = header?.parentSession;
	if (!forkTs || !parent) return; // not a fork — one header check, nothing else

	// Once-only. A native marker (appended by a pass in THIS session, so its
	// entry postdates the fork header) means the fork was processed — never
	// touch it again, not even reading the parent file. A marker older than
	// the fork header was inherited by forking a processed fork: it doesn't
	// count, this session needs its own pass.
	const alreadyDone = manager
		.getEntries()
		.some((entry) => {
			const e = entry as { type?: string; customType?: string; timestamp?: string };
			return e.type === "custom" && e.customType === MARKER_TYPE && !(typeof e.timestamp === "string" && e.timestamp < forkTs);
		});
	if (alreadyDone) return;

	let changed = 0;
	if (existsSync(parent)) {
		const ids = inheritedIdSet(parent, forkTs);
		const isInherited = (id: unknown): boolean => typeof id === "string" && ids.has(id);

		// Memory pass: getEntries() returns the live entry objects the
		// manager, /session and the footer read from — mutate them directly.
		// This also covers a fork whose file has not been written yet (no
		// user or assistant message): the entries serialize with zeroed cost
		// when it is.
		for (const entry of manager.getEntries()) {
			const e = entry as { id?: unknown; message?: { usage?: unknown }; usage?: unknown };
			if (!isInherited(e.id)) continue;
			if (zeroUsageCost(e.message?.usage)) changed++;
			if (zeroUsageCost(e.usage)) changed++;
		}
		if (changed > 0) {
			const file = manager.getSessionFile();
			if (file && existsSync(file)) rewriteFile(file, ids);
			ctx.ui.notify(`fork-cost: zeroed inherited cost on ${changed} entries`, "info");
		}
	}
	// A missing parent means "leave everything" — also a final decision.
	// The marker lands after the zeroing above, so a throw anywhere earlier
	// leaves the fork unmarked and the next revival retries.
	pi.appendEntry(MARKER_TYPE, { zeroed: changed, parent });
}

export default function (pi: ExtensionAPI) {
	pi.on("session_start", async (_event, ctx) => {
		try {
			zeroForkCost(pi, ctx);
		} catch (error) {
			// Never break a session: report and move on. The next revival of
			// the fork retries the pass (the marker is only appended on
			// success).
			ctx.ui.notify(`fork-cost: failed to zero inherited cost: ${String(error)}`, "warning");
		}
	});
}
