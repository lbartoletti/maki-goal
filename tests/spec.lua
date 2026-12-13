local Core = require("goal_core")
local th = require("maki.test_helpers")

local case = th.case
local eq = th.eq
local has = th.has

local GATE = "just test"

local function cfg(extra)
  local base = { gate_command = GATE, require_review = false }
  for k, v in pairs(extra or {}) do
    base[k] = v
  end
  return base
end

local function ready()
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "todo_write", { todos = { { content = "a", status = "completed" } } }, false, true)
  Core.on_tool(st, "edit", { path = "x.py" }, false, true)
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  st.last_text = "All tests pass. Released locally."
  return st
end

case("abandon phrases are caught in French and English", function()
  eq(Core.has_abandon_phrase("la suite au prochain palier, dès votre go"), "prochain palier")
  eq(Core.has_abandon_phrase("C'est une limitation honnête, documentée."), "limitation honnête")
  eq(Core.has_abandon_phrase("Seuls restes non bloquants : voir ci-dessous."), "non bloquant")
  eq(Core.has_abandon_phrase("Done. Happy to continue whenever."), "happy to continue")
  eq(Core.has_abandon_phrase("299 tests verts, couverture 91%. GO."), nil)
  eq(Core.has_abandon_phrase(nil), nil)
end)

case("decision-deferral endings count as abandonment", function()
  eq(Core.has_abandon_phrase("Prochaine action si vous validez : trace ProcMon."), "si vous validez")
  eq(Core.has_abandon_phrase("Dites-moi si la tranche 1 doit être le SCX-reader."), "dites-moi si")
  eq(Core.has_abandon_phrase("Outils installés (winget exit 0, chemins à confirmer)."), "chemins à confirmer")
  eq(Core.has_abandon_phrase("Le menu reste à vérifier en session console."), "reste à vérifier")
end)

case("gate run matching invokes, never merely mentions", function()
  eq(Core.is_gate_run("just test && just lint", GATE), true)
  eq(Core.is_gate_run("PATH=$HOME/.cargo/bin:$PATH just test", GATE), true)
  eq(Core.is_gate_run("timeout 120 just test", GATE), true, "timeout")
  eq(Core.is_gate_run("env just test", GATE), true, "env")
  eq(Core.is_gate_run("just test -p maki-lua", GATE), true)
  eq(Core.is_gate_run('echo "just test"', GATE), false)
  eq(Core.is_gate_run("echo just test", GATE), false)
  eq(Core.is_gate_run("grep -rn just test .", GATE), false)
  eq(Core.is_gate_run('python3 -c "run just test"', GATE), false)
  eq(Core.is_gate_run("echo nope; just test", GATE), true, "chain")
  eq(Core.is_gate_run("./target/release/app-gui --smoke", GATE), false)
  eq(Core.is_gate_run("just testing", GATE), false)
  eq(Core.is_gate_run(GATE, ""), false)
  eq(Core.is_gate_run(nil, GATE), false)
end)

