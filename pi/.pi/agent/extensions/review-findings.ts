/**
 * review-findings Extension
 *
 * One tool, `review_findings`, over the shared findings store of the review
 * skill (~/.agents/skills/review/scripts/findings.ts). The CLI owns the data
 * model and the lifecycle rules (proposed → confirmed → reproduced | refuted,
 * evidence required, blind verifier first, readiness + trust-based verdict); this file only
 * maps tool params onto it so the rules live in one place and agents without
 * this extension (Duo, subagents) can use the same CLI via bash.
 *
 * One tool with an `action` instead of four keeps the schema cost in every
 * session's system prompt small.
 *
 * Store key: $TASK_ID, else this pi session's id — the same default the CLI
 * uses, so bash calls from the same session hit the same file.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { homedir } from "node:os";
import { join } from "node:path";

/**
 * `{type: "string", enum}` like pi-ai's StringEnum (providers without anyOf
 * support), but typed through TypeBox so `params` gets literal types —
 * StringEnum returns a pi-schema Schema, which Type.Object types as unknown.
 */
const StringEnum = <const T extends readonly string[]>(values: T, options: { description?: string } = {}) =>
  Type.Unsafe<T[number]>({ type: "string", enum: [...values], ...options });

const CLI = join(homedir(), ".agents", "skills", "review", "scripts", "findings.ts");

const Evidence = Type.Object({
  kind: StringEnum(["verify", "reproduce", "note"] as const),
  result: Type.Optional(
    Type.String({
      description:
        "verify: confirmed|refuted|uncertain; reproduce: reproduced|not_reproduced|infeasible; note: omit",
    }),
  ),
  how: Type.String({ description: "One line: what was read or run, duration, setup, and what it showed" }),
  steps: Type.Optional(
    Type.String({ description: "reproduce: markdown a reader can rerun — commands, test code, temporary changes" }),
  ),
  observed: Type.Optional(Type.String({ description: "reproduce: output excerpt showing the defect" })),
});

export default function (pi: ExtensionAPI) {
  pi.registerTool({
    name: "review_findings",
    label: "Review findings",
    description:
      "Shared store of code-review findings (review skill). Actions: add (new finding, status proposed); " +
      "update (edit fields, or attach evidence — the only way status changes); verify (blind subagent tries to " +
      "refute each proposed blocking/fast-follow finding, or `ids`; pass repo/base/head/trust on first use); " +
      "show (format list|brief|review-file|gate). Blocking/fast-follow findings need a verifier verdict and a " +
      "reproduction (steps + observed, shown in the comment) or `infeasible`.",
    promptSnippet: "Record, verify and render code-review findings (review skill)",
    // Calls from one message must apply in order (add F1, then update F1).
    executionMode: "sequential",
    parameters: Type.Object({
      action: StringEnum(["add", "update", "verify", "show"] as const),
      id: Type.Optional(Type.String({ description: "update: finding id, e.g. F2" })),
      ids: Type.Optional(Type.Array(Type.String(), { description: "verify/show: limit to these ids" })),
      severity: Type.Optional(
        StringEnum(["blocking", "fast-follow", "non-blocking", "nit"] as const, {
          description:
            "blocking: defect that can't be released; fast-follow: acceptable short term, fix in the next MR; " +
            "non-blocking: nice UX/maintainability gain; nit: trivial",
        }),
      ),
      title: Type.Optional(Type.String()),
      file: Type.Optional(Type.String({ description: "Repo-relative path; omit for a general finding" })),
      lines: Type.Optional(Type.String({ description: '"42" or "42-48", new side of the diff' })),
      reply: Type.Optional(Type.String({ description: "Discussion id when replying to an existing thread" })),
      impact: Type.Optional(StringEnum(["user-facing", "maintenance"] as const)),
      body: Type.Optional(Type.String({ description: "Comment body per the review skill's comment guidelines" })),
      evidence: Type.Optional(Evidence),
      repo: Type.Optional(Type.String({ description: "verify: local repo/worktree path" })),
      base: Type.Optional(Type.String({ description: "verify: diff base, e.g. origin/main or the merge base" })),
      head: Type.Optional(Type.String({ description: "verify: reviewed sha" })),
      mr: Type.Optional(Type.String({ description: "verify: MR url" })),
      trust: Type.Optional(
        Type.String({ description: "verify: AUTHOR_TRUST line, e.g. 'team member' or 'community contribution'" }),
      ),
      model: Type.Optional(Type.String({ description: "verify: subagent model family (default sonnet)" })),
      format: Type.Optional(StringEnum(["list", "brief", "review-file", "gate"] as const)),
    }),

    async execute(_id, params, signal, onUpdate, ctx) {
      const key = process.env.TASK_ID || ctx.sessionManager.getSessionId();
      const { action, repo, base, head, mr, trust, ...rest } = params;
      const call = async (cmd: string, args: object) => {
        const r = await pi.exec("node", [CLI, "--store", key, cmd, "--json", JSON.stringify(args)], {
          signal,
          cwd: ctx.cwd,
        });
        return { ok: r.code === 0, text: (r.code === 0 ? r.stdout : r.stderr || r.stdout).trim() };
      };

      let prefix = "";
      if (action === "verify") {
        if (repo || base || head || mr || trust) {
          const c = await call("context", { repo, base, head, mr, trust });
          if (!c.ok) throw new Error(c.text);
          prefix = `${c.text}\n`;
        }
        onUpdate?.({ content: [{ type: "text", text: "Running blind verifiers…" }], details: {} });
      }
      const r = await call(action, rest);
      // Throwing marks the tool call as failed so the model sees the rule it broke.
      if (!r.ok) throw new Error(r.text);
      return { content: [{ type: "text", text: prefix + r.text }], details: { store: key } };
    },
  });
}
