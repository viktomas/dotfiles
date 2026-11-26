---
date:        2026-11-26
session/ref: task investigate-review-blind-agent-pollution
symptom:     Tomas said "a follow-up gardening task"; the agent put the follow-up in the task state file and offered to create a task, and only wrote the .agents/journal entry after being told twice ("add it to the dotfiles gardening journal"). Cost 2 extra turns and a stray follow-up in the state file.
evidence:    ~/.dotfiles/AGENTS.md (loaded in the session context) says "Lessons go in .agents/journal/ (append-only)"; .agents/journal/README.md defines the format. Neither the word "gardening" nor "follow-up" maps to the journal in any skill or AGENTS.md text, so the agent did not connect them.
cause:       the routing "gardening / follow-up to check later → .agents/journal" is implicit. AGENTS.md says "lessons", not "gardening follow-ups", and the global AGENTS.md (which sessions outside ~/.dotfiles see) does not mention the journal at all. Session cwd was ~/.dotfiles, so the repo AGENTS.md was available but not matched.
fix type:    AGENTS.md
fingerprint: gardening-followup-not-routed-to-journal
count:       1
proposal:    in ~/.dotfiles/AGENTS.md (Scaffolding section) and the global ~/.pi/agent/AGENTS.md, say: "'gardening', 'gardening task' or 'follow-up to check later' about agent/skill behaviour means: write a .agents/journal/ entry (README.md has the format), not a task or state-file note." Proposed for review, not applied.
---
