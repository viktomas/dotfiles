# Solution validation — "Is this the best design?"

Deep check, only when asked or via `/deep-review`. Expensive: a blind opus subagent.
Follow the deep-check output rules in the review skill's SKILL.md.

This check is **blind**: the subagent designs from the requirements alone and
never sees the MR. Cutting requirements is complexity-validation's job (it reads
the diff), not this one's.

1. **Extract requirements** from the linked issue(s) and the MR description —
   requirements and constraints only (platform, integrations, performance),
   never from the diff.
2. **Blind subagent** (subagent skill): `--model opus --timeout 900`.
   - It must not learn the MR exists. Give it: the problem statement, the
     requirement list, constraints, the repo path, and the **target branch
     ref** (e.g. `origin/main`).
   - Run it from the repo's **canonical checkout** (see the `projects` skill
     for local roots), never from the MR worktree — the worktree contains the
     solution.
   - Put these blindness rules in the prompt verbatim: *read code only via
     `git show <target_ref>:<path>` and `git ls-tree <target_ref>`; do not read
     the working tree, other branches, MR refs, or feature-branch history; do
     not search GitLab for MRs.*
   - Ask for exactly **3 solutions** that meet all the requirements, each with a
     rough complexity estimate, the data structures it would introduce, and
     tradeoffs.
3. **Compare** each of the 3 with the MR's actual design: matches / MR beats
   it / it beats the MR. Verdict: MR design is among the best | a materially better
   design exists — plus the concrete question for the author.

Record the 3 solutions, the comparison, and the verdict under
`## Solution validation`.
