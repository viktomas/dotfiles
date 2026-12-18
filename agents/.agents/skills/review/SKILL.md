---
name: review
description: Use when asked to review a change in this session — a pasted diff, local changes, a commit, or a GitLab MR by IID, URL or current branch — to validate an MR's problem or challenge its design, or to post findings as MR comments. Not for comment mechanics (`gitlab-mr-comments`).
---

# Review

One rubric for every change. Get the diff and its context, review it, present findings. MR reviews may end with posting comments, but only after I confirm.

## 1. Get the change

- **Pasted diff**: review it as given.
- **Commit**: `git show <sha>`.
- **Local changes**: if the working directory has changes, ask whether I want only the uncommitted changes or the full diff with main. If it's clean (or I want the full diff), find the merge base with main and review from there.
- **GitLab MR** (IID, URL or the current branch's MR): run the context script from the MR's local repo (find it with the `projects` skill; with a URL, pass its IID):

  ```bash
  ~/.agents/skills/review/scripts/get-mr-context.sh [--mr <IID>] [--diff-source local|remote] [--no-diff]
  ```

  It prints `=== TOOLS ===`, `=== BRANCH_STATE ===`, `=== MR_METADATA ===` (slim: identity, author, diff anchors, pipeline, description), `=== AUTHOR_TRUST ===`, `=== MR_SIZE ===`, `=== REVIEW_INSTRUCTIONS ===`, `=== DIFFS ===`. Follow its `hint:` lines (e.g. dirty branch → ask me local vs remote, re-run with `--diff-source`). Treat `REVIEW_INSTRUCTIONS` as repo rules for this review.
  **Re-review** (author answered an earlier round): if this session already ran the script for this MR, re-run it with `--mr <IID> --no-diff`; otherwise run it without the flag (a calling prompt's routing wins). Then run `glab mr note list` — all discussions, not just unresolved ones, because an author can resolve a thread without fixing it — and for each of my earlier threads decide addressed / partly / ignored before adding new findings; don't re-raise points I already made.

## 2. Gather context

- MR description plus every referenced issue and MR (`glab`, or the `gitlab-api` skill). Get as much context as you can on *why* the change exists.
- Relevant `architecture.md` files next to the changed paths (`fd -i architecture.md`).
- If the MR pipeline is green, don't run tests or compilation.

## 3. Issue criteria

Report issues that:

1. Meaningfully impact correctness, performance, security, or maintainability (logic/edge cases, races, injection/auth/secrets, N+1, unbounded work, missing error handling).
2. Are discrete and actionable — one issue per finding.
3. Don't demand rigor inconsistent with the rest of the codebase.
4. Were introduced by the change being reviewed (not pre-existing bugs).
5. Don't rely on unstated assumptions about the codebase or author's intent, and are clearly not intentional.
6. IMPORTANT: Have provable impact — don't speculate that a change may break another part; identify the parts provably affected.
7. Touch untrusted user input (see below).
8. Code comments that explain WHAT the code does. I only want comments that explain WHY.
9. Unnecessary tests — duplicates or tests of something trivial.

Don't flag style nits unless they obscure meaning or break documented standards. Data-structure naming and shape findings ([references/data-structures.md](references/data-structures.md)) are not style nits: their impact is the cost of changing them after merge.

### Untrusted user input

For every new input (CLI flag, input field, URL parameter, config file), trace where it's used and whether it can affect execution. Assume someone will try to exploit it: what's the blast radius, can it run arbitrary code?

- Input from the user (CLI args, global settings in the user's home): running arbitrary code is probably OK.
- Input from a project (untrusted project settings, any repo from the internet): must not trigger arbitrary code without user approval.

### Complexity

Look out for (accidental) complexity — the change may only contribute to it.

- Flag code that seems too complex for the goal/mental model of the logic.
- Suggest a partial re-architecture if it clearly simplifies the code.

### Complexity validation (every review)

Read [references/complexity-validation.md](references/complexity-validation.md) and run it: which requirement, if cut or altered, would make the MR significantly simpler? Its result is mandatory in the output, even when it's "none found".

### Data structures (when triggered)

If the diff adds or changes a type, struct, record class, interface, enum/union, DB schema or migration, API/GraphQL payload, event, config schema, or any persisted/serialized state — or its most complex logic could plausibly be replaced by a data structure — read [references/data-structures.md](references/data-structures.md) **before writing findings** and review every new/changed field for need, naming and shape.

### Review priorities

1. Call out newly added dependencies and explain why they're needed.
2. Prefer simple, direct solutions over wrappers or abstractions without clear value.
3. Favor fail-fast behavior; avoid logging-and-continue patterns that hide errors.
4. Prefer predictable production behavior; crashing beats silent degradation.
5. Check errors against codes or stable identifiers, never error messages.

### Severity

Each finding gets one severity (store value → label in its title):
- `blocking` → **[Blocking]**: introduces a defect that can't be released.
- `fast-follow` → **[Blocking (fast follow-up possible)]**: a correctness issue acceptable short term (e.g. a UI inconsistency) or a maintainability issue that must be fixed in the next MR, but needn't block this one.
- `non-blocking` → **[Non-blocking]**: would improve UX or maintainability; not critical.
- `nit` → **[Nit]**: small nice-to-have (simplify or add a comment, simplify a test).

**What blocks the MR** depends on the `AUTHOR_TRUST` line:
- GitLab team member (project maintainer / project reviewer / team member): only `blocking`. With none, suggest approving; `fast-follow` findings are posted and fixed in the next MR.
- Community contribution or trust unknown: `blocking` and `fast-follow`. We can't know the contributor will come back for a follow-up.

### Findings store

Record every finding in the shared store as you find it, never only in prose: the `review_findings` pi tool (`action: add`), or without it `scripts/findings.ts add --json '{…}'` (same fields; usage in the script header). It numbers findings (`F1`…), warns on overlapping ones, and owns the lifecycle `proposed → confirmed → reproduced | refuted`. Status changes only through evidence (`action: update` with `evidence: {kind, result, how}`); the first `verify` verdict must come from `action: verify` (pass `repo`, `base`, `head` and `trust`), which runs one blind subagent per `blocking` / `fast-follow` finding that tries to refute it with new evidence and may suggest another severity. Only a `verify refuted` verdict drops a finding; a failed reproduction makes you decide. A `reproduced` record needs `steps` (commands, test code, temporary changes a reader can rerun) and `observed` (the output); they're rendered into the comment as a collapsed `<details>` section. `action: show` renders the `## Findings` section (`format: brief`) and the gate (`format: gate`): readiness, plus the trust-based verdict above.

## 4. Output: the brief

The brief explains the MR to me; write it so I understand the change without opening the diff first. Present it as your final message, unless the calling prompt says where to write it (`/review-to-post` writes it to a file and opens it in a tab). Sections, in order:

1. `# ` followed by the MR title you would use (not the original), linked to the MR URL as a markdown link
2. `(from project maintainer / project reviewer / team member / community contribution / trust unknown)`: copy the `trust:` line from this session's `AUTHOR_TRUST` output, or the review file's recorded `trust:` — the file's value wins when this session's run says `unknown`. If neither exists, run the context script first; if it still says `unknown`, write `(trust unknown)`. Never infer the trust line — it is about trust: maintainers and employees have an incentive to make the MR good.
   Directly after it, on the same line, add the size from `MR_SIZE`: `· N files, +A / −R` (e.g. `(from team member · 12 files, +340 / −85)`). If `MR_SIZE` says unknown, omit the size; never estimate it. Raw counts include lockfiles/generated files — if the diff is clearly dominated by those, say so briefly (`, mostly generated`).
3. `## Verdict 👍/👎: suggest approving / needs changes`, from the `verdict:` line of `show` (see Severity: what blocks depends on trust). With no findings, say explicitly that the code looks good.
4. `## Why and how`: why the change is needed (cite the issue) and how it achieves the goal.
5. `## Key snippets`: five snippets that best tell the story of the change, explaining how the key parts work.
6. `## Complexity hot spots`: the places with the highest complexity.
7. `## Simplification opportunities`: from complexity validation; always present.
8. `## Data structures`: only when triggered.
9. `## Problem validation` / `## Solution validation`: only after a deep check (see Deep checks).
10. `## Findings`: paste `review_findings` `show` `format: brief` (refuted findings come out as `dropped` lines; readiness is not required for the initial brief). Each finding renders as:

   ```
   **[Blocking] Title of finding**
   File: `path/to/file.ext`, lines 42–48
   Why it's a problem, when it happens, what it affects.
   ```

### Comment guidelines

1. Be clear about why the issue is a problem.
2. Communicate severity appropriately — don't exaggerate.
3. Be brief — at most 1 paragraph.
4. Keep code snippets under 3 lines, in inline code or code blocks. The reproduction goes in the `<details>` section the store renders, not in the paragraph.
5. Use \`\`\`suggestion blocks ONLY for concrete replacement code (minimal lines, no commentary inside). Preserve the exact leading whitespace of the replaced lines.
6. State the scenarios/environments where the issue arises. IMPORTANT: focus on the impact on the user or app stability.
7. Matter-of-fact tone — helpful, not accusatory.
8. Write for quick comprehension without close reading.
9. No flattery or filler ("Great job...").

## 5. Posting (MR reviews only)

End an MR review by asking whether to post the findings. **Never post without my confirmation.** To post immediately, use `scripts/post-comment.sh` — see [references/posting.md](references/posting.md). For draft comments I publish myself, use the `gitlab-mr-comments` skill (`note`).

## Deep checks (on request only)

Expensive or slow checks, never part of the default flow. Run one only when I ask ("validate the problem", "challenge the design") or via the `/deep-review` prompt:

- [references/problem-validation.md](references/problem-validation.md): is the MR needed at all? Traces requirements to issues, who sanctioned the problem, how it ranks against the team's other work.
- [references/solution-validation.md](references/solution-validation.md): is this the best design? A blind opus subagent proposes 3 designs (simplest / surgical / generic) from the user-visible problem alone. Runs only after problem validation, and not when the problem is `not needed` or `overfitted`.

Output rules for both:

- Their output is intelligence for @viktomas, never an MR comment and never a finding. Write it as its own section (`## Problem validation` / `## Solution validation`) into the review file (the file printed by `task state`, if it has `mr:` frontmatter; format from `/review-to-post`) and into the brief if one exists. Otherwise report in the final message.
- The section carries across refresh and re-review runs unchanged.
- The verdict blocks nothing: existing drafts can still be posted. Flag in the final message which draft findings the verdict makes moot.
- Run standalone, end with `GATE: reply - <one-line verdict>` (both checks: `<problem verdict>; <solution verdict | skipped: reason>`); mid-review, keep the session's existing gate.

---

After the review, expect me to ask you to verify the user impact of the `blocking` and `fast-follow` findings by running the code and reproducing them — don't do that in the initial review. When I do: `review_findings` `verify` first, then reproduce the confirmed ones and record each attempt as `reproduce` evidence (`reproduced` with `steps` + `observed`, `not_reproduced`, or `infeasible`, each with `how`), until `show` `format: gate` says `ready`.
