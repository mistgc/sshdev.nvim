# Project notes

Concluded project knowledge: one note per conclusion, filed by type.

Unlike `.agents/local/` (in-flight working docs, git-ignored), this directory is
**tracked by git**. A note is written only once its work has *concluded* — a
feature implemented in the code, a defect fixed, a proposal explicitly declined
— so a note records an outcome, never an in-progress plan.

## Types and where they are filed

| Directory | `type` | Holds |
|---|---|---|
| `implemented/` | `implemented` | Features live in the code right now |
| `deprecated/` | `deprecated` | Features removed or superseded |
| `fixed/` | `fixed` | Repaired defects |
| `rejected/` | `rejected` | Proposals explicitly declined |
| `archived/` | `archived` | History snapshots — for agent recall only |

## Where notes come from

Knowledge crosses from the untracked `.agents/local/` into a note only when its
conclusion is confirmed — the **promotion gate**. The gate, the five types on
their two tracks, and which types stay in sync with the code are defined in
[`../skills/init-agent-harness/references/state-lifecycle.md`](../skills/init-agent-harness/references/state-lifecycle.md).

## Note structure

Every note carries YAML frontmatter and follows the `<date>-<topic>.md` filename
rule. The authoritative field list, filename convention, and conformance checks
live in [`../skills/init-agent-harness/references/project-notes-schema.md`](../skills/init-agent-harness/references/project-notes-schema.md).
