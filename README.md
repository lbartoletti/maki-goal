# maki-goal plugin: `/goal`

Keep the agent working toward one objective across turns until objective
gates pass. Completion is an obligation of evidence, never of the model's
own say-so: the model cannot mark a goal complete, the gates decide.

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
| `goal_set { objective, max_continuations? }` | Start pursuing an objective in this session. |
| `goal_get {}` | Status, open/evidenceless todos, exact unmet gates. |
| `goal_update { action: pause|resume|clear|evidence, content?, occurrence?, evidence? }` | Lifecycle control + proof attachment (occurrence disambiguates identical contents). Completion is never declared by the model — the gates clear the goal on `TurnEnd`. |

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
- **Gate command fresh (optional).** `gate_command` must have run green
  **after the last edit**. Matching is segment-based and quote-aware:
  `echo "just test"`, `grep just test`, or a mention inside quotes never
  counts; env assignments and wrappers (`env`, `timeout 120`,
  `FOO=1 cmd`, `nice`) are unwrapped. A red gate run cancels the previous
  green.
- **No deferral wording.** The finishing answer is scanned for stop-words
  dressed as endings ("next step when you are ready", "non bloquant",
  "reste à vérifier", "happy to continue", … in French and English). A hit
  costs one continuation, never a pass.
- **Review (optional).** With `require_review`, a substantive review task
  must have completed after the last edit. When the host provides the
  reviewer's output text, the verdict is **read**: `Verdict: GO` /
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

## Background receipts

A backgrounded `bash`/`task` call produces a `ToolDone` receipt (with a
duration) *before* its work ran. The payload carries no backgrounded
flag, so a receipt cannot be told from a completion at that instant; the
landed result fires a second `ToolDone` that re-judges. Treat receipt
greens as provisional only.

## Tests

Decision logic (gate matching, freshness, evidence, verdict parsing,
abandon phrases, state restore) is pure Lua (`goal_core.lua`) covered by
`tests/spec.lua` via the host harness
(`cargo test -p maki-lua --test spec goal_plugin_spec`).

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
  same state.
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
