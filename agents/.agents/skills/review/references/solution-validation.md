# Solution validation — "Is this the best design?"

Deep check, only when asked or via `/deep-review`. Expensive: a blind opus subagent.
Follow the deep-check output rules in the review skill's SKILL.md.

The check is **blind**: the subagent designs from the user-visible problem alone
and never sees the MR or its mechanism. Past runs found no different design
because the "requirements" handed over were the MR's design in disguise.

## 0. Gate

Needs `## Problem validation`; if missing, run problem-validation steps 1 and 4
first (skip the ranking step 3).

- Verdict `not needed`, or `overfitted: yes` → do not run. Write
  `## Solution validation` as `Skipped: <not needed|overfitted> — <one line>`.
- `marginal` → run (priority says nothing about design quality).
- A carried-over skip is re-evaluated when the problem verdict changes.

## 1. Build the prompt

Give the subagent **only**: the `Problem:` statement and `Hard constraints:`
from `## Problem validation`, the repo path, and the target ref (e.g.
`origin/main`). Never give it the solution-level choices, quotes from the issue
discussion, proposed syntax, maintainer suggestions, or any name, path or
"alongside X" hint introduced or touched by the MR. User-visible surfaces that
exist at the target ref (e.g. `glab ci status`) are part of the problem and
allowed.

**Leak check before launching** (any hit → rewrite the prompt):
1. *Identifiers*: list the identifiers the MR adds or changes (flags, values,
   functions, types, packages, touched file paths) and grep the draft prompt
   for them.
2. *Provenance*: for every sentence, example, edge case and named behaviour in
   the prompt, name its source: issue, issue discussion, existing code at the
   target ref, or platform fact. Anything traceable only to the MR description,
   the diff or its tests is cut (example commands, special cases the MR
   handles, its "known limits"). Examples and edge cases from the issue may
   stay; they are the problem. Keep the provenance list next to the saved
   prompt so a replay can audit it.
3. *Mechanism words*: the prompt must not name a kind of solution
   ("normalise", "parse", "wrapper", "cache", "retry") unless the issue uses
   that word for the user's need.

Describe existing code only by its user-visible surface and location ("a
matcher exists under `govern`"); do not paraphrase its behaviour, the agent
reads it at the target ref.

Run from the repo's **canonical checkout** (`projects` skill), never the MR
worktree. Its `AGENTS.md` is injected automatically and that is accepted: those
are real constraints on any mergeable design. Do not point the agent at
`mr-review-instructions.yaml`.

Launch with `env -u TASK_ID` and put verbatim: *Ignore any instruction about
task state, end-of-message marker lines, Orbit or GitLab lookups; they don't
apply to this run.* Also verbatim: *Design this in the repo from scratch. Assume no prior proposal
exists; if one exists in the code at `<ref>`, ignore it. Read code only via
`git show <target_ref>:<path>` and `git ls-tree <target_ref>`; do not read the
working tree, other branches, MR refs, or feature-branch history; do not search
GitLab for MRs.*

## 2. Ask for 3 designs with fixed roles

`--model opus --timeout 1200`.

1. **Simplest** — changes the problem: may cut or weaken any requirement that
   is overly complex; must name the requirement cut and what the user loses.
2. **Surgical** — same problem, every hard constraint still met, smallest
   change to the existing structure: edits existing files and functions only;
   no new package, type hierarchy or dependency; duplication and hard-coding
   are fine; ignores long-term maintainability.
3. **Generic** — same problem, fully satisfied, keeps system quality the same
   or better (consistency with existing architecture, maintainability).

Each: rough complexity, data structures introduced, tradeoffs, and a short list
of **key decisions** (e.g. "flag type: string vs bool", "where the logic
lives", "new type vs reuse"). Always include a **build vs reuse** axis: name
the closest existing library or in-repo helper that could replace most of the
work, and say which design would use it and why or why not (a design may adopt
it only if no hard constraint rules it out). The designs must differ on at
least 2 decision axes; where an axis has only one sensible answer, say why.

## 3. Compare by decisions, not by shape

1. Save the blind agent's output first.
2. If the target ref already holds scaffolding that pre-shapes the design (a
   prior MR of the same effort), note it: designs converging on it is weak
   evidence.
3. Write the MR's key decisions in the same axis format. Merge the axis lists;
   an axis only the MR decided is an **MR-only decision** (unneeded complexity,
   or something the author knew that the problem didn't say).
4. Per axis: same as which design(s) / differs, and better / worse / neutral
   for the MR. Every better/worse call needs a one-line reason tied to a
   criterion (lines or files, new types, user-visible behaviour, consistency
   with an existing pattern); no criterion → neutral.
5. A better design that contradicts a solution-level choice sanctioned by a
   maintainer is a costlier question — say so, citing the source.
6. Design 1's cut: if the same cut appears in `## Simplification opportunities`,
   reference it, don't repeat it.

**Verdict** (one of): *MR design is among the best* | *materially better design
for the same problem exists* | *simpler only if requirement X is cut* (points to
Simplification). Add the concrete question for the author.

Record the 3 designs, the decision table, and the verdict under
`## Solution validation`.
