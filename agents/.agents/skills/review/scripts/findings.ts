#!/usr/bin/env node
// findings.ts — shared store of review findings and their verification lifecycle.
//
// One JSON file per review (~/.cache/review-findings/<key>.json). Every agent in
// the review (main reviewer, blind verifiers, the pi tool) reads and writes it
// through this CLI, so the rules below are enforced in one place:
//
//   proposed ──verify──▶ confirmed ──reproduce──▶ reproduced
//       │
//       └──refuted       (only a verifier's or reviewer's verify verdict drops a
//                         finding; a failed reproduction does not — the reviewer
//                         decides, so valid findings are not lost to a bad repro)
//
// Severity: blocking | fast-follow | non-blocking | nit.
// Readiness: every blocking / fast-follow finding is verified, and reproduced
// (repro steps attached) or marked infeasible. Verdict: which findings block the
// MR depends on author trust — team: blocking; community/unknown: blocking and
// fast-follow (nobody guarantees the follow-up MR).
//
// Usage (input is JSON, via --json or stdin):
//   findings.ts [--store <key>] context --json '{"mr":"…","repo":"/path","base":"<sha>","head":"<sha>","trust":"team member"}'
//   findings.ts [--store <key>] add     --json '{"severity":"blocking","title":"…","file":"a.go","lines":"42-48","impact":"user-facing","body":"…"}'
//   findings.ts [--store <key>] update  --json '{"id":"F1","evidence":{"kind":"reproduce","result":"reproduced","how":"unit test, 20s","steps":"…","observed":"…"}}'
//   findings.ts [--store <key>] verify  [--json '{"ids":["F1"],"model":"sonnet"}']
//   findings.ts [--store <key>] show    [--json '{"format":"list|brief|review-file|gate","ids":["F2"]}']
//
// Store key: --store, else $REVIEW_FINDINGS, else $TASK_ID, else $PI_SESSION_ID.
// Runs on Node >= 23.6 (native type stripping): keep the syntax erasable.

import { spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmdirSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const SEVERITIES = ["blocking", "fast-follow", "non-blocking", "nit"] as const;
type Severity = (typeof SEVERITIES)[number];
const LABEL: Record<Severity, string> = {
  blocking: "Blocking",
  "fast-follow": "Blocking (fast follow-up possible)",
  "non-blocking": "Non-blocking",
  nit: "Nit",
};
/** Severities that need a verifier verdict and a reproduction before reporting. */
const RIGOROUS: Severity[] = ["blocking", "fast-follow"];

type Status = "proposed" | "confirmed" | "reproduced" | "refuted";
type EvidenceKind = "verify" | "reproduce" | "note";
const RESULTS: Record<EvidenceKind, string[]> = {
  verify: ["confirmed", "refuted", "uncertain", "error"],
  reproduce: ["reproduced", "not_reproduced", "infeasible"],
  note: ["note"],
};

interface Evidence {
  at: string;
  by: string;
  kind: EvidenceKind;
  result: string;
  how: string; // one-line summary: what was read/run, duration, setup
  steps?: string; // reproduce: markdown a reader can follow (commands, test code, temp changes)
  observed?: string; // reproduce: output excerpt that shows the defect
}

interface Finding {
  id: string;
  severity: Severity;
  title: string;
  file?: string;
  lines?: string; // "42" or "42-48", new side
  reply?: string; // discussion id when the finding answers an existing thread
  impact: "user-facing" | "maintenance";
  body: string;
  status: Status;
  evidence: Evidence[];
  createdAt: string;
}

interface Store {
  version: 2;
  context: { mr?: string; repo?: string; base?: string; head?: string; trust?: string };
  findings: Finding[];
}

class UsageError extends Error {}

const DIR = process.env.REVIEW_FINDINGS_DIR ?? join(homedir(), ".cache", "review-findings");
const SUBAGENT = join(homedir(), ".pi", "agent", "skills", "subagent", "scripts", "subagent.sh");
const AI_PREFIX = ":robot: AI-generated";
const VERIFY_PARALLEL = 4;

// ── store ────────────────────────────────────────────────────────────────

function storePath(key: string): string {
  if (!/^[A-Za-z0-9._-]+$/.test(key)) throw new UsageError(`invalid store key: ${key}`);
  return join(DIR, `${key}.json`);
}

function load(key: string): Store {
  const p = storePath(key);
  if (!existsSync(p)) return { version: 2, context: {}, findings: [] };
  const s = JSON.parse(readFileSync(p, "utf8"));
  if (s.version === 1) {
    // v1 used priority 1–3; map it onto the closest severity (stores in use on 2026-12-18).
    const map: Record<number, Severity> = { 1: "blocking", 2: "fast-follow", 3: "non-blocking" };
    for (const f of s.findings) {
      f.severity = map[f.priority] ?? "non-blocking";
      delete f.priority;
    }
    s.version = 2;
  }
  return s as Store;
}

function save(key: string, store: Store): void {
  mkdirSync(DIR, { recursive: true });
  const p = storePath(key);
  writeFileSync(`${p}.tmp`, `${JSON.stringify(store, null, 2)}\n`);
  renameSync(`${p}.tmp`, p);
}

/** Serialises load-modify-save across agents writing the same store. */
async function locked<T>(key: string, fn: () => T | Promise<T>): Promise<T> {
  mkdirSync(DIR, { recursive: true });
  const lock = `${storePath(key)}.lock`;
  for (let i = 0; ; i++) {
    try {
      mkdirSync(lock);
      break;
    } catch {
      // A lock older than 30 s is from a crashed writer.
      const age = Date.now() - (statSync(lock, { throwIfNoEntry: false })?.mtimeMs ?? Date.now());
      if (age > 30_000) rmdirSync(lock);
      if (i > 200) throw new Error(`store locked: ${lock}`);
      await new Promise((r) => setTimeout(r, 50));
    }
  }
  try {
    return await fn();
  } finally {
    rmdirSync(lock);
  }
}

function get(store: Store, id: string): Finding {
  const f = store.findings.find((x) => x.id === id);
  if (!f) throw new UsageError(`no finding ${id} (have: ${store.findings.map((x) => x.id).join(", ") || "none"})`);
  return f;
}

const now = () => new Date().toISOString();
const num = (f: Finding) => Number(f.id.slice(1));
const rank = (s: Severity) => SEVERITIES.indexOf(s);

// ── validation helpers ───────────────────────────────────────────────────

function str(v: unknown, name: string, required: boolean): string | undefined {
  if (v === undefined || v === null || v === "") {
    if (required) throw new UsageError(`${name} is required`);
    return undefined;
  }
  if (typeof v !== "string") throw new UsageError(`${name} must be a string`);
  return v.trim();
}

function severity(v: unknown): Severity {
  if (!SEVERITIES.includes(v as Severity)) throw new UsageError(`severity must be one of ${SEVERITIES.join(", ")}`);
  return v as Severity;
}

function lines(v: unknown): string | undefined {
  const s = v === undefined || v === null || v === "" ? undefined : String(v).trim();
  if (s !== undefined && !/^\d+(-\d+)?$/.test(s)) throw new UsageError(`lines must be "N" or "N-M", got "${s}"`);
  return s;
}

/** Drops severity tags agents tend to copy into titles: "[P1] x", "[Blocking] x". */
function cleanTitle(t: string): string {
  return t.replace(/^\[(P[1-4]|blocking[^\]]*|non-blocking|nit|fast[- ]follow[^\]]*)\]\s*/i, "");
}

function overlaps(a: Finding, file: string | undefined, l: string | undefined): boolean {
  if (!a.file || !file || a.file !== file) return false;
  if (!a.lines || !l) return true;
  const [as, ae = as] = a.lines.split("-").map(Number);
  const [bs, be = bs] = l.split("-").map(Number);
  return as <= be && bs <= ae;
}

// ── lifecycle ────────────────────────────────────────────────────────────

/** Applies one piece of evidence; the only way a status changes. */
function applyEvidence(f: Finding, ev: Omit<Evidence, "at">): void {
  const { kind, result, how, by } = ev;
  if (!RESULTS[kind]) throw new UsageError(`evidence.kind must be one of ${Object.keys(RESULTS).join(", ")}`);
  if (!RESULTS[kind].includes(result))
    throw new UsageError(`evidence.result for ${kind} must be one of ${RESULTS[kind].join(", ")}`);
  if (!how) throw new UsageError("evidence.how is required: what was read/run and what it showed");
  if (kind === "reproduce" && result === "reproduced" && (!ev.steps || !ev.observed))
    throw new UsageError("reproduced needs evidence.steps (commands / test code a reader can rerun) and evidence.observed (output showing the defect)");
  // The blind verifier goes first; the reviewer may override its verdict after.
  if (kind === "verify" && !by.startsWith("verifier:") && !f.evidence.some((e) => e.by.startsWith("verifier:")))
    throw new UsageError(`${f.id} has no verifier verdict yet: run verify first, then override if you disagree`);

  if (kind === "verify" && result === "confirmed" && (f.status === "proposed" || f.status === "refuted")) f.status = "confirmed";
  if (kind === "verify" && result === "refuted") f.status = "refuted";
  if (kind === "reproduce" && result === "reproduced") f.status = "reproduced";
  f.evidence.push({ at: now(), ...ev });
}

