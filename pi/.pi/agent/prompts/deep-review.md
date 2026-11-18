---
description: Deep MR review - validate the business need and challenge the solution with alternative designs
argument-hint: "[mr-url] [extra context]"
---
Run the `review` skill's two deep checks — `references/problem-validation.md` and `references/solution-validation.md` in `~/.agents/skills/review/` — on ${1:-the MR from this session's review file, or ask me which MR}. Follow the deep-check output rules in the skill's SKILL.md: their sections are never posted as MR comments. If the brief `~/.cache/review-briefs/$TASK_ID.md` exists, add the sections to it too.

End with a single `GATE: reply - <problem verdict>; <solution verdict>` (mid-review, keep the session's existing gate). ${@:2}
