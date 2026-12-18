-- /goal: keep the agent working toward one objective until objective gates
-- pass. The loop rides TurnEnd, not agent.stop: continuations there are
-- capped at three in a row, far too few for a long task. Completion is an
-- obligation of evidence, never of the model's own say-so. The model cannot
-- mark a goal complete; gates decide:

-- - no todo_write item left pending or in_progress
-- - the configured gate command ran green after the last edit (a probe on a
--   fake binary is not the command, and neither is a stale green run)
-- - no deferral wording ("next step when ready", "non bloquant", ...) in
--   the finishing answer
-- - optionally, an independent review (task call) after the last edit

-- State is persisted per session under the plugin data dir, so a goal
-- survives a restart of maki: /goal status or resume finds it again.

local Core = require("goal_core")

local opts = maki.api.register_options({
  max_continuations = {
    default = Core.DEFAULT_MAX_CONTINUATIONS,
    min = 1,
    desc = "Automatic continuations per goal before the plugin stops and reports the unmet gates.",
  },
  gate_command = {
    type = "string",
    desc = "Command that proves the work, e.g. \"just test\". A green run counts only after the last edit. Empty disables the gate.",
  },
  require_review = {
    default = false,
    desc = "Require a substantive review (task verdict: GO/NO-GO with P0/P1 classes) after the last edit before the goal may finish.",
  },
  max_stalled_continuations = {
    default = Core.DEFAULT_MAX_STALLED,
    min = 0,
    desc = "Stop the goal as blocked after this many continuations in a row that changed nothing the gates read (no edit, todo, proof, gate or review run) and left the same unmet gates. 0 disables.",
  },
  require_evidence = {
    default = false,
    desc = "Require every completed todo to carry proof attached via goal_update action=evidence (adopted from g4bwy/maki-goal contracts). A closed todo without proof stays a blocker.",
  },
})

local goals = {}

-- Persisted under the session data dir (state/sessions/data/<session>/goal/).
-- A goal is saved on every mutation that matters; its state file is
-- removed when it ends achieved or explicitly cleared by the user. An
-- exhausted goal stays on disk as blocked so it can be resumed.
local function state_path(sid)
  local dir, err = maki.session.data_dir({ session = sid })
  if not dir then
    return nil, err
  end
  return maki.fs.joinpath(dir, "goal.json")
end

local function save(sid)
  local st = goals[sid]
  if not st then
    return
  end
  local path, err = state_path(sid)
  if not path then
    maki.log.warn("goal: cannot resolve state path for " .. tostring(sid) .. ": " .. tostring(err))
    return
  end
  local mkdir_ok = maki.fs.mkdir(maki.fs.dirname(path), { parents = true })
  if not mkdir_ok then
    maki.log.warn("goal: cannot create state dir for " .. tostring(sid))
    return
  end
  local encoded, enc_err = maki.json.encode(Core.serialize(st))
  if not encoded then
    maki.log.warn("goal: cannot encode state: " .. tostring(enc_err))
    return
  end
  local ok, write_err = maki.fs.atomic_write(path, encoded)
  if not ok then
    maki.log.warn("goal: cannot save state: " .. tostring(write_err))
  end
end

local function load(sid)
  local path = state_path(sid)
  if not path then
    return nil
  end
  local content = maki.fs.read(path)
  if not content then
    return nil
  end
  local doc, dec_err = maki.json.decode(content, { luanil = { object = true, array = true } })
  if not doc then
    maki.log.warn("goal: cannot decode saved state for " .. tostring(sid) .. ": " .. tostring(dec_err))
    return nil
  end
  local st, restore_err = Core.restore(doc)
  if not st then
    maki.log.warn("goal: saved state rejected: " .. tostring(restore_err))
    return nil
  end
  -- A restored goal never auto-continues: it comes back paused, whatever
  -- status it was saved with, until /goal resume.
  st.status = "paused"
  Core.sync_gate_command(st, opts.gate_command)
  return st
end

local function erase(sid)
  local path = state_path(sid)
  if path then
    maki.fs.rm(path, { force = true })
  end
end

local function goal_of(sid)
  return goals[sid] or load(sid)
end

