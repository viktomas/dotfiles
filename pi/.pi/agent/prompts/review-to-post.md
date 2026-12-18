---
description: Review an MR end to end and stop with draft comments ready to post (initial review, re-review, or refresh after new commits)
argument-hint: "<mr-url> [todo:<id>] [extra context]"
---
Review the MR $1 and take it all the way to draft comments that are ready for me to post. ${@:2}

Run every step yourself without asking me. Stop early only for:
- a judgement call you can't settle from the code, the issue or the discussion → `GATE: decide`
- tooling (checkout, `note`, `glab`) failing twice → `FAILED`

**Never publish** unless I explicitly say so (see "When I come back").

## The review file

The unsubmitted review lives in the file printed by `task state`. It is the **source of truth**; the GitLab drafts are a copy of it.

```markdown
---
mr: <mr url>
todo: <todo id, or empty>
reviewed_sha: <full sha the drafts are anchored to>
trust: <AUTHOR_TRUST `trust:` line, e.g. "project maintainer" — carried into the next review>
---
# Review: <MR title>

## Summary
For me and the next agent, never posted. What the MR does, what you checked, the verdict,
and findings you dropped and why (e.g. "the verifier refuted X: Y already handles it").

## [Blocking | Blocking (fast follow-up possible) | Non-blocking | Nit] <one-line finding>
location: `<path>:<line>` | general  ← a new diff or MR-level comment, or
reply: <discussion id>               ← a reply on one of my existing threads
draft: <draft note id>               ← filled in by step 6
impact: user-facing | maintenance

<the comment body, exactly as drafted, starting with :robot: AI-generated; for a reproduced
finding it ends with the <details> reproduction section>

**Verified:** what you ran, how long it took, any setup or temporary code changes. Enough
for a later run to repeat it quickly, or skip it if the code didn't change.

## Notes for the next review
Optional. Things that aren't MR comments: follow-ups, out-of-scope simplifications, issues
to open, what to check when the author responds. Each note says what to check and what to
do for each outcome.
```

## The brief

