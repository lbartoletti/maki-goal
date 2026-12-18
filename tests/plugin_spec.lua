package.path = "lua/?.lua;tests/?.lua;tests/maki/?.lua;" .. package.path
local stub = require("stub")
local th = require("maki.test_helpers")
local case, eq, has = th.case, th.eq, th.has

-- Load the real plugin against the stub host.
dofile("plugin/goal.lua")

local tools = stub.tools()
local autocmds = stub.autocmds()

local function call(name, input)
  return tools[name].handler(input or {}, {})
end

-- Achieve-and-erase whatever goal is live, so cases stay independent
-- (the plugin keeps in-memory state per session across stub.reset()).
local uniq = 0
local function fresh_objective(tag)
  uniq = uniq + 1
  return tag .. " #" .. uniq
end

local function achieve_current()
  stub.set_opts("gate_command", "")
  stub.set_opts("require_review", false)
  autocmds.ToolDone({ data = { session_id = "s1", tool = "todo_write", input = { todos = { { content = "__cleanup__", status = "completed" } } }, duration_ms = 1, is_error = false } })
  call("goal_update", { action = "evidence", content = "__cleanup__", evidence = "cleanup proof" })
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
end

case("plugin loads and registers the three tools", function()
  eq(tools.goal_set ~= nil, true)
  eq(tools.goal_get ~= nil, true)
  eq(tools.goal_update ~= nil, true)
end)

