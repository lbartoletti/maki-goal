-- Pure decision logic for the /goal plugin: no maki calls, so the spec can
-- drive every gate without a host. The host wiring lives in init.lua.

local M = {}

M.DEFAULT_MAX_CONTINUATIONS = 10

-- Phrases that stop the work while dressed as its end. Matched case
-- insensitively on the assistant text of the finishing turn. Deliberately a
-- short list of deferral forms in French and English: a false positive only
-- costs one continuation, a missed one costs a manual "continue".
M.ABANDON_PHRASES = {
  "prochain palier",
  "dès votre go",
  "des votre go",
  "dites-moi si",
  "dites moi si",
  "si vous validez",
  "si tu valides",
  "limitation honnête",
  "limitation honnete",
  "non bloquant",
  "non-bloquant",
  "reste à vérifier",
  "restent à vérifier",
  "reste à confirmer",
  "chemins à confirmer",
  "je m'arrête ici",
  "je m'arrete ici",
  "à votre disposition pour la suite",
  "a votre disposition pour la suite",
  "prochaine action si vous",
  "next step when you are ready",
  "when you are ready",
  "happy to continue",
  "let me know when you would like",
  "for now, this is complete",
  "this wraps up",
  "stopping here",
}

local EDIT_TOOLS = { edit = true, write = true, multiedit = true, edit_lines = true, insert_lines = true }

-- Shell words that print their arguments instead of running them. A gate
-- name after one of these proves nothing: `echo "just test"` is not a test
-- run. The list is the common printers; the matching is segment based, so a
-- genuine call chained after `&&` still counts.
local PRINTERS = {
  echo = true,
  printf = true,
  cat = true,
  grep = true,
  rg = true,
  head = true,
  tail = true,
  sed = true,
  awk = true,
  ls = true,
  pwd = true,
  which = true,
}

