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
4. **Separate problem from solution.** Classify every requirement:
   - *Hard constraint*: breaking it makes the change unmergeable or breaks
     users (backward compatibility, API limits, platform, security). Each one
     cites its source: issue / issue discussion / maintainer / existing code at
     the target ref / platform fact. A requirement whose only source is the MR
     description or diff is a *solution-level choice* (source: MR author), even
     if it reads like a constraint (edge-case semantics, exit codes, scope
     limits, "known limits" lists).
   - *Solution-level choice*: anything a person chose (flag syntax, naming,
     helper, package, data shape). Record its source: issue author /
     maintainer / MR author.
   Then state the **user-visible problem** in one or two sentences with every
   mechanism noun removed. If the issue opens with a mechanism, reconstruct the
   need from its discussion, use cases and linked tickets and mark the
   statement *inferred*.
   **Overfitted test**: if what is left is empty or circular ("users need a
   `--wait` flag") and no need can be reconstructed, the problem is
   `overfitted`. The question for the author is then "what problem does this
   solve?".
5. **Verdict** — needed / marginal / not needed — one paragraph of evidence,
   plus the exact question to ask the author or team when the verdict is not
   "needed".

Record under `## Problem validation`, in this block (solution validation reads it):

```
Verdict: needed | marginal | not needed   (overfitted: yes | no)
Problem: <user-visible problem, no mechanism; "(inferred)" when reconstructed>
Hard constraints: <constraint — source>, ...   (no MR-description-only items)
Solution-level choices: <choice — source>, ...
Evidence / question for the author: ...
```