The review file is terse and machine-shaped; the **brief** is what I read to understand the MR. It's the `review` skill's Output section (verdict, why and how, 5 key snippets, complexity hot spots, simplification opportunities, data structures, findings) written to `~/.cache/review-briefs/$TASK_ID.md` (create the directory; spell the path out in every command, shell variables don't survive between calls). Never posted.

- **Initial and re-review**: write it whole.
- **Refresh**: re-run complexity validation on the whole MR (it's cheap); update the other sections where touched or new code changed them.
- **Rebase only and Done**: keep it as is, but if it's missing, write it for the whole MR before step 7.

The `Simplify:` line also goes into the review file's `## Summary` (step 5), so runs that don't re-review can repeat it.

A **notes-only file** is the same file with only the frontmatter (kept, so a later re-review has its `reviewed_sha` anchor and recorded `trust:`), the `# Notes: <MR title>` heading and the `## Notes for the next review` section: no Summary, no findings.

## Steps

### 0. Worktree at MR head

Run the review skill's context script from the worktree: `~/.agents/skills/review/scripts/get-mr-context.sh --mr <IID> --no-diff` (metadata, trust and instructions; no diff). Compare `git rev-parse HEAD` with the `sha` in its `MR_METADATA`. If they differ and `git pull --ff-only` doesn't fix it, stop with `FAILED: worktree not at MR head`.

### 1. Reconcile the file with the drafts

Skip if the review file has no findings. Otherwise run `note draft list --json` and, for each finding in the file:
- **its `draft:` id is in the list** and the draft body differs from the file → I edited it. Copy my text into the file; it wins from now on.
- **its `draft:` id is not in the list** → I published or deleted it. Remove the finding from the file (published findings live in GitLab threads from now on).

Files written before the `draft:` line existed: match drafts by location or reply target instead.
Drafts that don't start with `:robot: AI-generated` are mine: never edit or delete them.

### 2. Pick the mode

| After step 1, the file… | Mode |
|---|---|
| has findings, `reviewed_sha` = HEAD | **Done.** Run step 6 to confirm drafts match, step 7, then the final message |
| has findings, `reviewed_sha` ≠ HEAD | **Refresh**: the author pushed after the drafts were written |
| has no findings (missing, notes-only, or emptied by step 1), and I (@viktomas) have threads on the MR | **Re-review** |
| has no findings, and I have no threads | **Initial** |

If step 1 emptied the file, rewrite it as notes-only first (keep the frontmatter and the Notes section, drop the rest).

### 3. Context

Use the `review` skill for gathering context and for the criteria. **Initial and re-review:** re-run the context script without `--no-diff` for the whole-MR diff (the step 0 run gave you the other sections). **Refresh and Done:** the step 0 `--no-diff` run is your metadata — unless the brief is missing, in which case re-run without `--no-diff` (writing it needs the whole-MR diff). If the script's DIFFS gate ever asks local-vs-remote (e.g. a fork MR), don't ask me: re-run with `--diff-source remote`. Read every discussion (`glab mr note list`) and trace the requirements to the linked issue(s).

- **Re-review:** read the notes-only file first, if any. Look at the diff since my last review. For each of my threads decide: addressed, partly addressed, or ignored. Don't re-raise points I already made; draft follow-ups as `reply:` findings. For each note: drop it if resolved, turn it into a finding if the MR should act on it now, otherwise keep it and mention it in the final message.
- **Refresh:** if `git merge-base --is-ancestor <reviewed_sha> HEAD`, work from `git diff <reviewed_sha>..HEAD`, then apply the untouched/touched/new bullets below. Otherwise the branch was rebased: `git fetch origin <target_branch>` (target from `MR_METADATA`), make sure `<reviewed_sha>` exists (`git cat-file -e <reviewed_sha>^{commit}` || `git fetch origin <reviewed_sha>`), and run `git range-diff origin/<target_branch> <reviewed_sha> HEAD`.
  - Every pair is `=`, with no `!`, `<` or `>`: **rebase only**. Keep every finding without re-verifying. Fix each `location:` line against HEAD if the code moved. Skip step 4 and go straight to steps 5–7 (keep the brief as is), which re-anchor the drafts on HEAD. Say "rebase only, drafts re-anchored" in the final message.
  - Otherwise treat the commits range-diff marks `!` or `>` as the touched/new code. Don't use `git diff <reviewed_sha>..HEAD`, because after a rebase it also contains upstream changes.
  - finding whose code wasn't touched → keep as is, don't re-verify.
  - finding whose code was touched → repeat its **Verified** reproduction. If fixed, remove it and say so in the final message.
  - new code no finding covers → review just that.

### 4. Review and verify

Initial and re-review: the whole MR. Refresh: only touched or new code.

1. Review following the `review` skill, including its complexity validation (always) and data-structure review (when triggered). Record every finding with `review_findings` `add` (the skill's Findings store), each with a severity (the skill's Severity section). Refresh: findings carried over from the file stay in the file; only new ones go through the store.
2. Run `review_findings` `verify` with `repo` = the worktree, `base` = the MR's diff base (`base_sha` from `MR_METADATA`; refresh: `reviewed_sha`), `head` = HEAD, `trust` = the `AUTHOR_TRUST` line. It tests each proposed `blocking` / `fast-follow` finding in a blind subagent and records the verdict; refuted ones drop out (override with `update` `verify confirmed` if the verifier's evidence is wrong). Apply severity suggestions you agree with. Resolve `uncertain`/`error` verdicts yourself with `update` (`evidence.kind: verify`). Separately, use the `subagent` skill to spawn one reviewer that doesn't see your reasoning and looks only for simplifications and data-structure problems you missed; add the ones you agree with (code-level ones become findings; requirement cuts go to the brief's Simplification opportunities, per complexity validation).
3. Reproduce every confirmed `blocking` / `fast-follow` finding where it's feasible locally: tests, a small script, or `tui-testing`. This overrides the review skill's "don't reproduce in the initial review". Don't start GDK; if only GDK would confirm it, say so in the comment and record `infeasible`. Record every attempt with `update` `evidence: {kind: reproduce, result: reproduced | not_reproduced | infeasible, how}`: `how` is one line (command, duration, setup). `reproduced` also needs `steps` (markdown the author can rerun: commands, the test or script, temporary code changes) and `observed` (the output excerpt showing the defect); the store renders both into the comment's `<details>` section. `not_reproduced` doesn't drop the finding: decide whether the repro or the finding was wrong, then `update` with `verify refuted` (drop) or a `note` (keep, and why).
4. **Leave the worktree clean.** Revert tracked-file changes you made (`git checkout -- <files>`), delete stray untracked files, describe them in **Verified** instead. `git status --porcelain` must be empty, or the next scheduled update of this worktree fails.

