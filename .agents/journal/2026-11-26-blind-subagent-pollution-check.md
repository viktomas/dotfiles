---
date:        2026-11-26
session/ref: task investigate-review-blind-agent-pollution; commits pending (review skill rework, uncommitted in dotfiles)
symptom:     the review skill's solution validation (blind opus subagent) rarely proposed a different design. Cause found: the prompt's requirements/constraints were the MR's design in disguise. Skill reworked (problem/solution split, sourced hard constraints, 3 roles, leak check). Still unknown: whether the blind subagents are still polluted by the original solution after the rework.
evidence:    past blind sessions ~/.pi/agent/subagent-sessions/*blind*; replays /tmp/bl/out{4471,4550,4526}.txt. Known residual exposure: blind agents load the global AGENTS.md (orbit instruction, which reads MRs) and all shared skills incl. orbit, gitlab-*, review (subagent.sh passes --skill ~/.agents/skills, no -nc).
cause:       suspected: Orbit/glab access and the review skill itself let a blind agent see the MR or learn it is being tested; only a verbatim "ignore" line mitigates it.
fix type:    mechanism
fingerprint: blind-subagent-still-polluted
count:       1
follow-up:   gardening check: over the next real /deep-review runs, grep the blind sessions (subagent-sessions/*nv-*, *blind*) for glab/orbit/MR-ref access and MR-specific terms in the designs. If polluted, launch blind runs with a bogus token (`GITLAB_TOKEN=rubbish subagent.sh ...`) and consider a --no-skills/allowlist flag in subagent.sh.
---
