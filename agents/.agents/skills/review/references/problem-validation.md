# Problem validation — "Is this MR needed at all?"

Deep check, only when asked or via `/deep-review`. Cheap: API reads and analysis, no
subagent. Follow the deep-check output rules in the review skill's SKILL.md.

1. **Trace requirements.** From the MR description, find the linked issue(s)
   and read them fully, including discussions. Follow the chain: who reported
   the problem → who triaged it → who prioritized it. Note any requirement that
   appears only in the MR description with no issue backing.
2. **Who sanctioned the problem.** Issue author and their role; customer
   signals (ZD ticket refs, customer labels, support escalation); product
   signals (PM/Product labels, epic, milestone); or engineer-initiated.
   Classify: external customer | internal user | team-internal |
   engineer-initiated.
3. **Rank against other problems.** Recent work in
   `/Users/tomas/workspace/gl/work` (`scripts/mr-overview.sh`,
   `issues/`, `archive/`) and `glab orbit query` (e.g. how much recent activity
   the problem's issue/epic has, how many other MRs hang off it). Is this
   problem more or less important than what the team has been doing?
4. **Verdict** — needed / marginal / not needed — one paragraph of evidence,
   plus the exact question to ask the author or team when the verdict is not
   "needed".

Record the verdict and evidence under `## Problem validation`.
