-- Pure decision logic for the /goal plugin: no maki calls, so the spec can
-- drive every gate without a host. The host wiring lives in plugin/goal.lua.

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
  "let me know if",
  "next steps:",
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
-- `&&`, `||`, `;`, `|` and newlines. Each segment records the separator
-- that followed it: a run masked by `||`/`|`/`; true`/`; exit 0` must not
-- read green (see is_gate_run). Quotes do not split, so a quoted gate
-- string stays inside its segment and the printer check rejects it there.
-- Returns a list of { text, sep } where sep is "&&", "||", ";", "|", "\n"
-- or nil (end of command).
local function segments(command)
  local out, buf, quote = {}, {}, nil
  local i = 1
  local function flush(sep)
    out[#out + 1] = { text = table.concat(buf), sep = sep }
    buf = {}
  end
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
    elseif c == "\n" then
      flush("\n")
    elseif c == "&" and command:sub(i + 1, i + 1) == "&" then
      flush("&&")
      i = i + 2
    elseif c == "|" and command:sub(i + 1, i + 1) == "|" then
      flush("||")
      i = i + 2
    elseif c == ";" or c == "|" then
      flush(c)
    else
      buf[#buf + 1] = c
    end
    i = i + 1
  end
  flush(nil)
  return out
end

local WRAPPERS = { env = true, timeout = true, nice = true, ionice = true, stdbuf = true, time = true, nohup = true }

-- Replace every quoted span with a placeholder, so a gate string that only
-- appears inside quotes (`echo "just test"`, `python -c "..."`) can never
-- satisfy the unquoted-prefix check below.
local function unquote(segment)
  return (segment:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''"))
end

-- Drop leading shell wrappers and env assignments from a segment, so
-- `timeout -s KILL 5 just test`, `env FOO=1 cmd`, `nice -n 10 cmd` and
-- `(just test)` start with the wrapped command itself. Wrapper option
-- values are consumed token by token: an option that takes a separate
-- value token (`-s KILL`, `-k 5`, `-n 10`, `--signal KILL`) skips both.
-- A "(" is a subshell opener and is skipped like a wrapper; stray "("
-- tokens are harmless because only the prefix shape is being stripped.
local function unwrapped(segment)
  local rest = segment:match("^%s*(.-)%s*$") or segment
  while true do
    local word, tail = rest:match("^(%S+)%s*(.*)$")
    if not word then
      return rest
    end
    if word:sub(1, 1) == "(" then
      -- Subshell opener, possibly glued to the command `(just`.
      local glued = word:sub(2)
      rest = glued ~= "" and (glued .. (tail ~= "" and " " .. tail or "")) or tail
      if rest == "" then
        return rest
      end
    elseif word:find("^[%w_]+=") then
      rest = tail
    elseif WRAPPERS[word] then
      if tail == "" then
        return rest
      end
      -- Skip this wrapper's options and their separate values, then its
      -- duration token for `timeout` (120, 1m30s, ...). Looped because
      -- options chain (`timeout -s KILL -k 5 10 ...`). A wrapper with no
      -- options (`env just test`) simply yields its tail.
      local consumed = tail
      while true do
        local opt, otail = consumed:match("^(%-%S+)%s*(.*)$")
        if not opt then
          break
        end
        if opt:find("=", 1, true) or #opt > 2 then
          consumed = otail
        elseif word == "timeout" and (opt == "-s" or opt == "-k" or opt == "--signal" or opt == "--kill-after") then
          consumed = otail:gsub("^%S+%s*", "")
        elseif word == "nice" and opt == "-n" then
          consumed = otail:gsub("^%S+%s*", "")
        elseif word == "stdbuf" then
          consumed = otail:gsub("^%S+%s*", "")
        else
          consumed = otail
        end
      end
      if word == "timeout" then
        consumed = consumed:gsub("^%d[%w.]*%s+", "")
      end
      rest = consumed
      if rest == "" then
        return rest
      end
    else
      return rest
    end
  end
end

-- Drop a trailing "# comment" from an unquoted segment: everything from
-- the first whitespace-led "#" to the end of the line is a comment, so
-- `just test # listing` does not pass as a run and `# just test` is empty.
-- A "#" glued to a word (`foo#bar`) is not a comment opener.
local function strip_comment(segment)
  local cut = segment:find("%s#")
  if cut then
    return segment:sub(1, cut)
  end
  if segment:match("^%s*#") then
    return ""
  end
  return segment
end

-- Introspection flags that make a gate-shaped call prove nothing:
-- `just test --list` lists recipes instead of running them.
local INTROSPECTION_FLAGS = {
  ["--list"] = true,
  ["-l"] = true,
  ["--summary"] = true,
  ["--dump"] = true,
  ["--show"] = true,
  ["--evaluate"] = true,
  ["--groups"] = true,
  ["--list-submodules"] = true,
}

-- A segment starts with the gate command (after unwrapping) and is not a
-- printer call or an introspection listing.
local function segment_runs_gate(seg_text, gate_command)
  local plain = unquote(seg_text)
  plain = strip_comment(plain)
  local trimmed = unwrapped(plain)
  local first = trimmed:match("^%S+")
  if PRINTERS[first or ""] then
    return false
  end
  -- A shell interpreter running a quoted script: the script is the gate.
  -- Checked on the raw segment, before quote-stripping erased it.
  if first == "sh" or first == "bash" or first == "zsh" then
    local script = seg_text:match("%-%S*c%s+['\"](.-)['\"]")
    if script then
      return segment_runs_gate(script, gate_command)
    end
  end
  if trimmed:sub(1, #gate_command) ~= gate_command then
    return false
  end
  local boundary = trimmed:sub(#gate_command + 1, #gate_command + 1)
  if boundary ~= "" and boundary ~= " " and boundary ~= "\t" and boundary ~= ")" and boundary ~= ">" and boundary ~= "<" then
    return false
  end
  local rest = trimmed:sub(#gate_command + 1)
  -- A comment runs to end of line: `just test # --list` still ran.
  local comment_at = rest:find("%s#")
  if comment_at then
    rest = rest:sub(1, comment_at)
  end
  for flag in rest:gmatch("%S+") do
    local bare = flag:match("^([^=]+)")
    if INTROSPECTION_FLAGS[bare] then
      return false
    end
    if flag == "--" then
      break
    end
  end
  return true
end

-- A following command that overwrites the gate's exit status: `|| true`,
-- `| tee`, `; true`, `; exit 0`. A clean run joins this segment with `&&`,
-- a plain `;`/`\n` separator, or nothing (end of command) and the caller
-- checks the NEXT segment's head for the masking forms.
local function segment_masks(sep, next_text)
  if sep == "||" or sep == "|" then
    return true
  end
  if sep == ";" or sep == "\n" then
    local head = unwrapped(strip_comment(unquote(next_text or "")))
    local word = head:match("^%S+")
    if word == "true" or word == ":" then
      return true
    end
    if word == "exit" then
      local code = head:match("^exit%s+(%d+)")
      if code == nil or tonumber(code) == 0 then
        return true
      end
    end
  end
  return false
end

-- A bash call ran the gate command when some unquoted segment starts with
-- it (after env/wrapper prefixes), is not a printer call, carries no
-- introspection flag, and its exit status is not masked by what follows.
-- `just test && just lint` counts; `just test || true`, `just test | tee`,
-- `echo just test` and `echo "just test"` do not.
function M.is_gate_run(command, gate_command)
  if type(command) ~= "string" or command == "" then
    return false
  end
  if type(gate_command) ~= "string" or gate_command == "" then
    return false
  end
  local segs = segments(command)
  -- A trailing status-overwriting segment masks the run before it
  -- (`just test; exit 0`): fold it by checking each candidate against
  -- the segment that follows it.
  for idx, segment in ipairs(segs) do
    if segment_runs_gate(segment.text, gate_command) then
      local following = segs[idx + 1]
      if not segment_masks(segment.sep, following and following.text or nil) then
        return true
      end
    end
  end
  return false
end

-- Fold accented Latin-1 letters (UTF-8 two-byte sequences) to their base
-- letter, so "À" matches "à". Plain Lua's lower() leaves ÀÉ untouched.
local function fold_accents(s)
  return (s:gsub("[\194-\223][\128-\191]", function(seq)
    local code = (seq:byte(1) - 192) * 64 + (seq:byte(2) - 128)
    local bases = {
      [192] = "a", [193] = "a", [194] = "a", [195] = "a", [196] = "a", [197] = "a",
      [199] = "c", [200] = "e", [201] = "e", [202] = "e", [203] = "e",
      [204] = "i", [205] = "i", [206] = "i", [207] = "i", [209] = "n",
      [210] = "o", [211] = "o", [212] = "o", [213] = "o", [214] = "o",
      [217] = "u", [218] = "u", [219] = "u", [220] = "u", [221] = "y",
      [224] = "a", [225] = "a", [226] = "a", [227] = "a", [228] = "a", [229] = "a",
      [231] = "c", [232] = "e", [233] = "e", [234] = "e", [235] = "e",
      [236] = "i", [237] = "i", [238] = "i", [239] = "i", [241] = "n",
      [242] = "o", [243] = "o", [244] = "o", [245] = "o", [246] = "o",
      [249] = "u", [250] = "u", [251] = "u", [252] = "u", [253] = "y",
    }
    return bases[code] or seq
  end))
end

function M.has_abandon_phrase(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local lower = fold_accents(text:lower())
  for _, phrase in ipairs(M.ABANDON_PHRASES) do
    if lower:find(fold_accents(phrase), 1, true) then
      return phrase
    end
  end
  return nil
end

-- A continuation budget is a positive integer; anything else (nil, zero,
-- negative, float, non-numeric) falls back to the default. A zero budget
-- would stop the goal at the first unmet gate — never what a caller asked
-- for by passing 0.
function M.normalize_budget(value)
  local n = tonumber(value)
  if n == nil or n ~= n then
    return M.DEFAULT_MAX_CONTINUATIONS
  end
  n = math.floor(n)
  if n < 1 then
    return M.DEFAULT_MAX_CONTINUATIONS
  end
  return n
end

function M.new_state(objective, max_continuations)
  return {
    objective = objective,
    status = "active",
    continuations = 0,
    max_continuations = M.normalize_budget(max_continuations),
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
    last_text = st.last_text,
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
  if type(doc.last_text) == "string" and doc.last_text ~= "" then
    st.last_text = doc.last_text
  end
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
      -- Rename + close in the same write: same position and priority, new
      -- content, status advanced to completed. The proof follows the item
      -- (README promises renames keep proof); without this step the proof
      -- is orphaned and the closed todo reads as unevidenced.
      local prev = old[pos]
      if type(prev) == "table" and type(prev._goal_id) == "number" and not used[prev._goal_id]
        and prev.priority == item.priority and item.status == "completed"
        and (prev.status == "pending" or prev.status == "in_progress") then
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

-- Does this bash command write files? `sed -i`, `cat >`/`>>`, `tee`, a
-- heredoc-fed writer and the usual stream editors mutate the tree, so a
-- green gate run before them is stale. A redirect that only captures
-- output (`git diff > /tmp/d.log`) does not stale the gate, but a
-- redirect onto a source file does.
local EDIT_BASH_PATTERNS = {
  "%f[%w_%-%.]sed%s+%-%S*i",
  "%f[%w_%-%.]sed%s+%-%S*%s+%-[%w]*i",
  "%f[%w_%-%.]perl%s+%-%S*i",
  "%f[%w_%-%.]tee%s+[^|;&]*%.[%w]",
  "%f[%w_%-%.]dd%s+of=",
  "%f[%w_%-%.]cp%s+",
  "%f[%w_%-%.]mv%s+",
  "%f[%w_%-%.]install%s+",
  "%f[%w_%-%.]rsync%s+",
  "%f[%w_%-%.]patch%s+",
  "%f[%w_%-%.]git%s+apply",
  "%f[%w_%-%.]git%s+checkout%s+",
  "%f[%w_%-%.]touch%s+",
}

local function bash_edits(command)
  for _, pat in ipairs(EDIT_BASH_PATTERNS) do
    if command:find(pat) then
      return true
    end
  end
  -- Redirection onto a file: `cat > x.py`, `cmd > x.py`. A redirect to a
  -- log output file (under /tmp, or *.log/*.txt) also writes, but the
  -- gate reads sources; only a redirect whose target does not look like
  -- a mere log matters for freshness. Heredocs into a writer
  -- (`cat <<EOF > f`) are caught by the same pattern.
  for target in command:gmatch(">>?%s*([%w_%-%.%/%~%$%(%){}%[%]]+)") do
    if target ~= "/dev/null"
      and not target:match("^/dev/")
      and not target:match("^/tmp/")
      and not target:match("%.log$")
      and not target:match("%.txt$") then
      return true
    end
  end
  return false
end

local function command_mutates(command)
  if type(command) ~= "string" or command == "" then
    return false
  end
  -- Check the raw command first so script bodies inside quotes are seen;
  -- the unquoted form keeps a quoted heredoc body from matching.
  if bash_edits(command) and bash_edits(unquote(command)) then
    return true
  end
  -- `sh -c 'sed -i ...'` and subshells: recurse on the script body so an
  -- edit hidden behind an interpreter still stales the gate.
  for _, segment in ipairs(segments(command)) do
    local script = segment.text:match("%-%S*c%s+['\"](.-)['\"]")
    if script and bash_edits(script) then
      return true
    end
  end
  return false
end

-- Feed one finished tool call. `tool`/`input`/`is_error` mirror the host
-- ToolDone payload. Only calls that ran (duration present on the host side,
-- passed in as `ran`) move the clocks: a cancelled call proves nothing.
-- A successful edit-shaped call (edit tools, or a bash command that writes
-- files) advances last_edit_seq, so a green gate BEFORE it goes stale.
-- A `task` call whose prompt does not demand a review is still possible
-- sub-agent work: its completion also advances last_edit_seq, because a
-- sub-agent's own edits are invisible on this session (G6).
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
    if command_mutates(command) then
      st.last_edit_seq = st.seq
    end
  elseif tool == "task" then
    st.last_task_seq = st.seq
    local prompt = type(input) == "table" and type(input.prompt) == "string" and input.prompt or ""
    st._pending_review = {
      seq = st.seq,
      substantive = M.is_review_prompt(prompt),
    }
    if not st._pending_review.substantive then
      -- Non-review sub-agent work may have edited files invisibly; treat
      -- its completion as an edit for freshness purposes.
      st.last_edit_seq = st.seq
    end
  end
  if EDIT_TOOLS[tool] then
    st.last_edit_seq = st.seq
  end
end

-- Does a task prompt demand a GO/NO-GO review? Word-bounded, not
-- substring: "good" and "algorithm" contain "go" but demand no verdict
-- (G7). Requires a review-like verb/noun near a verdict demand, plus a
-- severity class or evidence requirement — the same shape the spec and
-- the continuation message ask for.
function M.is_review_prompt(prompt)
  if type(prompt) ~= "string" or #prompt < 80 then
    return false
  end
  local lower = prompt:lower()
  -- Pad so a word at the string edge still gets frontiers on both sides.
  local padded = " " .. lower .. " "
  local demands_review = padded:find("%f[%w]review%f[%W]") ~= nil
    or padded:find("%f[%w]revue%f[%W]") ~= nil
    or padded:find("%f[%w]go%f[%W]") ~= nil
    or padded:find("%f[%w]no%-go%f[%W]") ~= nil
  local demands_verdict = prompt:find("P0") ~= nil
    or padded:find("%f[%w]verdict%f[%W]") ~= nil
    or padded:find("%f[%w]evidence%f[%W]") ~= nil
    or padded:find("%f[%w]preuve%f[%W]") ~= nil
  return demands_review and demands_verdict or false
end

-- Parse a reviewer verdict from output text when the host provides it.
-- Line-based and last-match-wins: a reviewer quoting the prompt
-- ("Verdict: GO or Verdict: NO-GO") before giving its own decision must
-- be read by its decision line. A decision line is a line whose verdict
-- marker is the last verdict mention on that line, or a standalone
-- GO/NO-GO line. Returns true, false, or nil (no readable verdict).
function M.review_verdict(text)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local decision = nil
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local lower = line:lower()
    local trimmed = lower:match("^%s*(.-)%s*$")
    local standalone_go = trimmed == "go"
    local standalone_nogo = trimmed == "no-go"
    -- Only a decision-shaped line counts: a standalone GO/NO-GO, an
    -- explicit approval marker, or a `verdict:` label. Within such a
    -- line the LAST verdict mention wins, so a reviewer quoting the
    -- prompt's "Verdict: GO or Verdict: NO-GO" before deciding is read
    -- by its decision, not its first mention (G7).
    local candidates = {}
    if standalone_go then
      candidates[#candidates + 1] = { 1, true }
    elseif standalone_nogo then
      candidates[#candidates + 1] = { 1, false }
    else
      local p
      p = lower:find("<approved")
      if p then candidates[#candidates + 1] = { p, true } end
      p = lower:find("<disapproved")
      if p then candidates[#candidates + 1] = { p, false } end
      if lower:find("verdict%s*:") then
        -- Scan for GO / NO-GO words after the label with plain finds on
        -- a padded copy: "no-go" must not also register a "go" inside
        -- it, and the last mention on the line is the decision (G7).
        -- Scan the WHOLE line (label included): a second "verdict:"
        -- later on the line can flip the decision ("... Verdict: GO.
        -- My verdict: NO-GO"), and the last mention wins.
        local scan = " " .. lower .. " "
        local i = 1
        while i <= #scan do
          local pos, nogo_end = scan:find("no%-go", i, false)
          local pos2, go_end = scan:find("go", i, true)
          local next_pos, is_nogo
          if pos and (not pos2 or pos <= pos2) then
            next_pos, is_nogo = pos, true
          elseif pos2 then
            next_pos, is_nogo = pos2, false
          end
          if not next_pos then
            break
          end
          local before = scan:sub(next_pos - 1, next_pos - 1)
          local endpos = is_nogo and nogo_end or go_end
          local after_ch = scan:sub(endpos + 1, endpos + 1)
          local word_before_ok = before == " " or before == "\t" or before == "("
          local word_after_ok = after_ch == " " or after_ch == "\t" or after_ch == "." or after_ch == "," or after_ch == ")" or after_ch == ""
          -- A "go" inside "no-go" is consumed by the no-go match above,
          -- so this branch never sees it.
          if word_before_ok and word_after_ok then
            candidates[#candidates + 1] = { next_pos, not is_nogo }
          end
          i = endpos + 1
        end
      end
    end
    if #candidates > 0 then
      table.sort(candidates, function(a, b) return a[1] < b[1] end)
      decision = candidates[#candidates][2]
    end
  end
  return decision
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
  -- Proof only counts on a completed todo (G3): attaching proof to a
  -- still-open item would let the model manufacture "proof of work"
  -- without closing anything. Close the todo first, then attach.
  if item.status ~= "completed" then
    return false, "todo is not completed (status " .. tostring(item.status) .. "): close it before attaching evidence"
  end
  st.evidence_by_id = st.evidence_by_id or {}
  st.evidence_by_id[item._goal_id] = proof
  return true, nil
end

-- Keep the state's gate-clock command in step with the configured
-- option (G10): when the operator changes `gate_command` mid-goal, the
-- freshness clocks it produced are meaningless and reset, so the next
-- evaluation demands a fresh run of the new command instead of silently
-- never passing. Re-syncing the same command is a no-op.
function M.sync_gate_command(st, gate_command)
  local current = type(gate_command) == "string" and gate_command ~= "" and gate_command or nil
  if st._gate_command == current then
    return false
  end
  st._gate_command = current
  st.last_gate_ok_seq = nil
  st._last_bash = nil
  return true
end

-- Re-arm an existing goal from a second goal_set call (G4). Same
-- objective: keep todos, proofs and clocks; the requested budget ADDS to
-- the remaining budget instead of resetting the counter. Different
-- objective: refuse — replacing a goal requires an explicit clear by the
-- user (slash `/goal clear`), never a silent reset that discards
-- continuations already spent.
function M.restart_state(st, objective, requested_budget)
  local trimmed = type(objective) == "string" and objective:match("^%s*(.-)%s*$") or ""
  if st.objective ~= nil and trimmed ~= "" and trimmed ~= st.objective then
    return false,
      "a goal is already active for a different objective; clear it first (/goal clear) before starting another"
  end
  st.max_continuations = st.max_continuations + M.normalize_budget(requested_budget)
  if st.status == "blocked" or st.status == "paused" then
    st.status = "active"
  end
  M.reset_stall(st)
  return true, nil
end

-- Stall detection: a continuation that changed nothing the gates read
-- (no edit, no todo status, no proof, no gate or review run) and left the
-- same unmet reasons is the same step failing the same way. Spending the
-- rest of the budget on it repeats its cost, so after `limit` such
-- continuations in a row the goal stops as blocked. Reading files alone
-- is not progress here: a turn that only reads leaves every key equal.
M.DEFAULT_MAX_STALLED = 2

function M.normalize_stall_limit(value)
  local n = tonumber(value)
  if n == nil or n ~= n then
    return M.DEFAULT_MAX_STALLED
  end
  n = math.floor(n)
  if n < 0 then
    return M.DEFAULT_MAX_STALLED
  end
  return n
end

function M.progress_key(st, reasons)
  local parts = {}
  for _, reason in ipairs(reasons or {}) do
    parts[#parts + 1] = "r:" .. tostring(reason)
  end
  table.sort(parts)
  parts[#parts + 1] = "edit:" .. tostring(st.last_edit_seq)
  parts[#parts + 1] = "gate:" .. tostring(st.last_gate_ok_seq)
  parts[#parts + 1] = "review:" .. tostring(st.review_seq)
  for _, item in ipairs(st.todos or {}) do
    parts[#parts + 1] = "t:" .. tostring(item.content) .. "\0" .. tostring(item.status)
  end
  local proofs = {}
  for id, text in pairs(st.evidence_by_id or {}) do
    proofs[#proofs + 1] = "p:" .. tostring(id) .. "\0" .. tostring(text)
  end
  table.sort(proofs)
  for _, p in ipairs(proofs) do
    parts[#parts + 1] = p
  end
  return table.concat(parts, "\n")
end

-- Record one evaluation with unmet reasons. Returns true when the last
-- `limit` continuations changed nothing (limit 0 disables the check).
function M.note_stall(st, reasons, limit)
  limit = M.normalize_stall_limit(limit)
  local key = M.progress_key(st, reasons)
  if st._progress_key == key then
    st._stalled = (st._stalled or 0) + 1
  else
    st._stalled = 0
  end
  st._progress_key = key
  return limit > 0 and st._stalled >= limit
end

function M.reset_stall(st)
  st._progress_key = nil
  st._stalled = 0
end

-- Drop the finishing-turn text once a continuation has consumed it, so a
-- deferral phrase costs one continuation instead of sticking forever
-- (the same phrase would otherwise block every later TurnEnd).
function M.clear_last_text(st)
  st.last_text = nil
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

-- Proof of work for the no-gate path (G1/G3): without a gate command,
-- "todos closed" alone is the model's own say-so. Require at least one
-- completed todo carrying attached proof (by id, or a direct evidence
-- field when a build exposes one). A completed todo list where every
-- item is closed but none carries proof does not pass.
function M.has_proof_of_work(st)
  for _, item in ipairs(st.todos or {}) do
    if item.status == "completed" and M.todo_evidence(st, item) ~= nil then
      return true
    end
  end
  return false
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
  -- Without a gate command (and without a review requirement to lean
  -- on), proof of work must come from attached evidence on a completed
  -- todo: an unverified goal must not pass at the first TurnEnd just
  -- because no todo happens to be open (G1). With a gate configured the
  -- gate itself is the proof; with require_review the review is.
  local has_gate = cfg.gate_command ~= nil and cfg.gate_command ~= ""
  if not has_gate and not cfg.require_review and not M.has_proof_of_work(st) then
    reasons[#reasons + 1] =
      "no_evidence_of_work: no gate command is configured, so completion needs at least one completed todo with attached evidence (goal_update action=evidence)"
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
