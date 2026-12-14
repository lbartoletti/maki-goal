-- Plain-Lua stand-in for the host's maki.test_helpers (Luau-typed there).
-- Used when tests/spec.lua runs under plain lua from the repository root;
-- inside maki the real harness module is on the path instead.
local failures = {}
local cases = 0

local M = {}

function M.case(name, fn)
  cases = cases + 1
  local ok, err = pcall(fn)
  if not ok then
    failures[#failures + 1] = name .. ": " .. tostring(err)
  end
end

function M.eq(actual, expected, msg)
  if actual ~= expected then
    error((msg or "") .. "\nexpected: " .. tostring(expected) .. "\n  actual: " .. tostring(actual), 2)
  end
end

function M.has(s, substr, msg)
  if type(s) ~= "string" or not s:find(substr, 1, true) then
    error((msg or "") .. "\nexpected to contain: " .. tostring(substr) .. "\n  actual: " .. tostring(s), 2)
  end
end

function M.report()
  if #failures > 0 then
    io.stderr:write(#failures .. " of " .. cases .. " case(s) failed:\n\n" .. table.concat(failures, "\n\n") .. "\n")
    os.exit(1)
  end
  print("spec: " .. cases .. " cases, 0 failures")
end

return M