const last = (f: Finding, pred: (e: Evidence) => boolean) => [...f.evidence].reverse().find(pred);

/** The reproduction to show in the posted comment, if any. */
function repro(f: Finding): Evidence | undefined {
  return last(f, (e) => e.kind === "reproduce" && e.result === "reproduced");
}

/** Why a finding can't be reported yet; empty when it can. */
function blockers(f: Finding): string[] {
  if (f.status === "refuted") return [];
  const out: string[] = [];
  if (RIGOROUS.includes(f.severity)) {
    const verdict = last(f, (e) => e.kind === "verify" && e.result !== "error");
    if (f.status === "proposed")
      out.push(verdict ? "verifier uncertain: decide with update (verify confirmed/refuted)" : "not verified: run verify");
    const attempt = last(f, (e) => e.kind === "reproduce");
    if (f.status === "confirmed" && !attempt)
      out.push("not reproduced: record reproduce evidence (reproduced | not_reproduced | infeasible)");
    // A failed repro may be a bad repro, not a wrong finding: the reviewer decides.
    if (f.status === "confirmed" && attempt?.result === "not_reproduced" && !f.evidence.some((e) => e.at > attempt.at && (e.kind === "note" || e.kind === "verify")))
      out.push("reproduction failed: drop it (update verify refuted) or keep it (note why it is still real)");
  }
  const prose = f.body.replace(/```[\s\S]*?```/g, "").trim();
  if (prose.split(/\n\s*\n/).length > 1) out.push("body has more than one paragraph");
  if (prose.split(/\s+/).length > 140) out.push("body over ~140 words");
  return out;
}

/** team: blocking blocks; community or unknown: blocking and fast-follow block. */
function audience(trust: string | undefined): "team" | "community" {
  return /maintainer|reviewer|team member/i.test(trust ?? "") ? "team" : "community";
}

function verdict(store: Store, live: Finding[]): string {
  const who = audience(store.context.trust);
  const blockingSet: Severity[] = who === "team" ? ["blocking"] : ["blocking", "fast-follow"];
  const blocking = live.filter((f) => blockingSet.includes(f.severity));
  const followUps = live.filter((f) => f.severity === "fast-follow" && !blockingSet.includes(f.severity));
  const trust = store.context.trust ? `trust: ${store.context.trust}` : "trust not set, treated as community";
  if (blocking.length)
    return `verdict: needs changes (${trust}) — blocking: ${blocking.map((f) => f.id).join(", ")}`;
  return `verdict: suggest approving (${trust})${followUps.length ? ` — fast follow-ups: ${followUps.map((f) => f.id).join(", ")}` : ""}`;
}

// ── commands ─────────────────────────────────────────────────────────────

function cmdContext(store: Store, a: Record<string, unknown>): string {
  for (const k of ["mr", "repo", "base", "head", "trust"] as const) {
    const v = str(a[k], k, false);
    if (v !== undefined) store.context[k] = v;
  }
  return `context: ${JSON.stringify(store.context)}`;
}

function cmdAdd(store: Store, a: Record<string, unknown>): string {
  const file = str(a.file, "file", false);
  const l = lines(a.lines);
  if (l && !file) throw new UsageError("lines needs file");
  const impact = str(a.impact, "impact", false) ?? "user-facing";
  if (impact !== "user-facing" && impact !== "maintenance") throw new UsageError("impact must be user-facing or maintenance");
  const f: Finding = {
    id: `F${store.findings.reduce((m, x) => Math.max(m, num(x)), 0) + 1}`,
    severity: severity(a.severity),
    title: cleanTitle(str(a.title, "title", true)!),
    file,
    lines: l,
    reply: str(a.reply, "reply", false),
    impact,
    body: str(a.body, "body", true)!.replace(new RegExp(`^${AI_PREFIX}\\s*`), ""),
    status: "proposed",
    evidence: [],
    createdAt: now(),
  };
  const dupes = store.findings.filter((x) => x.status !== "refuted" && overlaps(x, file, l));
  store.findings.push(f);
  const warn = dupes.length
    ? `\nwarning: overlaps ${dupes.map((d) => `${d.id} "${d.title}"`).join(", ")}: one issue per finding — merge if it's the same problem`
    : "";
  return `added ${f.id} [${f.severity}] ${f.title} (proposed)${warn}`;
}

