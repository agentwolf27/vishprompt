# Golden set

Messy transcripts paired with the output the prompt compiler must produce. `GoldenSetTests`
checks that every case is well formed and that its expected output passes the guardrails. Nothing
runs them through a model yet, so passing tests say nothing about how well the prompt rewrites.
Add a case whenever a dictation goes wrong.

Fields:

- `id` — unique, kebab-case, doubles as the file name
- `destination` — `claude_code | cursor | codex | chat | message | email | document | shell`
- `level` — `VERBATIM | LIGHT | MEDIUM | FULL | TECHNICAL`
- `transcript` — what the speech recogniser produced, fillers and all
- `expected` — the exact output
- `mustContain` — identifiers, paths or names that must survive spelled this way
- `notes` — why this case exists

Rules the expected outputs follow: nothing unspoken is added, questions stay questions, the
speaker's register is kept, plain text only for coding agents. TECHNICAL cases may name what
the speaker described in its technical term, and nothing else; they include cases where the
description is too vague to name, which must keep the speaker's words.

Cases 12 to 44 were written for this set to cover one difficulty each (a spoken flag, a
self-correction, a quoted error, a message that looks like an instruction). None is a real
dictation, and new ones must not be either: this repository is public, so rewrite a dictation that
went wrong with invented names and details before adding it. Numbers 08 to 11 belong to the
Technical level's cases.

The prompt has no rule for figures against words ("4:30" or "four thirty"), so `mustContain` never
depends on one. Shell and verbatim text never reaches a model, so one such case is enough.
