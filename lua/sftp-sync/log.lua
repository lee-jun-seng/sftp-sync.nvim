-- One line for each file that was pushed or pulled. One file, which trims itself.
local state = require("sftp-sync.state")
local util = require("sftp-sync.util")
local M = {}

M.max_bytes = 1024 * 1024
M.keep_lines = 100

local warned = false

function M.path()
  return vim.fs.joinpath(state.dir(), "sftp-sync.log")
end

-- Error texts from ssh can name the server. The log must not.
local function without_private(project, text)
  for _, private in ipairs({ { project.key, "<key>" }, { project.host, "<host>" }, { project.username, "<user>" } }) do
    if private[1] then
      text = text:gsub("%f[%w_]" .. vim.pesc(private[1]) .. "%f[^%w_]", private[2])
      if private[2] == "<key>" then text = text:gsub(vim.pesc(private[1]), private[2]) end
    end
  end
  return (text:gsub("%s+", " "))
end

local function trim(path)
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.size < M.max_bytes then return end
  local lines = vim.split(util.read(path) or "", "\n", { plain = true, trimempty = true })
  util.write_private(path, table.concat(vim.list_slice(lines, math.max(#lines - M.keep_lines + 1, 1)), "\n") .. "\n")
end

--- what: "PUSH" or "PULL". source: "write", "key" or "compare". err: nil when it worked.
function M.add(project, what, source, rel, err)
  local line = ("%s  %s  %-6s  %-7s  %s%s\n"):format(os.date("%Y-%m-%d %H:%M:%S"), what, err and "failed" or "ok", source,
    vim.fn.fnamemodify(vim.fs.joinpath(project.root, rel), ":~"), err and "  " .. without_private(project, err) or "")
  local ok, problem = pcall(function()
    local path = M.path()
    vim.fn.mkdir(vim.fs.dirname(path), "p", 448) -- 0700
    trim(path)
    local fd = assert(vim.uv.fs_open(path, "a", 384)) -- 0600
    local written, write_err = vim.uv.fs_write(fd, line)
    vim.uv.fs_close(fd)
    assert(written == #line, write_err or "disk full?")
  end)
  if not ok and not warned then
    warned = true
    util.notify("The log cannot be written: " .. tostring(problem), vim.log.levels.WARN)
  end
end

return M