-- Split a shell command into the segments a gate could hide in: top-level
-- `&&`, `||`, `;`, `|` and newlines. Quotes do not split, so a quoted gate
-- string stays inside its segment and the printer check rejects it there.
local function segments(command)
  local out, buf, quote = {}, {}, nil
  local i = 1
  while i <= #command do
    local c = command:sub(i, i)
    if quote then
      buf[#buf + 1] = c
      if c == quote then
        quote = nil
      end
    elseif c == "'" or c == '"' then
      quote = c
      buf[#buf + 1] = c
      i = i + 1
    elseif c == "\n" then
      out[#out + 1] = table.concat(buf)
      buf = {}
    elseif c == "&" and command:sub(i + 1, i + 1) == "&" then
      out[#out + 1] = table.concat(buf)
      buf = {}
      i = i + 2
    elseif c == "|" and command:sub(i + 1, i + 1) == "|" then
      out[#out + 1] = table.concat(buf)
      buf = {}
      i = i + 2
    elseif c == ";" or c == "|" then
      out[#out + 1] = table.concat(buf)
      buf = {}
    else
      buf[#buf + 1] = c
    end
    i = i + 1
  end
  out[#out + 1] = table.concat(buf)
  return out
end

local WRAPPERS = { env = true, timeout = true, nice = true, ionice = true, stdbuf = true }

-- Replace every quoted span with a placeholder, so a gate string that only
-- appears inside quotes (`echo "just test"`, `python -c "..."`) can never
-- satisfy the unquoted-prefix check below.
local function unquote(segment)
  return (segment:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''"))
end

-- First executable word of a segment, skipping env assignments and runner
-- wrappers (`FOO=1`, `env`, `timeout 120`, `nice -n 10`).
local function first_word(segment)
  local rest = segment:match("^%s*(.+)$") or segment
  while true do
    local word, tail = rest:match("^(%S+)%s*(.*)$")
    if not word then
      return nil
    end
    if word:find("^[%w_]+=") then
      rest = tail
    elseif WRAPPERS[word] then
      local stripped = tail:gsub("^%-%S+%s*", ""):gsub("^%d+%s+", "")
      if stripped == tail or stripped == "" then
        return word
      end
      rest = stripped
    else
      return word
    end
  end
end

-- The segment with any wrapper prefix removed, so `timeout 120 just test`
-- starts with the gate command itself.
local function unwrapped(segment)
  local rest = segment:match("^%s*(.-)%s*$") or segment
  while true do
    local word, tail = rest:match("^(%S+)%s*(.*)$")
    if not word then
      return rest
    end
    if word:find("^[%w_]+=") then
      rest = tail
    elseif WRAPPERS[word] then
      if tail == "" then
        return rest
      end
      rest = tail:gsub("^%-%S+%s+", ""):gsub("^%-%S+%s*$", ""):gsub("^%d+%s+", "")
    else
      return rest
    end
  end
end

-- A bash call ran the gate command when some unquoted segment starts with
-- it (after env/wrapper prefixes) and that segment is not a printer call.
-- `just test && just lint` counts; `echo just test`, `grep just test` and
-- `echo "just test"` do not.
function M.is_gate_run(command, gate_command)
  if type(command) ~= "string" or command == "" then
    return false
  end
  if type(gate_command) ~= "string" or gate_command == "" then
    return false
  end
  for _, segment in ipairs(segments(command)) do
    local plain = unquote(segment)
    local trimmed = unwrapped(plain)
    if PRINTERS[first_word(trimmed) or ""] then
      -- A printer segment proves nothing by itself.
    elseif trimmed == gate_command then
      return true
    else
      local boundary = trimmed:sub(#gate_command + 1, #gate_command + 1)
      if trimmed:sub(1, #gate_command) == gate_command and (boundary == "" or boundary == " " or boundary == "\t") then
        return true
      end
    end
  end
  return false
end

function M.has_abandon_phrase(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local lower = text:lower()
  for _, phrase in ipairs(M.ABANDON_PHRASES) do
    if lower:find(phrase, 1, true) then
      return phrase
    end
  end
  return nil
end

function M.new_state(objective, max_continuations)
  return {
    objective = objective,
    status = "active",
    continuations = 0,
    max_continuations = max_continuations or M.DEFAULT_MAX_CONTINUATIONS,
    seq = 0,
    last_edit_seq = nil,
    last_gate_ok_seq = nil,
    last_task_seq = nil,
    review_seq = nil,
    todos = nil,
    -- Proof lives in the plugin state — never in the todo itself.
    -- todo_write's core schema has no evidence field on installed
    -- binaries (additionalProperties=false filters it), and stuffing
    -- proof into `content` pollutes the title. Keyed by a stable internal
    -- todo id (see refresh_todos): renames keep their proof, and two
    -- items sharing one content get distinct proofs via occurrence.
    evidence_by_id = {},
    -- Legacy content-keyed map (pre-id states). Migrated on first read:
    -- each entry is assigned to the first matching todo id, then dropped.
    evidence_map = {},
    next_todo_id = 1,
    last_text = nil,
  }
end

-- Serializable snapshot for the on-disk state. Internal fields (the last
-- bash call, the pending review outcome) are recomputed from events after a
-- reload, so they are not saved.
function M.serialize(st)
  return {
    objective = st.objective,
    status = st.status,
    continuations = st.continuations,
    max_continuations = st.max_continuations,
    seq = st.seq,
    last_edit_seq = st.last_edit_seq,
    last_gate_ok_seq = st.last_gate_ok_seq,
    review_seq = st.review_seq,
    todos = st.todos,
    evidence_map = st.evidence_map,
    evidence_by_id = st.evidence_by_id,
    next_todo_id = st.next_todo_id,
  }
end

-- Rebuild live state from a saved snapshot. Returns nil plus a reason when
-- the document is not a goal state this plugin wrote.
function M.restore(doc)
  if type(doc) ~= "table" or type(doc.objective) ~= "string" or doc.objective == "" then
    return nil, "saved goal has no objective"
  end
  if doc.status ~= "active" and doc.status ~= "paused" and doc.status ~= "blocked" then
    return nil, "saved goal has an unknown status"
  end
  local function counter(value)
    if type(value) ~= "number" or value < 0 or value ~= math.floor(value) then
      return nil
    end
    return value
  end
  local st = M.new_state(doc.objective, counter(doc.max_continuations) or M.DEFAULT_MAX_CONTINUATIONS)
  st.status = doc.status
  st.continuations = counter(doc.continuations) or 0
  st.seq = counter(doc.seq) or 0
  st.last_edit_seq = counter(doc.last_edit_seq)
  st.last_gate_ok_seq = counter(doc.last_gate_ok_seq)
  st.review_seq = counter(doc.review_seq)
  if type(doc.todos) == "table" then
    local valid = true
    for _, item in ipairs(doc.todos) do
      if type(item) ~= "table" or type(item.content) ~= "string" or type(item.status) ~= "string" then
        valid = false
        break
      end
    end
    if valid then
      st.todos = doc.todos
    end
  end
  if type(doc.evidence_map) == "table" then
    local map = {}
    for k, v in pairs(doc.evidence_map) do
      if type(k) == "string" and type(v) == "string" and v:match("%S") then
        map[k] = v
      end
    end
    st.evidence_map = map
  end
  if type(doc.evidence_by_id) == "table" then
    local by_id = {}
    for k, v in pairs(doc.evidence_by_id) do
      if type(v) == "string" and v:match("%S") then
        local id = tonumber(k)
        if id ~= nil and id == math.floor(id) and id >= 1 then
          by_id[id] = v
        end
      end
    end
    st.evidence_by_id = by_id
  end
  st.next_todo_id = counter(doc.next_todo_id) or 1
  -- Ids written into restored todos must never collide with fresh ones.
  for _, item in ipairs(st.todos or {}) do
    if type(item) == "table" and type(item._goal_id) == "number" and item._goal_id >= st.next_todo_id then
      st.next_todo_id = item._goal_id + 1
    end
  end
  return st
end

local function as_id_list(ids)
  local out = {}
  for _, id in ipairs(ids or {}) do
    out[#out + 1] = id
  end
  return out
end

-- Assign stable internal ids to a new todo list and carry proofs across
-- renames. Matching runs per incoming item, in order:
--   1. exact: same id carried in the payload (when the host round-trips
--      our written todos back) — or same content+status with that id
--      still unpaired;
--   2. same content (any status), first unpaired;
--   3. rename: same position, priority and status, new content — the
--      proof follows the item, never a same-content twin by accident;
--   4. fresh id.
-- Status-only transitions ride on content matches (2), so closing an
-- item keeps its identity. Unpaired old ids keep their proof in
-- evidence_by_id and surface as orphans until a later write reuses them.
function M.refresh_todos(st, incoming)
  local old = st.todos or {}
  local old_by_id = {}
  for _, item in ipairs(old) do
    if type(item) == "table" and type(item._goal_id) == "number" then
      old_by_id[item._goal_id] = item
    end
  end
  local used = {}
  local out = {}
  for pos, raw in ipairs(incoming or {}) do
    if type(raw) ~= "table" then
      raw = {}
    end
    local item = {
      content = raw.content,
      status = raw.status,
      priority = raw.priority,
      evidence = raw.evidence,
    }
    local id = nil
    local carried = tonumber(raw._goal_id)
    if carried ~= nil and old_by_id[carried] ~= nil and not used[carried] then
      id = carried
    end
    if id == nil and type(item.content) == "string" then
      for _, prev in ipairs(old) do
        if type(prev._goal_id) == "number" and not used[prev._goal_id] and prev.content == item.content then
          id = prev._goal_id
          break
        end
      end
    end
    if id == nil then
      local prev = old[pos]
      if type(prev) == "table" and type(prev._goal_id) == "number" and not used[prev._goal_id]
        and prev.priority == item.priority and prev.status == item.status then
        id = prev._goal_id
      end
    end
    if id == nil then
      st.next_todo_id = (st.next_todo_id or 1)
      id = st.next_todo_id
      st.next_todo_id = id + 1
    end
    used[id] = true
    item._goal_id = id
    out[#out + 1] = item
  end
  -- Legacy migration: content-keyed proof attaches to the first matching
  -- id that has none yet, then the legacy entry is dropped for good.
  if type(st.evidence_map) == "table" then
    st.evidence_by_id = st.evidence_by_id or {}
    for content, proof in pairs(st.evidence_map) do
      local placed = false
      for _, item in ipairs(out) do
        if item.content == content and st.evidence_by_id[item._goal_id] == nil then
          st.evidence_by_id[item._goal_id] = proof
          placed = true
          break
        end
      end
      if placed then
        st.evidence_map[content] = nil
      end
    end
    -- Entries with no matching todo stay as orphans in the legacy map.
    if next(st.evidence_map) == nil then
      st.evidence_map = nil
    end
  end
  return out
end

-- Feed one finished tool call. `tool`/`input`/`is_error` mirror the host
-- ToolDone payload. Only calls that ran (duration present on the host side,
-- passed in as `ran`) move the clocks: a cancelled call proves nothing.
function M.on_tool(st, tool, input, is_error, ran)
  if not ran then
    return
  end
  if is_error then
    if tool == "bash" and st._gate_command and M.is_gate_run(input and input.command or "", st._gate_command) then
      st.last_gate_ok_seq = nil
      st.seq = st.seq + 1
      st._last_bash = { command = input.command or "", seq = st.seq }
    end
    return
  end
  st.seq = st.seq + 1
  if tool == "todo_write" then
    st.todos = M.refresh_todos(st, (input and input.todos) or {})
  elseif tool == "bash" then
    local command = input and input.command or ""
    st._last_bash = { command = command, seq = st.seq }
    if st._gate_command and M.is_gate_run(command, st._gate_command) then
      st.last_gate_ok_seq = st.seq
    end
  elseif tool == "task" then
    st.last_task_seq = st.seq
    local prompt = type(input) == "table" and type(input.prompt) == "string" and input.prompt or ""
    local lower = prompt:lower()
    st._pending_review = {
      seq = st.seq,
      substantive = #prompt >= 80
        and (lower:find("go") ~= nil or lower:find("review", 1, true) ~= nil or lower:find("revue", 1, true) ~= nil)
        and (prompt:find("P0") ~= nil or lower:find("verdict") ~= nil or lower:find("evidence") ~= nil or lower:find("preuve") ~= nil),
    }
  end
  if EDIT_TOOLS[tool] then
    st.last_edit_seq = st.seq
  end
end

-- Parse a reviewer verdict from output text when the host provides it.
-- Accept explicit markers first (<approved/>, verdict: GO), then a final
-- standalone GO line. NO-GO anywhere in the verdict position rejects.
function M.review_verdict(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local lower = text:lower()
  if lower:find("<disapproved") or lower:find("verdict%s*:%s*no%-go") or lower:find("no%-go") then
    -- A bare "no-go" mention inside a quoted prompt is not a verdict;
    -- require it as the decision line.
    if lower:find("<disapproved") or lower:find("verdict%s*:%s*no%-go") then
      return false
    end
  end
  if lower:find("<approved") or lower:find("verdict%s*:%s*go") then
    return true
  end
  if lower:find("\n%s*go%s*\n?$") or lower:match("^%s*go%s*$") then
    return true
  end
  if lower:find("\n%s*no%-go%s*\n?$") then
    return false
  end
  if lower:find("<disapproved") then
    return false
  end
  return nil
end

-- A task call only counts as a review once it came back non-error and its
-- prompt demanded a verdict (GO/NO-GO, P0..P3 classes, evidence).
-- `output_text` is optional: when the host supplies the reviewer output
-- (ToolDone payload), an explicit NO-GO/disapproved verdict rejects the
-- review; GO/approved confirms it. Without output text the prompt-demand
-- check is the fallback (documented limitation pending a core payload).
function M.complete_review(st, ok, output_text)
  local pending = st._pending_review
  st._pending_review = nil
  if not pending or not ok or not pending.substantive then
    return false
  end
  if output_text ~= nil then
    local verdict = M.review_verdict(output_text)
    if verdict == false then
      st._review_rejected_seq = pending.seq
      return false
    end
    if verdict == nil then
      -- Output present but unreadable as a verdict: do not count it, and
      -- remember that an unverifiable review happened (evaluate reports
      -- review_unverifiable so the continuation demands a readable verdict).
      st._review_unverifiable_seq = pending.seq
      return false
    end
  end
  st.review_seq = pending.seq
  return true
end

-- The configured gate command ran green after the last edit. `gate_ran` is
-- resolved by the host, which knows the option and the last bash call.
function M.gate_fresh(st, gate_command)
  if type(gate_command) ~= "string" or gate_command == "" then
    return false, "no_gate_command"
  end
  if st.last_gate_ok_seq == nil then
    return false, "gate_never_ran"
  end
  if st.last_edit_seq and st.last_gate_ok_seq < st.last_edit_seq then
    return false, "gate_before_last_edit"
  end
  return true, nil
end

function M.open_todos(st)
  local open = {}
  for _, item in ipairs(st.todos or {}) do
    if item.status == "pending" or item.status == "in_progress" then
      open[#open + 1] = item
    end
  end
  return open
end

-- Proof for a todo lives ONLY in plugin state, keyed by the item's stable
-- internal id (evidence_by_id). The core todo_write schema carries no
-- evidence field on installed binaries (additionalProperties=false
-- filters it), and inline markers pollute titles.
-- Renames keep their proof through refresh_todos matching; identical
-- contents are told apart by occurrence (1-based position among items
-- sharing that content).
function M.todo_evidence(st, item)
  if type(st) ~= "table" or type(item) ~= "table" then
    return nil
  end
  local ev = item.evidence
  if type(ev) == "string" and ev:match("%S") then
    return ev
  end
  local by_id = st.evidence_by_id
  if type(by_id) == "table" and type(item._goal_id) == "number" then
    local proof = by_id[item._goal_id]
    if type(proof) == "string" and proof:match("%S") then
      return proof
    end
  end
  -- Legacy map entry not yet migrated (no refresh since restore).
  local map = st.evidence_map
  if type(map) == "table" and type(item.content) == "string" then
    local proof = map[item.content]
    if type(proof) == "string" and proof:match("%S") then
      return proof
    end
  end
  return nil
end

-- Resolve the target item for an attach: exact content, occurrence-th
-- among items sharing it (default 1). Returns the item, its occurrence
-- count text for messages, or nil plus a reason naming the ambiguity.
function M.resolve_todo(st, content, occurrence)
  if type(content) ~= "string" or content == "" then
    return nil, nil, "content is required"
  end
  occurrence = tonumber(occurrence) or 1
  if occurrence ~= math.floor(occurrence) or occurrence < 1 then
    return nil, nil, "occurrence must be a positive integer (1 = first match)"
  end
  local matches = {}
  for _, item in ipairs(st.todos or {}) do
    if item.content == content then
      matches[#matches + 1] = item
    end
  end
  if #matches == 0 then
    return nil, "0", "no todo with content: " .. content
  end
  if occurrence > #matches then
    return nil, tostring(#matches),
      "occurrence " .. occurrence .. " out of range: only " .. #matches .. " todo(s) named \"" .. content .. "\""
  end
  return matches[occurrence], tostring(#matches), nil
end

function M.attach_evidence(st, content, proof, occurrence)
  if type(proof) ~= "string" or proof:match("%S") == nil then
    return false, "evidence must be non-empty proof text"
  end
  local item, _count, err = M.resolve_todo(st, content, occurrence)
  if not item then
    return false, err
  end
  st.evidence_by_id = st.evidence_by_id or {}
  st.evidence_by_id[item._goal_id] = proof
  return true, nil
end

-- A completed todo without proof does not prove its work (adopted from
-- g4bwy/maki-goal task contracts): when cfg.require_evidence is set, a
-- closed item must have proof by id (or a direct field when a build
-- exposes one).
function M.unevidenced_todos(st)
  local out = {}
  for _, item in ipairs(st.todos or {}) do
    if item.status == "completed" and M.todo_evidence(st, item) == nil then
      out[#out + 1] = item
    end
  end
  return out
end

-- Proof entries whose id matches no current todo (item removed), plus
-- unmigrated legacy contents. Reported by goal_get so orphaned proof is
-- visible, not silent. Renames do NOT orphan: their id carries over.
function M.orphan_evidence(st)
  local present = {}
  for _, item in ipairs(st.todos or {}) do
    if type(item._goal_id) == "number" then
      present[item._goal_id] = true
    end
  end
  local out = {}
  local by_content = {}
  for _, item in ipairs(st.todos or {}) do
    if type(item.content) == "string" then
      by_content[item.content] = true
    end
  end
  for id in pairs(st.evidence_by_id or {}) do
    if not present[id] then
      out[#out + 1] = "id " .. tostring(id)
    end
  end
  for content in pairs(st.evidence_map or {}) do
    if not by_content[content] then
      out[#out + 1] = content
    end
  end
  table.sort(out)
  return out
end

function M.evaluate(st, cfg)
  local reasons = {}
  if cfg.objective ~= nil and st.objective ~= cfg.objective then
    reasons[#reasons + 1] = "objective_changed"
  end
  for _, item in ipairs(M.open_todos(st)) do
    reasons[#reasons + 1] = "todo_open: " .. tostring(item.content)
  end
  if cfg.require_evidence then
    for _, item in ipairs(M.unevidenced_todos(st)) do
      reasons[#reasons + 1] = "todo_no_evidence: " .. tostring(item.content)
    end
  end
  local phrase = M.has_abandon_phrase(st.last_text)
  if phrase then
    reasons[#reasons + 1] = "abandon_phrase: " .. phrase
  end
  if cfg.gate_command and cfg.gate_command ~= "" then
    local fresh, why = M.gate_fresh(st, cfg.gate_command)
    if not fresh then
      reasons[#reasons + 1] = "gate: " .. tostring(why)
    end
  end
  if cfg.require_review then
    local reviewed = st.review_seq ~= nil
      and (st.last_edit_seq == nil or st.review_seq > st.last_edit_seq)
    if not reviewed then
      -- Distinguish "never reviewed" from "reviewed but unreadable": a
      -- completed review whose verdict could not be read must not pass as
      -- a clean completion, and the continuation must ask for a readable
      -- verdict instead of an unspecified re-review.
      if st._review_unverifiable_seq ~= nil
        and (st.last_edit_seq == nil or st._review_unverifiable_seq > st.last_edit_seq) then
        reasons[#reasons + 1] = "review_unverifiable: rerun the review and require a readable Verdict: GO/NO-GO line"
      else
        reasons[#reasons + 1] = "review_missing"
      end
    end
  end
  return reasons
end

function M.continuation_message(objective, reasons, n, max)
  local lines = {
    "Continue working toward the active goal. Do not stop, do not summarize as done, and do not defer the rest to a later step or to the user. The goal is not finished until every verification below passes on the current files:",
    "",
    "Objective: " .. objective,
    "",
    "Unmet conditions (continuation " .. n .. "/" .. max .. "):",
  }
  for _, reason in ipairs(reasons) do
    lines[#lines + 1] = "- " .. reason
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] =
    "Run the configured verification after your last edit, close every open todo, and get an independent review if one is required. Only then finish. If a condition truly cannot be met, say exactly which one and what external input unblocks it, in this turn."
  return table.concat(lines, "\n")
end

function M.status_line(st)
  if not st then
    return "no goal — /goal <objective> to start"
  end
  return string.format(
    "%s · %s · continuations %d/%d · open todos %d",
    st.objective,
    st.status,
    st.continuations,
    st.max_continuations,
    #M.open_todos(st)
  )
end

return M