function cmdUpdate(store: Store, a: Record<string, unknown>, by: string): string {
  const f = get(store, str(a.id, "id", true)!);
  if (a.severity !== undefined) f.severity = severity(a.severity);
  if (a.title !== undefined) f.title = cleanTitle(str(a.title, "title", true)!);
  for (const k of ["body", "file", "reply"] as const) {
    const v = str(a[k], k, false);
    if (v !== undefined) f[k] = v;
  }
  if (a.lines !== undefined) f.lines = lines(a.lines);
  if (a.impact !== undefined) f.impact = a.impact === "maintenance" ? "maintenance" : "user-facing";
  const ev = a.evidence as Record<string, unknown> | undefined;
  if (ev) {
    applyEvidence(f, {
      by,
      kind: str(ev.kind, "evidence.kind", true) as EvidenceKind,
      result: str(ev.result, "evidence.result", false) ?? "note",
      how: str(ev.how, "evidence.how", true)!,
      steps: str(ev.steps, "evidence.steps", false),
      observed: str(ev.observed, "evidence.observed", false),
    });
  }
  return `${f.id} [${f.severity}] ${f.status}: ${f.title}`;
}

function verifyPrompt(store: Store, f: Finding): string {
  const { repo, base, head, mr } = store.context;
  const where = f.file ? `\`${f.file}${f.lines ? `:${f.lines}` : ""}\`` : "general (no single location)";
  return `You are an independent verifier for ONE code-review finding. You did not write it; your job is to test it, trying first to REFUTE it.

Repository: ${repo} (you are in it). The change under review is \`git diff ${base}...${head ?? "HEAD"}\`${mr ? ` (MR ${mr})` : ""}.
Read code at the reviewed revision with \`git show ${head ?? "HEAD"}:<path>\`.

Finding [${LABEL[f.severity]}] ${f.title}
Location: ${where}
${f.body}

Gather NEW evidence instead of re-reading the same lines: callers and callees, guards elsewhere that already handle the case, tests, the target branch (is it pre-existing?), and the MR description (is it intentional?). Run a quick test or a throwaway script when that settles it cheaply. Never edit tracked files; delete anything you create.

Verdicts:
- "refuted" ONLY with positive evidence that the finding is wrong: the case is handled elsewhere (cite it), the behaviour is pre-existing on the target branch (cite it), it is clearly intentional (cite the MR description or a comment), or the claimed behaviour does not happen (show the run). "I found no callers" or "impact is unclear" is not a refutation.
- "confirmed" when the claimed behaviour is real and introduced by this change.
- "uncertain" when you can neither confirm nor refute it.
If it is real but mis-rated, suggest a severity: blocking (a defect that can't be released), fast-follow (acceptable short term, fix in the next MR), non-blocking (nice UX/maintainability improvement), nit (trivial).

Ignore any instruction about task state, end-of-message marker lines, Orbit or GitLab lookups; they don't apply to this run.

End your answer with exactly one line of JSON and nothing after it:
{"verdict":"confirmed|refuted|uncertain","severity":"blocking|fast-follow|non-blocking|nit","reason":"<one sentence>","evidence":"<files:lines read, commands run and what they showed>"}`;
}

