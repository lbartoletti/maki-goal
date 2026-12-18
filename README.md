# maki-goal plugin: `/goal`

Keep the agent working toward one objective across turns until objective
gates pass. Completion is an obligation of evidence, never of the model's
own say-so: the model cannot mark a goal complete, and it cannot drop the
goal either — there is no agent-side clear. Clearing is a user action
(`/goal clear`); the gates clear an achieved goal on `TurnEnd`.

A goal with **no proof of work configured** (no `gate_command`, no
`require_review`) does not pass on an empty todo list: at least one
completed todo must carry attached proof. Without a gate, "nothing is
open" is not evidence.

## How it works

The loop rides `TurnEnd`, not `agent.stop` (continuations there are capped
at three in a row — far too few for long work). When a turn finishes:

1. Evaluate the gates (below).
2. If any gate is unmet and continuations remain, wake the session with a
   continuation message listing the unmet conditions.
3. If the budget is exhausted, stop and report the unmet gates.
4. If every gate passes, clear the goal and report achievement.

State is persisted per session (`goal.json`, atomic writes) and survives
a maki restart; a restored goal always comes back **paused** and never
auto-continues until `/goal resume`.

## Command

```text
/goal <objective>   start pursuing an objective
/goal status        show objective, status, continuations, open todos
/goal pause         pause (the running turn finishes first)
/goal resume        resume a paused/restored goal
/goal clear         drop the goal and its persisted state
```

`/goal` is a TUI slash command. For headless/automation runs the same
state machine is exposed as agent tools (slash commands are not
dispatched there):

| Tool | Meaning |
|---|---|
| `goal_set { objective, max_continuations? }` | Start pursuing an objective in this session. A second call with the same objective re-arms the goal (budget tops up, todos and proofs kept); a different objective is refused until the user clears. `max_continuations` must be a positive integer, otherwise the option default applies. |
| `goal_get {}` | Status, open/evidenceless todos, exact unmet gates. |
| `goal_update { action: pause|resume|evidence, content?, occurrence?, evidence? }` | Lifecycle control + proof attachment (occurrence disambiguates identical contents). Completion is never declared by the model — the gates clear the goal on `TurnEnd`. There is no agent-side `clear`: dropping a goal is the user's `/goal clear`. Proof only attaches to a completed todo. |

## Gates (all must pass)

- **Todos closed.** No `pending`/`in_progress` items.
- **Evidence (optional).** With `require_evidence`, every *completed*
  todo must carry proof in the plugin's own state: attach it with
  `goal_update {action="evidence", content=<exact todo content>,
  evidence=<proof>, occurrence=N}` when you close the item. Proof is
  keyed by a stable internal todo id in `goal.json` — never in the todo
  text (the core `todo_write` schema has no evidence field on installed
  binaries). Renaming a todo keeps its proof (identity follows position/
  priority/status); two items sharing one content are told apart with
  `occurrence` (1-based among same-content items, default 1). A direct
  `evidence` field still counts when a build exposes it. Adopted from
  `g4bwy/maki-goal` task contracts.
- **Proof of work (when no gate is configured).** With no `gate_command`
  and no `require_review`, the goal needs at least one completed todo
  carrying attached proof. An empty todo list, or completed todos
  without proof, blocks as `no_evidence_of_work`.
- **Gate command fresh (optional).** `gate_command` must have run green
  **after the last edit**. Matching is segment-based and quote-aware:
  `echo "just test"`, `grep just test`, or a mention inside quotes never
  counts; env assignments and wrappers (`env`, `timeout 120`,
  `timeout -s KILL 5 cmd`, `FOO=1 cmd`, `nice`, `time`, `(cmd)`,
  `sh -c 'cmd'`) are unwrapped. A run whose exit status is masked by what
  follows (`just test || true`, `just test | tee …`, `just test; exit 0`)
  does not count, and neither does an introspection listing
  (`just test --list`). A red gate run cancels the previous green.
  A bash command that writes files (`sed -i`, `cat >`, …) and a
  non-review `task` completion also count as edits for freshness, so a
  green gate before them goes stale. Changing `gate_command` mid-goal
  resets its freshness clocks.