case("goal_update has no agent-side clear action (G3)", function()
  local enum = tools.goal_update.schema.properties.action.enum
  eq(#enum, 3)
  eq(enum[1], "pause")
  eq(enum[2], "resume")
  eq(enum[3], "evidence")
  for _, a in ipairs(enum) do
    eq(a ~= "clear", true, "clear must not be offered to the agent")
  end
  local st = call("goal_set", { objective = fresh_objective("clear-test") })
  has(st.llm_output, "goal started")
  local cleared = call("goal_update", { action = "clear" })
  eq(cleared.is_error, true)
  has(cleared.llm_output, "unknown action")
  -- Clean up via the state machine itself: achieve it.
  stub.set_opts("gate_command", "")
  autocmds.ToolDone({ data = { session_id = "s1", tool = "todo_write", input = { todos = { { content = "a", status = "completed" } } }, duration_ms = 1, is_error = false } })
  call("goal_update", { action = "evidence", content = "a", evidence = "proof" })
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  local gone = call("goal_get", {})
  has(gone.llm_output, "no active goal")
  stub.reset()
end)

case("a second goal_set with a different objective is refused (G4)", function()
  stub.reset()
  stub.set_opts("gate_command", "just test")
  local first = call("goal_set", { objective = "g4 objective", max_continuations = 5 })
  has(first.llm_output, "goal started")
  -- Spend budget with an edit (gate stale) then TurnEnd.
  autocmds.ToolDone({ data = { session_id = "s1", tool = "edit", input = { path = "x.py" }, duration_ms = 5, is_error = false } })
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  local refused = call("goal_set", { objective = "different goal" })
  eq(refused.is_error, true)
  has(refused.llm_output, "different objective")
  -- Same objective re-arms instead of resetting: 1 spent + 5 topped up
  -- on the remaining 4 = 9 of 10 total.
  local again = call("goal_set", { objective = "g4 objective", max_continuations = 5 })
  eq(again.is_error, nil)
  has(again.llm_output, "re-armed")
  has(again.llm_output, "continuations: 1/10", "budget tops up, never resets to a fresh counter")
  stub.reset()
end)

case("goal_set normalises a zero budget (G13)", function()
  stub.reset()
  achieve_current()
  local r = call("goal_set", { objective = fresh_objective("g13"), max_continuations = 0 })
  has(r.llm_output, "continuations: 0/10")
  achieve_current()
  stub.reset()
end)

case("completion needs proof of work with no gate configured (G1/G3)", function()
  stub.reset()
  achieve_current()
  stub.set_opts("gate_command", "")
  local r = call("goal_set", { objective = fresh_objective("g1") })
  has(r.llm_output, "no_evidence_of_work")
  -- Close a todo without proof: still blocked.
  autocmds.ToolDone({ data = { session_id = "s1", tool = "todo_write", input = { todos = { { content = "a", status = "completed" } } }, duration_ms = 1, is_error = false } })
  local after_close = call("goal_get", {})
  has(after_close.llm_output, "no_evidence_of_work")
  -- Attach proof, then TurnEnd must achieve (flash + transcript record).
  local attached = call("goal_update", { action = "evidence", content = "a", evidence = "cargo test: 42 passed" })
  eq(attached.is_error, nil)
  has(attached.llm_output, "evidence attached")
  stub.flashes()[1] = nil
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  has(table.concat(stub.flashes(), "\n"), "Goal achieved")
  local transcript = ""
  for _, n in ipairs(stub.notifies()) do
    transcript = transcript .. n.msg .. "\n"
  end
  has(transcript, "Goal achieved")
  stub.reset()
end)

case("budget exhaustion keeps a blocked, resumable goal (G11)", function()
  stub.reset()
  achieve_current()
  stub.set_opts("gate_command", "just test")
  call("goal_set", { objective = fresh_objective("g11"), max_continuations = 1 })
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  local report = call("goal_get", {})
  has(report.llm_output, "status: blocked")
  -- The blocked state is persisted, not erased.
  local found = false
  for _ in pairs(stub.files()) do
    found = true
  end
  eq(found, true, "state file must survive budget exhaustion")
  -- Resume works from the transcript-visible blocked state.
  local resumed = call("goal_update", { action = "resume" })
  eq(resumed.is_error, nil)
  stub.reset()
end)

case("continuations that change nothing stop the goal before its budget", function()
  stub.reset()
  achieve_current()
  stub.set_opts("gate_command", "just test")
  call("goal_set", { objective = fresh_objective("stall"), max_continuations = 10 })
  for _ = 1, 3 do
    autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  end
  local report = call("goal_get", {})
  has(report.llm_output, "status: blocked")
  has(report.llm_output, "continuations: 2/10", "stopped on the stall, budget left")
  local transcript = ""
  for _, n in ipairs(stub.notifies()) do
    transcript = transcript .. n.msg .. "\n"
  end
  has(transcript, "no progress in 2 continuations")
  -- Resume restarts the count: one more unchanged turn does not stop it.
  call("goal_update", { action = "resume" })
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  has(call("goal_get", {}).llm_output, "status: active")
  stub.reset()
end)

case("an edit between turns keeps the goal running", function()
  stub.reset()
  achieve_current()
  stub.set_opts("gate_command", "just test")
  call("goal_set", { objective = fresh_objective("progress"), max_continuations = 10 })
  for i = 1, 4 do
    autocmds.ToolDone({ data = { session_id = "s1", tool = "edit", input = { path = "f" .. i .. ".py" }, duration_ms = 5, is_error = false } })
    autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  end
  has(call("goal_get", {}).llm_output, "status: active")
  stub.reset()
end)

case("max_stalled_continuations = 0 leaves only the budget", function()
  stub.reset()
  achieve_current()
  stub.set_opts("gate_command", "just test")
  stub.set_opts("max_stalled_continuations", 0)
  call("goal_set", { objective = fresh_objective("nostall"), max_continuations = 3 })
  for _ = 1, 3 do
    autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  end
  has(call("goal_get", {}).llm_output, "status: active")
  autocmds.TurnEnd({ data = { session_id = "s1", reason = "finished" } })
  has(call("goal_get", {}).llm_output, "status: blocked")
  stub.set_opts("max_stalled_continuations", nil)
  -- Re-arm so the next case's achieve_current() can close it.
  call("goal_update", { action = "resume" })
  stub.reset()
end)

case("changing gate_command mid-goal refreshes the clocks (G10)", function()
  stub.reset()
  achieve_current()
  stub.set_opts("gate_command", "just test")
  call("goal_set", { objective = fresh_objective("g10") })
  autocmds.ToolDone({ data = { session_id = "s1", tool = "bash", input = { command = "just test" }, duration_ms = 5, is_error = false } })
  local green = call("goal_get", {})
  eq(green.llm_output:find("gate:", 1, true), nil)
  stub.set_opts("gate_command", "just lint")
  local stale = call("goal_get", {})
  has(stale.llm_output, "gate_never_ran")
  stub.reset()
end)

th.report()
