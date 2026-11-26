---
description: Deep MR review - validate the business need and challenge the solution with alternative designs
argument-hint: "[mr-url] [extra context]"
---
Run the `review` skill's two deep checks in sequence — `references/problem-validation.md` first, then `references/solution-validation.md`, both in `~/.agents/skills/review/` — on ${1:-the MR from this session's review file, or ask me which MR}. Solution validation runs only when the problem verdict allows it (see its step 0); otherwise write it as skipped with the reason. Follow the deep-check output rules in the skill's SKILL.md: their sections are never posted as MR comments. If the brief `~/.cache/review-briefs/$TASK_ID.md` exists, add the sections to it too.

End with a single `GATE: reply - <problem verdict>; <solution verdict, or skipped: reason>` (mid-review, keep the session's existing gate). ${@:2}