local function last_text_of(message)
  if type(message) ~= "table" then
    return nil
  end
  local parts = {}
  for _, block in ipairs(message.content or {}) do
    if type(block) == "table" and type(block.text) == "string" then
      parts[#parts + 1] = block.text
    end
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, "\n")
end

local function hint(sid)
  local st = goals[sid]
  maki.ui.set_status_hint(st and { { " Goal " .. Core.status_line(st) .. " ", "foreground" } } or nil, {
    session = sid,
  })
end

-- Gate configuration for evaluate(). Passing the goal's own objective makes
-- evaluate()'s objective_changed check compare the state with itself, so it
-- never fires from here: drift is prevented upstream, by restart_state
-- refusing a different objective (G4). The objective text itself is never
-- judged (G2): only todos, proof, the gate command and the review are.
local function cfg_for(st)
  return {
    objective = st and st.objective or nil,
    gate_command = opts.gate_command,
    require_review = opts.require_review,
    require_evidence = opts.require_evidence,
  }
end

-- Transcript-visible record for a terminal transition (G11): a flash
-- disappears; a session message stays in the transcript and can be
-- resumed from. Best-effort — the persisted state is the source of truth.
local function report_in_transcript(sid, text)
  local ok, err = pcall(maki.session.notify, text, { session = sid, wake = false, display = "goal" })
  if not ok then
    maki.log.warn("goal: cannot record in transcript: " .. tostring(err))
  end
end

local function finish(sid, st, reasons, why)
  -- Budget exhausted or stalled: keep the state (blocked) so /goal resume
  -- or a second goal_set with the same objective can continue it
  -- (G4/G11). Nothing is erased here; only an achieved or explicitly
  -- cleared goal removes its state file.
  st.status = "blocked"
  save(sid)
  hint(sid)
  local text = "Goal stopped after " .. st.continuations .. " continuations. Unmet gates: "
    .. table.concat(reasons, "; ")
    .. "\nObjective: " .. tostring(st.objective)
  maki.ui.flash(text)
  report_in_transcript(sid, "Goal blocked (" .. (why or "budget exhausted") .. ").\n" .. text
    .. "\nResume with /goal resume (or goal_update action=resume) after addressing the unmet gates.")
end

local function continue_goal(sid, st, reasons)
  st.continuations = st.continuations + 1
  Core.clear_last_text(st)
  save(sid)
  hint(sid)
  local message = Core.continuation_message(st.objective, reasons, st.continuations, st.max_continuations)
  maki.ui.flash("Goal: gates unmet (" .. #reasons .. "), continuing " .. st.continuations .. "/" .. st.max_continuations)
  maki.session.notify(message, { session = sid, wake = true, display = "goal: continuing" })
end

maki.api.create_autocmd("TurnComplete", {
  callback = function(ev)
    local st = goals[ev.data.session_id]
    if st and not ev.data.id then
      st.last_text = last_text_of(ev.data.message) or st.last_text
    end
  end,
})

maki.api.create_autocmd("ToolDone", {
  callback = function(ev)
    local st = goals[ev.data.session_id]
    if not st then
      return
    end
    -- A backgrounded call lands a receipt ToolDone with a duration, before
    -- its work ran: it proves nothing yet. The payload carries no
    -- backgrounded flag, so a receipt cannot be told from a completion
    -- here; the landed result fires a second ToolDone that re-judges.
    local ran = ev.data.duration_ms ~= nil
    local was_error = ev.data.is_error == true
    Core.on_tool(st, ev.data.tool, ev.data.input or {}, was_error, ran)
    if ev.data.tool == "task" then
      -- Forward reviewer output when the payload carries it (output/text/
      -- result fields vary by host version); nil keeps the prompt-demand
      -- fallback in complete_review.
      local out = ev.data.output or ev.data.text or ev.data.result
      if type(out) == "table" then
        out = out.llm_output or out.text or out.output
      end
      Core.complete_review(st, ran and not was_error, type(out) == "string" and out or nil)
    end
    save(ev.data.session_id)
  end,
})

maki.api.create_autocmd({ "TurnEnd", "TurnError" }, {
  callback = function(ev)
    local sid = ev.data.session_id
    local st = goals[sid]
    if not st then
      return
    end
    if ev.event == "TurnError" then
      st.status = "paused"
      save(sid)
      hint(sid)
      maki.ui.flash("Goal paused: the turn failed. /goal resume to retry.")
      return
    end
    local reason = ev.data.reason
    if reason == "cancelled" or reason == "dropped" then
      st.status = "paused"
      save(sid)
      hint(sid)
      maki.ui.flash("Goal paused (turn " .. tostring(reason) .. "). /goal resume to continue.")
      return
    end
    if reason ~= "finished" and reason ~= "max_tokens" then
      return
    end
    if ev.data.id then
      return
    end
    if st.status ~= "active" then
      return
    end
    local reasons = Core.evaluate(st, cfg_for(st))
    if #reasons == 0 then
      local achieved = "Goal achieved: " .. st.objective
      goals[sid] = nil
      erase(sid)
      hint(sid)
      maki.ui.flash(achieved)
      report_in_transcript(sid, achieved)
      return
    end
    if Core.note_stall(st, reasons, opts.max_stalled_continuations) then
      finish(sid, st, reasons, "no progress in " .. tostring(st._stalled) .. " continuations in a row")
      return
    end
    if st.continuations >= st.max_continuations then
      finish(sid, st, reasons)
      return
    end
    maki.async.run(function()
      if goals[sid] ~= st or st.status ~= "active" then
        return
      end
      continue_goal(sid, st, reasons)
    end)
  end,
})

maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    goals[ev.data.session_id] = nil
  end,
})

