# Complexity validation — "What could we cut?"

Runs on **every** review. Cheap: you read the diff and the requirements, no
subagent. The question: is there a requirement that, if dropped or altered,
makes the MR significantly simpler? Example: "login must support password and
OpenID" — dropping password removes the credential store, hashing, reset flow
and half the tests.

1. **List the requirements** the MR satisfies — from the linked issue(s), the
   MR description, and what the diff actually does. Mark each as
   *issue-backed* (cite the issue) or *MR-only* (nobody asked for it).
2. **Map each requirement to its cost in the diff**: the files, functions,
   branches, states, config/flags, data-structure fields and tests that exist
   only because of it. Estimate the lines it accounts for.
3. **Look for alterations too**, not only cuts: a weaker guarantee (eventual
   instead of strict), a narrower scope (one provider, one platform), a
   default instead of a setting, sync instead of async.
4. **Keep only significant ones**: a cut or alteration that removes at least
   ~25% of the change, a whole subsystem/abstraction, or a class of states.
   Trimming a helper isn't a finding here.
5. For each, state: what to cut/alter → what disappears (files, ~lines,
   states) → what the user loses → who asked for it (issue/comment, or
   nobody) → the question to ask the author.

## Output

- Brief section `## Simplification opportunities`, always present. One entry per
  opportunity in the format of step 5, or exactly `None found — every
  requirement is issue-backed and each accounts for a proportionate part of
  the change.` (adjust the reason to what you actually found).
- The final message carries one mandatory line:
  `Simplify: cut|alter <requirement> → <what disappears, ~lines>` (the top
  opportunity) or `Simplify: none found`.
- Not posted as an MR comment by default. If an opportunity cuts an
  **MR-only** requirement (nobody asked for it), it may also become a normal
  `non-blocking` finding asking whether it's needed.
