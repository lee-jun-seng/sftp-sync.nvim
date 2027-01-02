-- Matching for the "ignore" list, with the usual .gitignore rules.
local M = {}

local function glob_to_pattern(glob)
  local out, i = {}, 1
  while i <= #glob do
    local c = glob:sub(i, i)
    if glob:sub(i, i + 2) == "**/" then
      out[#out + 1] = "\1" -- any number of folders, also none
      i = i + 2
    elseif glob:sub(i, i + 1) == "**" then
      out[#out + 1] = ".*"
      i = i + 1
    elseif c == "*" then
      out[#out + 1] = "[^/]*"
    elseif c == "?" then
      out[#out + 1] = "[^/]"
    elseif c == "[" and glob:find("]", i + 2, true) then
      local stop = glob:find("]", i + 2, true)
      local set = glob:sub(i + 1, stop - 1):gsub("^!", "^"):gsub("%%", "%%%%")
      out[#out + 1] = "[" .. set .. "]"
      i = stop
    elseif c == "\\" and i < #glob then
      i = i + 1
      out[#out + 1] = vim.pesc(glob:sub(i, i))
    else
      out[#out + 1] = vim.pesc(c)
    end
    i = i + 1
  end
  return table.concat(out)
end

-- Lua patterns have no optional groups, so "**/" is tried both ways.
local function matches(str, pattern)
  local at = pattern:find("\1", 1, true)
  if not at then return str:find("^" .. pattern .. "$") ~= nil end
  local before, after = pattern:sub(1, at - 1), pattern:sub(at + 1)
  return matches(str, before .. after) or matches(str, before .. ".*/" .. after)
end

function M.compile(patterns)
  local rules = {}
  for _, line in ipairs(patterns) do
    local negated = vim.startswith(line, "!")
    local glob = negated and line:sub(2) or line
    glob = glob:gsub("^%./", "/")
    local dir_only = glob:sub(-1) == "/"
    if dir_only then glob = glob:sub(1, -2) end
    local anchored = glob:find("/", 1, true) ~= nil
    glob = glob:gsub("^/", "")
    if glob ~= "" and not vim.startswith(line, "#") then
      rules[#rules + 1] = {
        negated = negated, dir_only = dir_only, anchored = anchored, pattern = glob_to_pattern(glob),
      }
    end
  end

  local function decide(path, is_dir)
    local ignored = false
    for _, rule in ipairs(rules) do
      if (is_dir or not rule.dir_only)
        and matches(rule.anchored and path or vim.fs.basename(path), rule.pattern) then
        ignored = not rule.negated
      end
    end
    return ignored
  end

  --- path is relative to the project folder. is_dir: the path itself is a folder.
  return function(path, is_dir)
    local start = 1
    while true do
      local slash = path:find("/", start, true)
      if not slash then return decide(path, is_dir or false) end
      if decide(path:sub(1, slash - 1), true) then return true end -- an ignored folder hides everything in it
      start = slash + 1
    end
  end
end

return M