### 5. Write the review file

`review_findings` `show` `format: gate` must say `ready` before you write; otherwise finish step 4 for the listed findings. `show` `format: review-file` renders the finding sections (with `**Verified:**` from the evidence) and the `dropped` lines for the Summary; refresh: pass `ids` to render only the new findings.

Write the whole file: frontmatter (`todo` from the arguments, else keep the existing value; `reviewed_sha` = HEAD; `trust` from `AUTHOR_TRUST`, keeping the existing value if it says `unknown`, else writing `trust: unknown` if neither gives a value), Summary (including the `Simplify:` line), one section per finding (comment guidelines from the `review` skill), and the Notes section carried over and extended (e.g. out-of-scope simplifications). Carry over any `## Problem validation` / `## Solution validation` sections (`/deep-review` output) unchanged — they are never posted.

Then write the brief (see "The brief"), copying those deep-check sections into it too.

Never write a review summary for GitLab: I write the posted summary myself.

### 6. Sync the drafts to the file

1. `note draft list --json`.
2. Delete (`note draft delete <id>`) every AI draft that is anchored to an older commit or whose finding is no longer in the file.
3. Create a draft, anchored to HEAD, for every finding that has none: `note draft create --json` (`--reply <discussion>` for `reply:` findings, no `--file` for `general`); see the `gitlab-mr-comments` skill, references/DRAFTS.md. Write each returned id into the finding's `draft:` line.

Result: exactly one draft per finding, all on HEAD, and every `draft:` id in the file exists.

### 7. Open the brief in a tab

With `T=~/.agents/skills/task-tabs/scripts/tabs.sh`: run `$T ls "$TASK_ID"`, close every tab whose name is `.brief` or `.brief (<cmd>)` (`$T close "$TASK_ID" <tab-id>`; never the tab holding your own pane, `terminal_$ZELLIJ_PANE_ID`), then open it without stealing focus: `task run "$TASK_ID" -n .brief -- nvim -R -n ~/.cache/review-briefs/$TASK_ID.md`. The leading dot keeps fish from renaming the tab after nvim exits. If that fails, don't retry; give the brief's path in the final message instead.

## Final message

- One line on what the MR does, then "Brief: `.brief` tab" (or its path).
- The `verdict:` line from `show` `format: gate` (suggest approving / needs changes — what blocks depends on trust).
- One line per finding: severity, location, the finding in one sentence, and reproduced / re-verified / carried over.
- Mandatory: `Simplify: cut|alter <requirement> → <what disappears, ~lines>` or `Simplify: none found` (from complexity validation).
- What you dropped or found fixed, what you couldn't verify, and notes I should act on (e.g. "open an issue for X").
- After an **initial** review only: if the MR is large (≳500 changed lines), adds a new subsystem or abstraction, or its requirements can't be traced to an issue, add one line: "Consider `/deep-review` (problem + solution validation) in this session." Nothing more — it's my call.
- The very last line is exactly one of:
  - `GATE: post - <n> draft comments on <short MR title>`
  - `GATE: post - no findings, ready to approve`
  - when the verdict is "suggest approving" but there are drafts: `GATE: post - <n> draft comments on <short MR title>, suggest approving`
  - `GATE: decide - <the question, one line>`
  - `FAILED: <what broke>`

## When I come back

**"publish" / "post":**
1. `git fetch` and compare with the MR head. If it moved past `reviewed_sha`, run the steps again (it will be a refresh) and show me what changed before publishing.
2. `note draft publish --all`, then check that `note draft list --json` is empty. Stop if it isn't.
3. If the file's `todo` is set, mark that TODO done: `glab api -X POST todos/<todo>/mark_as_done`. If it's empty, skip this step: publishing already changes my GitLab review state, and that state is what the autopilot reads.
4. Close the `.brief` tab (as in step 7) and `rm ~/.cache/review-briefs/$TASK_ID.md`. If the file has notes, rewrite it as notes-only — keep the frontmatter (`reviewed_sha` and `trust` are what the next re-review anchors on) but empty `todo:`, which step 3 just marked done; otherwise `rm "$(task state)"`.
5. End with `DONE: published <n> comments`.