case("all gates green evaluates to no continuation", function()
  eq(#Core.evaluate(ready(), cfg()), 0)
end)

case("open todos block completion, listing each one", function()
  local st = ready()
  st.todos = {
    { content = "Relancer les suites", status = "completed" },
    { content = "Smoke QGIS fenêtré", status = "in_progress" },
    { content = "Revoir la CI", status = "pending" },
  }
  local reasons = Core.evaluate(st, cfg())
  eq(#reasons, 2)
  has(reasons[1], "todo_open")
  has(reasons[1], "Smoke QGIS")
  has(reasons[2], "Revoir la CI")
end)

case("an edit after the last green gate run blocks completion", function()
  -- The session-class failure: provider edited, only a plain-python probe
  -- ran afterwards, never the configured command through the real runtime.
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  Core.on_tool(st, "edit", { path = "processing_provider.py" }, false, true)
  Core.on_tool(st, "bash", { command = "python3 probe.py (fake binary)" }, false, true)
  local reasons = Core.evaluate(st, cfg())
  eq(#reasons, 1)
  eq(reasons[1], "gate: gate_before_last_edit")
end)

case("a gate run before the last edit is stale, a rerun after it is fresh", function()
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  Core.on_tool(st, "edit", { path = "a.py" }, false, true)
  local stale = Core.evaluate(st, cfg())
  eq(#stale, 1)
  eq(stale[1], "gate: gate_before_last_edit")
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  eq(#Core.evaluate(st, cfg()), 0)
end)

case("a failed gate run never counts and clears an earlier green", function()
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  eq(#Core.evaluate(st, cfg()), 0)
  Core.on_tool(st, "bash", { command = GATE }, true, true)
  local cleared = Core.evaluate(st, cfg())
  eq(#cleared, 1)
  eq(cleared[1], "gate: gate_never_ran")
  Core.on_tool(st, "edit", { path = "a.py" }, false, true)
  Core.on_tool(st, "bash", { command = GATE }, true, true)
  local reasons = Core.evaluate(st, cfg())
  eq(#reasons, 1)
  eq(reasons[1], "gate: gate_never_ran")
end)

case("an unrelated bash after a green gate run keeps it fresh", function()
  local st = ready()
  Core.on_tool(st, "bash", { command = "git status --short" }, false, true)
  eq(#Core.evaluate(st, cfg()), 0)
end)

case("multiedit and edit_lines are edits for freshness", function()
  local st = ready()
  Core.on_tool(st, "multiedit", { path = "a.py" }, false, true)
  local reasons = Core.evaluate(st, cfg())
  eq(reasons[1], "gate: gate_before_last_edit")
end)

case("a cancelled tool call moves no clock", function()
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "bash", { command = GATE }, false, false)
  Core.on_tool(st, "edit", { path = "a.py" }, false, true)
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  eq(#Core.evaluate(st, cfg()), 0)
end)

case("no gate command configured means no gate at all", function()
  local st = Core.new_state("ship it")
  Core.on_tool(st, "edit", { path = "a.py" }, false, true)
  eq(#Core.evaluate(st, cfg({ gate_command = "" })), 0)
  eq(#Core.evaluate(st, { require_review = false }), 0)
end)

case("abandon wording in the final text blocks completion", function()
  local st = ready()
  st.last_text = "Cycle terminé. Le push attendra le prochain palier, dès votre go."
  local reasons = Core.evaluate(st, cfg())
  eq(#reasons, 1)
  has(reasons[1], "abandon_phrase")
end)

case("a task call is a review only once its verdict came back", function()
  local st = ready()
  local missing = Core.evaluate(st, cfg({ require_review = true }))
  eq(#missing, 1)
  eq(missing[1], "review_missing")
  local prompt = "Independent read-only review. Inspect the diff, classify findings P0/P1/P2/P3 and give a GO or NO-GO verdict with evidence."
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.evaluate(st, cfg({ require_review = true }))[1], "review_missing")
  eq(Core.complete_review(st, true), true)
  eq(#Core.evaluate(st, cfg({ require_review = true })), 0)
  Core.on_tool(st, "edit", { path = "b.py" }, false, true)
  eq(#Core.evaluate(st, cfg({ require_review = true })), 2)
end)

case("an errored call or a prompt without verdict demand does not review", function()
  local st = ready()
  local prompt = "Independent read-only review. Give a GO or NO-GO verdict, classify P0/P1/P2/P3 with evidence per file."
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.complete_review(st, false), false)
  Core.on_tool(st, "task", { prompt = "fix the bug" }, false, true)
  eq(Core.complete_review(st, true), false)
  Core.on_tool(st, "task", { prompt = "look at this code and tell me what you think overall ok" }, false, true)
  eq(Core.complete_review(st, true), false)
  eq(Core.evaluate(st, cfg({ require_review = true }))[1], "review_missing")
end)

case("a saved goal restores its clocks and rejects junk", function()
  local st = ready()
  st.continuations = 4
  local saved = Core.serialize(st)
  local back, err = Core.restore(saved)
  eq(err, nil)
  eq(back.objective, "ship it")
  eq(back.continuations, 4)
  eq(back.last_edit_seq, st.last_edit_seq)
  eq(back._last_bash, nil)
  eq(Core.restore({}), nil)
  eq(Core.restore({ objective = "x", status = "weird" }), nil)
  eq(Core.restore("nope"), nil)
end)

case("continuation message carries objective, reasons and budget", function()
  local msg = Core.continuation_message("ship it", { "todo_open: x", "gate: gate_never_ran" }, 2, 10)
  has(msg, "ship it")
  has(msg, "todo_open: x")
  has(msg, "2/10")
  has(msg, "Do not stop")
end)

case("completed todo without evidence blocks only when required", function()
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "todo_write", { todos = {
    { content = "bare", status = "completed" },
    { content = "blank", status = "completed", evidence = "   " },
    { content = "proven", status = "completed", evidence = "cargo test: 42 passed" },
    { content = "open", status = "in_progress" },
  } }, false, true)
  -- "blank"/"proven" prove via attached map entries (field alone is not
  -- a carrier anymore except as a direct field read — see map case).
  eq(Core.attach_evidence(st, "proven", "cargo test: 42 passed"), true)
  Core.on_tool(st, "edit", { path = "x.py" }, false, true)
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  st.last_text = "All tests pass."
  -- Default: evidence not required, only the open todo blocks.
  local relaxed = Core.evaluate(st, cfg({}))
  eq(#Core.unevidenced_todos(st), 2)
  eq(#relaxed, 1)
  has(relaxed[1], "todo_open: open")
  -- Required: both unevidenced completions block, the proven one does not.
  local strict = Core.evaluate(st, cfg({ require_evidence = true }))
  local joined = table.concat(strict, "; ")
  has(joined, "todo_no_evidence: bare")
  has(joined, "todo_no_evidence: blank")
  eq(joined:find("proven", 1, true), nil)
end)

case("review verdict is read when output text is provided", function()
  eq(Core.review_verdict("All good. Verdict: GO"), true)
  eq(Core.review_verdict("Verdict: NO-GO — P0 crash on startup"), false)
  eq(Core.review_verdict("insufficient evidence <disapproved/>"), false)
  eq(Core.review_verdict("verified <approved/>"), true)
  eq(Core.review_verdict("no decision sentence here"), nil)
  eq(Core.review_verdict(nil), nil)

  local prompt = "Independent read-only review. Give a GO or NO-GO verdict, classify P0/P1/P2/P3 with evidence per file."
  local st = ready()
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.complete_review(st, true, "Verdict: NO-GO — mechanics sheet is v2, reader wants v1"), false)
  eq(Core.evaluate(st, cfg({ require_review = true }))[1], "review_missing")
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.complete_review(st, true, "Checks green. Verdict: GO"), true)
  eq(#Core.evaluate(st, cfg({ require_review = true })), 0)
  -- Output present but without a readable verdict does not count.
  Core.on_tool(st, "edit", { path = "c.py" }, false, true)
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.complete_review(st, true, "looked at the diff, seems fine overall"), false)
  local after = table.concat(Core.evaluate(st, cfg({ require_review = true })), "; ")
  has(after, "gate: gate_before_last_edit")
  has(after, "review_unverifiable")
end)

case("unreadable review verdict blocks as review_unverifiable", function()
  local prompt = "Independent read-only review of the current diff. Inspect every changed file, classify findings P0/P1/P2/P3 with evidence per file, and end with exactly a Verdict: GO or Verdict: NO-GO line."
  local st = ready()
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.complete_review(st, true, "looked at the diff, seems fine overall"), false)
  local reasons = Core.evaluate(st, cfg({ require_review = true }))
  has(table.concat(reasons, "; "), "review_unverifiable")
  Core.on_tool(st, "task", { prompt = prompt }, false, true)
  eq(Core.complete_review(st, true, "Checks green.\nVerdict: GO"), true)
  eq(#Core.evaluate(st, cfg({ require_review = true })), 0)
end)

case("proof lives in the evidence map, keyed by todo content", function()
  -- Proof is plugin state, never in the
  -- todo. The core todo_write schema filters any evidence field on
  -- installed binaries, and inline markers pollute titles — both retired.
  local st = Core.new_state("ship it")
  st._gate_command = GATE
  Core.on_tool(st, "todo_write", { todos = {
    { content = "proven by map", status = "completed" },
    { content = "bare", status = "completed" },
    { content = "field only", status = "completed", evidence = "direct field" },
  } }, false, true)
  Core.on_tool(st, "edit", { path = "x.py" }, false, true)
  Core.on_tool(st, "bash", { command = GATE }, false, true)
  st.last_text = "All tests pass."

  -- Inline text no longer counts.
  eq(Core.todo_evidence(st, { content = "x — evidence: inline", status = "completed" }), nil)
  -- Field carrier still wins when a build exposes it.
  eq(Core.todo_evidence(st, { content = "field only", status = "completed", evidence = "direct field" }), "direct field")
  -- Before attaching: "proven by map" and "bare" lack proof
  -- ("field only" proves via its direct field).
  eq(#Core.unevidenced_todos(st), 2)

  local ok_attached, aerr = Core.attach_evidence(st, "proven by map", "cargo test: 42 passed")
  eq(ok_attached, true)
  eq(aerr, nil)
  eq(Core.todo_evidence(st, { content = "proven by map", status = "completed" }), "cargo test: 42 passed")
  eq(#Core.unevidenced_todos(st), 1)

  local no_proof, perr = Core.attach_evidence(st, "bare", "   ")
  eq(no_proof, false)
  has(perr, "non-empty")

  local reasons = Core.evaluate(st, cfg({ require_evidence = true }))
  eq(#reasons, 1)
  has(reasons[1], "todo_no_evidence: bare")

  -- Proof for an unknown content is stored but reported as orphaned.
  eq(Core.attach_evidence(st, "renamed away", "old proof"), true)
  eq(#Core.orphan_evidence(st), 1)
  eq(Core.orphan_evidence(st)[1], "renamed away")

  -- Map persists through serialize/restore.
  local back = Core.restore(Core.serialize(st))
  eq(back.evidence_map["proven by map"], "cargo test: 42 passed")
  eq(#Core.unevidenced_todos(back), 1)
end)

case("default budget is ten continuations", function()
  eq(Core.new_state("x").max_continuations, 10)
  eq(Core.new_state("x", 3).max_continuations, 3)
end)

th.report()