-- A restored goal never resumes on its own: the user re-arms it.
maki.api.create_autocmd("TurnStart", {
  callback = function(ev)
    local sid = ev.data.session_id
    if not goals[sid] then
      local st = load(sid)
      if st then
        goals[sid] = st
        hint(sid)
      end
    end
  end,
})

maki.api.create_autocmd("SessionFocusChanged", {
  callback = function(ev)
    local st = load(ev.data.session_id)
    if st and not goals[ev.data.session_id] then
      goals[ev.data.session_id] = st
      hint(ev.data.session_id)
    end
  end,
})

maki.api.register_command({
  name = "/goal",
  description = "Pursue an objective across turns until its gates pass: /goal <objective>, pause, resume, clear, status",
  nargs = "*",
  handler = function(cmd)
    local args = (cmd.args or ""):match("^%s*(.-)%s*$")
    local sid, err = maki.session.current()
    if not sid then
      maki.ui.flash("Goal: no current session (" .. tostring(err) .. ")")
      return
    end
    if args == "pause" then
      local st = goal_of(sid)
      if st then
        goals[sid] = st
        st.status = "paused"
        save(sid)
        hint(sid)
      end
      maki.ui.flash("Goal paused.")
      return
    end
    if args == "resume" then
      local st = goal_of(sid)
      if not st then
        maki.ui.flash("No goal to resume. /goal <objective> to start one.")
        return
      end
      goals[sid] = st
      Core.sync_gate_command(st, opts.gate_command)
      st.status = "active"
      Core.reset_stall(st)
      save(sid)
      hint(sid)
      maki.ui.flash("Goal resumed. " .. Core.status_line(st))
      maki.session.notify(
        Core.continuation_message(st.objective, Core.evaluate(st, cfg_for(st)), st.continuations, st.max_continuations),
        { session = sid, wake = true, display = "goal: resumed" }
      )
      return
    end
    if args == "clear" then
      goals[sid] = nil
      erase(sid)
      hint(sid)
      maki.ui.flash("Goal cleared.")
      return
    end
    if args == "status" or args == "" then
      maki.ui.flash(Core.status_line(goal_of(sid)))
      return
    end
    -- Starting over an existing goal (G4): same objective re-arms it
    -- (budget topped up, todos/proofs kept); a different objective is
    -- refused until the user clears explicitly.
    local existing = goal_of(sid)
    if existing then
      local ok, why = Core.restart_state(existing, args, opts.max_continuations)
      if not ok then
        maki.ui.flash("Goal: " .. tostring(why))
        return
      end
      goals[sid] = existing
      Core.sync_gate_command(existing, opts.gate_command)
      save(sid)
      hint(sid)
      maki.ui.flash("Goal re-armed. " .. Core.status_line(existing))
      maki.session.notify(
        Core.continuation_message(existing.objective, Core.evaluate(existing, cfg_for(existing)), existing.continuations, existing.max_continuations),
        { session = sid, wake = true, display = "goal: resumed" }
      )
      return
    end
    local st = Core.new_state(args, opts.max_continuations)
    Core.sync_gate_command(st, opts.gate_command)
    goals[sid] = st
    save(sid)
    hint(sid)
    maki.ui.flash("Goal set. " .. Core.status_line(st))
    maki.session.notify(
      "Work toward this goal until every verification passes on the current files. "
        .. "Do not stop at a summary, do not defer the rest, and do not declare non-blocking leftovers: "
        .. "unfinished work stays open todos, a stale or missing gate run, or an unreviewed last edit.\n\nObjective: "
        .. args,
      { session = sid, wake = true, display = "goal: started" }
    )
  end,
})