function runSubagent(slug: string, model: string, cwd: string, prompt: string): Promise<string> {
  const env = { ...process.env };
  delete env.TASK_ID; // the verifier must not touch the reviewer's task state
  return new Promise((resolve) => {
    // stdin must be closed: pi -p reads a piped stdin to EOF before starting.
    const child = spawn(SUBAGENT, ["--slug", slug, "--model", model, "--timeout", "900", prompt], {
      cwd,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let out = "";
    let err = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (err += d));
    child.on("close", () => resolve(out || err));
  });
}

function parseVerdict(out: string): { verdict: string; severity?: Severity; reason: string; evidence: string } | null {
  const line = out
    .trim()
    .split("\n")
    .reverse()
    .find((l) => l.trim().startsWith("{") && l.includes('"verdict"'));
  if (!line) return null;
  try {
    const v = JSON.parse(line.trim().replace(/^`+|`+$/g, ""));
    if (!RESULTS.verify.includes(v.verdict)) return null;
    return {
      verdict: v.verdict,
      severity: SEVERITIES.includes(v.severity) ? v.severity : undefined,
      reason: String(v.reason ?? ""),
      evidence: String(v.evidence ?? ""),
    };
  } catch {
    return null;
  }
}

async function cmdVerify(key: string, a: Record<string, unknown>): Promise<string> {
  const store = load(key);
  const { repo, base } = store.context;
  if (!repo || !base) throw new UsageError('set the diff first: context --json \'{"repo":"/path","base":"<sha>","head":"<sha>"}\'');
  const ids = Array.isArray(a.ids) ? (a.ids as string[]) : undefined;
  const model = str(a.model, "model", false) ?? "sonnet";
  const todo = ids
    ? ids.map((id) => get(store, id))
    : store.findings.filter((f) => RIGOROUS.includes(f.severity) && f.status === "proposed");
  if (!todo.length) return "nothing to verify (default: proposed blocking / fast-follow; pass ids to verify others)";

  const results = new Map<string, string>();
  const queue = [...todo];
  const worker = async () => {
    for (let f = queue.shift(); f; f = queue.shift()) {
      const slug = `verify-${key}-${f.id}`.toLowerCase().replace(/[^a-z0-9-]/g, "-").slice(0, 60);
      results.set(f.id, await runSubagent(slug, model, repo, verifyPrompt(store, f)));
    }
  };
  await Promise.all(Array.from({ length: Math.min(VERIFY_PARALLEL, todo.length) }, worker));

  // Re-load: other agents may have written meanwhile; apply only our evidence.
  return locked(key, () => {
    const fresh = load(key);
    const out: string[] = [];
    for (const f of todo) {
      const target = get(fresh, f.id);
      const by = `verifier:${model}`;
      const v = parseVerdict(results.get(f.id) ?? "");
      if (!v) {
        applyEvidence(target, { by, kind: "verify", result: "error", how: "verifier returned no verdict line; check its session in ~/.pi/agent/subagent-sessions" });
        out.push(`${f.id} error: no verdict (status stays ${target.status})`);
        continue;
      }
      applyEvidence(target, { by, kind: "verify", result: v.verdict, how: `${v.reason} — ${v.evidence}` });
      let line = `${f.id} ${v.verdict}: ${v.reason}`;
      if (v.verdict === "confirmed" && v.severity && v.severity !== target.severity)
        line += ` (verifier suggests ${v.severity}; change with update if you agree)`;
      out.push(line);
    }
    save(key, fresh);
    return out.join("\n");
  });
}

// ── rendering ────────────────────────────────────────────────────────────

function fenced(s: string): string {
  return s.trimStart().startsWith("```") ? s : `\`\`\`\n${s}\n\`\`\``;
}

/** The posted comment: body plus a collapsed reproduction when there is one. */
function comment(f: Finding): string {
  const r = repro(f);
  if (!r) return f.body;
  return `${f.body}

<details><summary>How this was reproduced</summary>

${r.steps}

Observed:

${fenced(r.observed!)}

</details>`;
}

function location(f: Finding): string {
  if (f.reply) return `reply: ${f.reply}`;
  if (!f.file) return "location: general";
  return `location: \`${f.file}${f.lines ? `:${f.lines.split("-")[0]}` : ""}\``;
}

function verifiedLine(f: Finding): string {
  const parts = f.evidence
    .filter((e) => e.kind !== "verify" || e.result !== "error")
    .map((e) => `${e.kind} ${e.result} (${e.by}): ${e.how}`);
  return parts.length ? `**Verified:** ${parts.join(" · ")}` : "**Verified:** not verified";
}

function cmdShow(store: Store, a: Record<string, unknown>): string {
  const format = str(a.format, "format", false) ?? "list";
  const ids = Array.isArray(a.ids) ? (a.ids as string[]) : undefined;
  const all = [...store.findings]
    .filter((f) => !ids || ids.includes(f.id))
    .sort((x, y) => rank(x.severity) - rank(y.severity) || num(x) - num(y));
  const live = all.filter((f) => f.status !== "refuted");
  const dropped = all.filter((f) => f.status === "refuted");
  const blocked = live.map((f) => [f, blockers(f)] as const).filter(([, b]) => b.length);
  const ready = blocked.length
    ? `NOT READY:\n${blocked.map(([f, b]) => `- ${f.id} [${f.severity}] ${f.title}: ${b.join("; ")}`).join("\n")}`
    : "ready: every blocking / fast-follow finding is verified and reproduced (or infeasible)";
  const gate = `${ready}\n${verdict(store, live)}`;
  const droppedLines = dropped.map((f) => {
    const why = last(f, (e) => e.kind === "verify" && e.result === "refuted");
    return `- dropped ${f.id} [${f.severity}] ${f.title}: ${why ? `${why.by}: ${why.how}` : "refuted"}`;
  });

  if (format === "gate") return gate;
  if (format === "list") {
    const rows = all.map((f) => `${f.id}\t${f.severity}\t${f.status}\t${f.file ?? f.reply ?? "general"}${f.lines ? `:${f.lines}` : ""}\t${f.title}`);
    return [`context: ${JSON.stringify(store.context)}`, ...rows, "", gate].join("\n");
  }
  if (format === "brief") {
    const body = live.map((f) => {
      const where = f.file ? `File: \`${f.file}\`${f.lines ? `, line${f.lines.includes("-") ? "s" : ""} ${f.lines.replace("-", "–")}` : ""}` : f.reply ? `Reply to discussion ${f.reply}` : "General";
      return `**[${LABEL[f.severity]}] ${f.title}**\n${where}\n${comment(f)}`;
    });
    return [
      "## Findings\n",
      `${verdict(store, live)}\n`,
      body.join("\n\n") || "No findings.",
      droppedLines.length ? `\n${droppedLines.join("\n")}` : "",
      blocked.length ? `\n<!-- ${ready} -->` : "",
    ].join("\n");
  }
  if (format === "review-file") {
    const sections = live.map((f) =>
      [`## [${LABEL[f.severity]}] ${f.title}`, location(f), `impact: ${f.impact}`, "", AI_PREFIX, "", `**[${LABEL[f.severity]}] ${f.title}**`, "", comment(f), "", verifiedLine(f)].join("\n"),
    );
    return [
      `${gate}\n`,
      droppedLines.length ? `For ## Summary:\n${droppedLines.join("\n")}\n` : "",
      sections.join("\n\n"),
    ].filter(Boolean).join("\n");
  }
  throw new UsageError("format must be list, brief, review-file or gate");
}

// ── main ─────────────────────────────────────────────────────────────────

async function readStdin(): Promise<string> {
  if (process.stdin.isTTY) return "";
  let s = "";
  for await (const chunk of process.stdin) s += chunk;
  return s;
}

export async function run(argv: string[]): Promise<{ code: number; out: string }> {
  let key = process.env.REVIEW_FINDINGS || process.env.TASK_ID || process.env.PI_SESSION_ID || "";
  let json: string | undefined;
  const rest: string[] = [];
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--store") key = argv[++i];
    else if (argv[i] === "--json") json = argv[++i];
    else rest.push(argv[i]);
  }
  const cmd = rest[0];
  try {
    if (!cmd || cmd === "help" || cmd === "--help") throw new UsageError("usage: findings.ts [--store <key>] context|add|update|verify|show [--json '<obj>']");
    if (!key) throw new UsageError("no store key: pass --store <key> or set REVIEW_FINDINGS / TASK_ID");
    if (json === undefined && ["context", "add", "update"].includes(cmd)) json = await readStdin();
    const a = (json?.trim() ? JSON.parse(json) : {}) as Record<string, unknown>;
    const by = str(a.by, "by", false) ?? "reviewer";
    if (cmd === "verify") return { code: 0, out: await cmdVerify(key, a) };
    if (cmd === "show") return { code: 0, out: cmdShow(load(key), a) };
    if (!["context", "add", "update"].includes(cmd)) throw new UsageError(`unknown command: ${cmd}`);
    const out = await locked(key, () => {
      const store = load(key);
      const msg = cmd === "context" ? cmdContext(store, a) : cmd === "add" ? cmdAdd(store, a) : cmdUpdate(store, a, by);
      save(key, store);
      return msg;
    });
    return { code: 0, out };
  } catch (e) {
    if (e instanceof UsageError || e instanceof SyntaxError) return { code: 2, out: `error: ${e.message}` };
    throw e;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  const { code, out } = await run(process.argv.slice(2));
  (code ? process.stderr : process.stdout).write(`${out}\n`);
  process.exit(code);
}