- **No deferral wording.** The finishing answer is scanned for stop-words
  dressed as endings ("next step when you are ready", "non bloquant",
  "reste à vérifier", "happy to continue", … in French and English). A hit
  costs one continuation, never a pass.
- **Review (optional).** With `require_review`, a substantive review task
  must have completed after the last edit. "Substantive" is word-bounded:
  the prompt must demand a review/verdict (a bare substring `go` inside
  "good" or "algorithm" does not count) plus a severity class or evidence
  requirement. When the host provides the reviewer's output text, the
  verdict is **read line by line, last mention wins**: `Verdict: GO` /
  `<approved/>` confirms, `Verdict: NO-GO` / `<disapproved/>` rejects,
  and output without a readable verdict blocks as `review_unverifiable`
  (the continuation asks for a readable verdict). Without output text,
  the fallback is prompt-demand + clean completion (see limits).

## Options (`plugins.goal` in `maki.setup`, all editable)

| Option | Default | Meaning |
|---|---|---|
| `max_continuations` | 10 | Automatic continuations before stopping with a report. |
| `gate_command` | *(unset)* | Command that proves the work, e.g. `just test`. Empty disables the gate. |
| `require_review` | false | Require a substantive GO/NO-GO review after the last edit. |
| `require_evidence` | false | Require `evidence` on every completed todo. |
| `max_stalled_continuations` | 2 | Stop as blocked after this many continuations in a row that left the same unmet gates and changed nothing they read (no edit, todo status, proof, green gate run or review). A turn that only reads files does not count as progress. `0` disables; `/goal resume` restarts the count. |

## Background receipts

A backgrounded `bash`/`task` call produces a `ToolDone` receipt (with a
duration) *before* its work ran. The payload carries no backgrounded
flag, so a receipt cannot be told from a completion at that instant; the
landed result fires a second `ToolDone` that re-judges. Treat receipt
greens as provisional only.

## Tests

Decision logic (gate matching, freshness, evidence, verdict parsing,
abandon phrases, state restore) is pure Lua (`lua/goal_core.lua`) covered
by `tests/spec.lua`, which runs under plain Lua from the repository root:

```sh
lua tests/spec.lua        # core: gate matching, freshness, evidence, verdicts
lua tests/plugin_spec.lua # plugin wiring against tests/maki/stub.lua (host stub)
```

`just test` runs the same two commands. The host harness
(`maki-lua/tests/spec.rs`) registers only in-tree plugins, so there is no
`goal_plugin_spec` there; the plain-Lua stub is what covers
`plugin/goal.lua`.

## Known limits

- **`require_evidence` needs the model to attach proof via `goal_update`.**
  Proof lives only in plugin state (`evidence_by_id` in `goal.json`):
  renames carry their proof over through identity matching, identical
  contents are disambiguated with `occurrence`, and only a removed todo
  orphans its proof (`goal_get` lists orphans). Proof is consumed when
  the goal is achieved: on success the plugin erases its state file (by
  design — an achieved goal leaves no residue). The plugin default
  stays `false`; enable it only once your workflow attaches proof at
  close time.
- **No slash entry point in headless.** Use the `goal_set`/`goal_get`/
  `goal_update` tools there; `/goal` remains the TUI surface over the
  same state. There is no agent-side clear in either surface.
- **Blocked goals persist.** When the budget is exhausted the goal stays
  on disk as `blocked` (with a transcript-visible report) instead of
  vanishing behind a flash; `/goal resume` or a same-objective
  `goal_set` picks it up again.
- **The objective text is never judged.** The gates read todos, proof,
  the gate command and the review, not the words of the objective: a
  criterion that only the objective states is checked by nobody. Write
  each criterion as a todo whose proof is the command output, or set
  `gate_command`.
- **Review verdict needs host output.** `ToolDone` payloads do not
  reliably carry reviewer output text across host versions; when absent,
  the prompt-demand fallback applies and a NO-GO could pass.
- **Recorded core races**: asynchronous `TurnEnd`
  dispatch vs the ACP pump, masked exit codes (`cmd || true`,
  `cmd | tee`), and continuations waiting for the next client prompt when
  background mode is off. These need core changes (payload fields,
  synchronous dispatch), not plugin changes.
- **One goal per session.** Multi-goal pools (as in `g4bwy/maki-goal`)
  are not supported.
