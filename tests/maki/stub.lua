-- Minimal maki host stub so plugin/goal.lua can load under plain Lua.
-- Captures registered tools/autocmds and keeps files in memory.
local M = {}

local files = {}
local tools = {}
local autocmds = {}
local flashes = {}
local notifies = {}
local current_session = "s1"

local function json_encode(v)
  if type(v) == "string" then
    return string.format("%q", v)
  elseif type(v) == "number" or type(v) == "boolean" then
    return tostring(v)
  elseif type(v) == "table" then
    local parts, is_array = {}, true
    for k in pairs(v) do
      if type(k) ~= "number" then
        is_array = false
        break
      end
    end
    if is_array then
      for i, item in ipairs(v) do
        parts[#parts + 1] = json_encode(item)
      end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    for k, val in pairs(v) do
      parts[#parts + 1] = string.format("%q:%s", tostring(k), json_encode(val))
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

local function json_decode(s)
  -- Tiny recursive-descent JSON parser (objects, arrays, strings, numbers).
  local pos, len = 1, #s
  local function skip()
    while pos <= len and s:sub(pos, pos):match("%s") do
      pos = pos + 1
    end
  end
  local parse
  local function parse_string()
    pos = pos + 1
    local out = {}
    while pos <= len do
      local c = s:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        local n = s:sub(pos + 1, pos + 1)
        local map = { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
        if n == "u" then
          out[#out + 1] = "?"
          pos = pos + 6
        else
          out[#out + 1] = map[n] or n
          pos = pos + 2
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    error("unterminated string")
  end
  local function parse_value()
    skip()
    local c = s:sub(pos, pos)
    if c == '"' then
      return parse_string()
    elseif c == "{" then
      pos = pos + 1
      local t = {}
      skip()
      if s:sub(pos, pos) == "}" then
        pos = pos + 1
        return t
      end
      while true do
        skip()
        local k = parse_string()
        skip()
        pos = pos + 1 -- ':'
        t[k] = parse_value()
        skip()
        local sep = s:sub(pos, pos)
        pos = pos + 1
        if sep == "}" then
          return t
        end
      end
    elseif c == "[" then
      pos = pos + 1
      local t = {}
      skip()
      if s:sub(pos, pos) == "]" then
        pos = pos + 1
        return t
      end
      while true do
        t[#t + 1] = parse_value()
        skip()
        local sep = s:sub(pos, pos)
        pos = pos + 1
        if sep == "]" then
          return t
        end
      end
    elseif s:sub(pos, pos + 3) == "null" then
      pos = pos + 4
      return nil
    elseif s:sub(pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    elseif s:sub(pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    else
      local num = s:match("^-?%d+[%d%.eE%+%-]*", pos)
      pos = pos + #num
      return tonumber(num)
    end
  end
  parse = parse_value
  local ok, result = pcall(parse)
  if not ok then
    return nil, tostring(result)
  end
  return result
end

local opts_store = { max_continuations = 10, gate_command = nil, require_review = false, require_evidence = false }

maki = {
  api = {
    register_options = function(spec)
      local o = {}
      setmetatable(o, {
        __index = function(_, k)
          local v = opts_store[k]
          if v == nil and spec[k] then
            v = spec[k].default
          end
          return v
        end,
        __newindex = function(_, k, v)
          opts_store[k] = v
        end,
      })
      return o
    end,
    register_command = function(_) end,
    register_tool = function(t)
      tools[t.name] = t
    end,
    register_prompt_hint = function(_) end,
    create_autocmd = function(events, spec)
      if type(events) == "string" then
        events = { events }
      end
      for _, e in ipairs(events) do
        autocmds[e] = spec.callback
      end
    end,
  },
  session = {
    current = function()
      return current_session
    end,
    data_dir = function(o)
      return "/data/" .. (o and o.session or "?")
    end,
    notify = function(msg, o)
      notifies[#notifies + 1] = { msg = msg, opts = o }
    end,
  },
  fs = {
    joinpath = function(a, b)
      return a .. "/" .. b
    end,
    dirname = function(p)
      return p:match("^(.*)/[^/]*$")
    end,
    mkdir = function(_)
      return true
    end,
    read = function(p)
      return files[p]
    end,
    atomic_write = function(p, content)
      files[p] = content
      return true
    end,
    rm = function(p, _)
      files[p] = nil
      return true
    end,
  },
  json = {
    encode = function(v)
      return json_encode(v)
    end,
    decode = function(s, _)
      local r, err = json_decode(s)
      if r == nil then
        return nil, err or "decode error"
      end
      return r
    end,
  },
  ui = {
    flash = function(msg)
      flashes[#flashes + 1] = msg
    end,
    set_status_hint = function(_, _) end,
  },
  log = { warn = function(_) end },
  async = {
    run = function(fn)
      fn()
    end,
  },
}

function M.tools()
  return tools
end
function M.autocmds()
  return autocmds
end
function M.flashes()
  return flashes
end
function M.notifies()
  return notifies
end
function M.files()
  return files
end
function M.set_opts(k, v)
  opts_store[k] = v
end
function M.reset()
  for k in pairs(files) do
    files[k] = nil
  end
  for k in pairs(flashes) do
    flashes[k] = nil
  end
  for k in pairs(notifies) do
    notifies[k] = nil
  end
  for k in pairs(opts_store) do
    opts_store[k] = nil
  end
  opts_store.max_continuations = 10
  opts_store.require_review = false
  opts_store.require_evidence = false
end

return M