-- Agent entry points (headless/automation): slash commands are not
-- dispatched there, so the same state machine is exposed as tools. They
-- share goals[sid], persistence and gates with /goal; a goal started by
-- tool continues on TurnEnd exactly like one started by slash.
local function tool_session()
  local sid, err = maki.session.current()
  if not sid then
    return nil, "no current session (" .. tostring(err) .. ")"
  end
  return sid, nil
end

local function goal_report(st)
  if not st then
    return "no active goal in this session"
  end
  local reasons = Core.evaluate(st, cfg_for(st))
  local lines = {
    "status: " .. tostring(st.status),
    "objective: " .. tostring(st.objective),
    "continuations: " .. tostring(st.continuations) .. "/" .. tostring(st.max_continuations),
    "open todos: " .. tostring(#Core.open_todos(st)),
  }
  if #Core.unevidenced_todos(st) > 0 then
    lines[#lines + 1] = "unevidenced completed todos: " .. tostring(#Core.unevidenced_todos(st))
  end
  local orphans = Core.orphan_evidence(st)
  if #orphans > 0 then
    lines[#lines + 1] = "orphaned evidence (no matching todo): " .. table.concat(orphans, ", ")
  end
  if reasons and #reasons > 0 then
    lines[#lines + 1] = "unmet: " .. table.concat(reasons, "; ")
  else
    lines[#lines + 1] = "unmet: (none — gates pass)"
  end
  return table.concat(lines, "\n")
end

maki.api.register_tool({
  name = "goal_set",
  plugin = "goal",
  kind = "execute",
  permission = "session_write",
  description = [[Start pursuing an objective in this session until the /goal gates pass (todos closed, gate command fresh after last edit, no deferral wording, evidence/review when configured).

Use this to take ownership of a multi-turn objective, especially in headless runs where slash commands are not dispatched. The goal then loops on TurnEnd: unfinished work comes back as continuation prompts listing the unmet gates. Stop starting side work not in the objective. Report the returned status; never declare the objective done yourself — the gates decide.]],
  schema = {
    type = "object",
    properties = {
      objective = { type = "string", description = "The objective to pursue until every gate passes. Required." },
      max_continuations = { type = "integer", description = "Continuation budget override (default from plugin options)." },
    },
    required = { "objective" },
  },
  handler = function(input, _ctx)
    local sid, serr = tool_session()
    if not sid then
      return { llm_output = "error: " .. serr, is_error = true }
    end
    local objective = type(input.objective) == "string" and input.objective:match("^%s*(.-)%s*$") or ""
    if objective == "" then
      return { llm_output = "error: objective is required", is_error = true }
    end
    -- A second goal_set must not reset spent continuations or discard
    -- proof (G4): same objective re-arms via restart_state (budget tops
    -- up), a different objective is refused until the user clears.
    local existing = goal_of(sid)
    if existing then
      local ok, why = Core.restart_state(existing, objective, tonumber(input.max_continuations) or opts.max_continuations)
      if not ok then
        return { llm_output = "error: " .. tostring(why), is_error = true }
      end
      goals[sid] = existing
      Core.sync_gate_command(existing, opts.gate_command)
      save(sid)
      hint(sid)
      return { llm_output = "goal re-armed\n" .. goal_report(existing) }
    end
    local st = Core.new_state(objective, tonumber(input.max_continuations) or opts.max_continuations)
    Core.sync_gate_command(st, opts.gate_command)
    goals[sid] = st
    save(sid)
    hint(sid)
    return { llm_output = "goal started\n" .. goal_report(st) }
  end,
})

maki.api.register_tool({
  name = "goal_get",
  plugin = "goal",
  kind = "execute",
  permission = "session_read",
  description = [[Read the current /goal state for this session: status, objective, continuations, open/evidenceless todos and the exact unmet gates. Use before claiming anything about goal progress.]],
  schema = { type = "object", properties = {} },
  handler = function(_input, _ctx)
    local sid, serr = tool_session()
    if not sid then
      return { llm_output = "error: " .. serr, is_error = true }
    end
    local st = goal_of(sid)
    if st then
      goals[sid] = st
      -- Reading the state also refreshes the gate clocks when the
      -- configured command changed (G10: the option is editable live).
      Core.sync_gate_command(st, opts.gate_command)
    end
    return { llm_output = goal_report(st) }
  end,
})

maki.api.register_tool({
  name = "goal_update",
  plugin = "goal",
  kind = "execute",
  permission = "session_write",
  description = [[Manage the current goal lifecycle: pause, resume, or attach proof to a completed todo. Completion is never yours to declare — when every gate passes the plugin clears the goal itself on TurnEnd. To prove a finished todo, call action="evidence" with its exact content and the proof (command output, file, measured figure): proof lives in goal state keyed by stable todo id, never in the todo text. Only a completed todo can carry proof. Clearing a goal is a user action (/goal clear); there is deliberately no agent-side clear, so the model cannot drop an unmet goal.]],
  schema = {
    type = "object",
    properties = {
      action = {
        type = "string",
        enum = { "pause", "resume", "evidence" },
        description = "Lifecycle action, or \"evidence\" to attach proof. Required. There is no agent-side clear.",
      },
      content = {
        type = "string",
        description = "Exact todo content the proof belongs to (action=\"evidence\" only).",
      },
      occurrence = {
        type = "integer",
        description = "Which item with that content to prove, 1-based among same-content items (default 1). Required to tell two identical todos apart; goal_get names the count when ambiguous.",
      },
      evidence = {
        type = "string",
        description = "Proof text: command + output summary, file path, or measured figure (action=\"evidence\" only).",
      },
    },
    required = { "action" },
  },
  handler = function(input, _ctx)
    local sid, serr = tool_session()
    if not sid then
      return { llm_output = "error: " .. serr, is_error = true }
    end
    local action = input.action
    -- No agent-side clear (G3): dropping the goal is the user's call
    -- (/goal clear). The model must not be able to make an unmet goal
    -- disappear by clearing it.
    local st = goal_of(sid)
    if not st then
      return { llm_output = "error: no active goal to " .. tostring(action) .. " in this session", is_error = true }
    end
    goals[sid] = st
    Core.sync_gate_command(st, opts.gate_command)
    if action == "evidence" then
      local attached, aerr = Core.attach_evidence(st, input.content, input.evidence, input.occurrence)
      if not attached then
        return { llm_output = "error: " .. tostring(aerr), is_error = true }
      end
      st.seq = st.seq + 1
      save(sid)
      hint(sid)
      local occ = tonumber(input.occurrence) or 1
      local suffix = occ > 1 and (" (occurrence " .. occ .. ")") or ""
      return { llm_output = "evidence attached for: " .. tostring(input.content) .. suffix .. "\n" .. goal_report(st) }
    end
    if action == "pause" then
      st.status = "paused"
      save(sid)
      hint(sid)
      return { llm_output = "goal paused\n" .. goal_report(st) }
    end
    if action == "resume" then
      st.status = "active"
      Core.reset_stall(st)
      save(sid)
      hint(sid)
      return { llm_output = "goal resumed\n" .. goal_report(st) }
    end
    return { llm_output = "error: unknown action " .. tostring(action), is_error = true }
  end,
})

maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = "- While a /goal is active, keep the todo list current, rerun the verification after your last edit, "
    .. "and finish only when every gate passes. Declaring leftovers non-blocking does not end the goal.",
})
