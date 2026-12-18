# Data-structure review

Tomas cares about data structures more than about the code around them: a
right shape makes the algorithm obvious, a wrong one spreads special cases
everywhere and is expensive to change once persisted. Be thorough here.

## Scope

Every structure the diff **adds or changes**: types, structs, classes used as
records, interfaces, enums/unions, DB tables/columns/migrations, API and
GraphQL payloads, events/messages, config and settings schemas, persisted or
serialized state (files, caches, local storage).

Also run the inverse question on the diff's most complex logic (the
complexity hot spots): **could a data structure replace this algorithm?**
(a lookup map instead of a branch chain, a state enum instead of boolean
combinations, a precomputed index instead of a repeated scan, a tree instead of
parent-id juggling).

## For every field / member / column

1. **Need.** Is it read anywhere? Could it be derived from other fields at
   read time instead of stored? Is it a duplicate of data that lives elsewhere
   (and can drift)? Is it there for a requirement nobody asked for?
2. **Naming.**
   - Says what the value *is* in domain terms, not how it's computed or
     used (`expiresAt`, not `ttlCheckTime`).
   - Units and kinds in the name when the type doesn't carry them
     (`timeoutMs`, `sizeBytes`, `*Id` vs the object).
   - Booleans read as predicates (`isEnabled`, `hasAccess`); no negatives
     (`disabled`, `noCache`).
   - Consistent with the names already used for the same concept in the
     codebase and in the API/DB it maps to. One concept, one name.
3. **Shape.**
   - **Illegal states**: can the type hold a combination that makes no sense
     (`isLoading && error`, `status: 'done'` with no `result`)? Prefer a
     discriminated union / enum with per-variant data.
   - **Optionality**: optional/nullable but always set (or never set
     on some path) — make it required or split the type.
   - **Primitive obsession**: strings for IDs/enums/paths where a type or
     enum would catch misuse.
   - **Granularity**: a god-object passed everywhere when callers need two
     fields; or the opposite, parallel arrays/maps that should be one record.
   - **Collection choice**: list where lookups are by key, map where order
     matters, no uniqueness where it's required.
   - **Ownership**: which module owns and mutates it; is it mutable where it
     should be immutable?
4. **Compatibility** (persisted / serialized / public only): migration and
   backfill present, old readers and writers survive the new shape, rollback
   possible, defaults for existing rows/files.

## Output

- Brief section `## Data structures`: a table, one row per new/changed
  structure or field: `structure.field | change | need | naming | shape`,
  with ✓ or a few words per cell. Then the "could a data structure replace
  this algorithm?" answer, one line per hot spot.
- Each real problem is also a normal finding (posted like any other).
  Severity: persisted/public shape problems are usually `blocking` — a
  follow-up MR can't change a released shape; illegal states in internal
  types are `fast-follow`; naming of internal fields is `non-blocking`/`nit`.
