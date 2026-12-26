-- Talks to the server with the sftp command that comes with OpenSSH.
-- Every function here must run inside async.run.
local async = require("sftp-sync.async")
local util = require("sftp-sync.util")
local M = {}

M.options = { ssh_options = {}, connect_timeout = 10, timeout = 120 }

-- sftp treats *, ? and [ as plain characters inside double quotes.
local function quote(path)
  return '"' .. path:gsub('[\\"]', "\\%0") .. '"'
end

local function remote_path(project, rel)
  return quote(rel and rel ~= "" and project.remote .. "/" .. rel or project.remote)
end

local function control_path()
  local dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "sftp-sync")
  if #dir + 1 + 40 + 18 > 103 or dir:find("[%%%s]") then return nil end -- the system limit for socket names
  vim.fn.mkdir(dir, "p", 448)
  return dir .. "/%C"
end

function M.command(project)
  local cmd = {
    "sftp", "-b", "-",
    "-oBatchMode=yes",
    "-oConnectTimeout=" .. M.options.connect_timeout,
    "-oServerAliveInterval=10", "-oServerAliveCountMax=3",
  }
  local socket = control_path()
  if socket then
    -- keep the connection open for a minute, so that the next save is fast
    vim.list_extend(cmd, { "-oControlMaster=auto", "-oControlPath=" .. socket, "-oControlPersist=60" })
  end
  for _, option in ipairs(M.options.ssh_options) do cmd[#cmd + 1] = "-o" .. option end
  if project.port then vim.list_extend(cmd, { "-P", tostring(project.port) }) end
  if project.key then vim.list_extend(cmd, { "-i", project.key }) end
  cmd[#cmd + 1] = "--"
  local host = project.host:find(":", 1, true) and "[" .. project.host .. "]" or project.host
  cmd[#cmd + 1] = (project.username and project.username .. "@" or "") .. host
  return cmd
end

local function explain(project, result)
  local text = vim.trim((result.stderr or ""):gsub("@@%d+\n?", ""))
  if result.code == 124 then return "the server took too long to answer" end
  if result.code == 127 then return "the sftp command was not found" end
  if text:find("Host key verification failed", 1, true) then
    return ("the server's identity is unknown or has changed. Check it by connecting once in a terminal: ssh %s%s%s"):format(
      project.port and "-p " .. project.port .. " " or "",
      project.username and project.username .. "@" or "", project.host)
  end
  if text:find("Permission denied (", 1, true) then
    return "the server refused the login. Check the key, or add it to ssh-agent if it has a passphrase"
      .. (project.has_password and '. "password" in sftp.json is not supported' or "")
  end
  return text ~= "" and text or ("sftp stopped with code %d"):format(result.code)
end

local function failure_of(text)
  text = vim.trim(text)
  return text ~= "" and text or nil
end

--- Run steps, each a list of sftp commands. Returns the error text of each step, or nil for no error.
--- Raises when the connection or the project's remote folder does not work.
local function batch(project, steps, timeout)
  local lines = { "cd " .. remote_path(project) } -- without "-": stop here if the folder is missing
  for i, step in ipairs(steps) do
    lines[#lines + 1] = ("!echo @@%d >&2"):format(i) -- separates the error texts
    for _, line in ipairs(step) do lines[#lines + 1] = "-" .. line end
  end
  lines[#lines + 1] = ("!echo @@%d >&2"):format(#steps + 1)

  local result = async.system(M.command(project), {
    stdin = table.concat(lines, "\n") .. "\n",
    text = true,
    env = { LC_ALL = "C", SHELL = "/bin/sh" }, -- sftp starts $SHELL for each marker
    timeout = (timeout or M.options.timeout) * 1000,
  })
  local stderr = "\n" .. (result.stderr or "")
  local errors = {}
  for i = 1, #steps do
    local _, from = stderr:find(("\n@@%d\n"):format(i), 1, true)
    local to = from and stderr:find(("\n@@%d\n"):format(i + 1), from, true)
    if not to then error({ message = explain(project, result) }, 0) end
    errors[i] = failure_of(stderr:sub(from + 1, to))
  end
  if result.code ~= 0 then error({ message = explain(project, result) }, 0) end
  return errors
end
M._batch = batch

local function temp_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p", 448)
  return dir
end

local function is_missing(err)
  return err:find("not found", 1, true) or err:find("No such file", 1, true)
end

--- Read the server's copies. Returns rel -> { data = ... }, { absent = true } or { error = ... }.
function M.fetch(project, rels)
  local out = {}
  if #rels == 0 then return out end
  local dir, steps = temp_dir(), {}
  for i, rel in ipairs(rels) do
    steps[i] = { ("get %s %s"):format(remote_path(project, rel), quote(dir .. "/" .. i)) }
  end
  local ok, errors = pcall(batch, project, steps)
  if ok then
    for i, rel in ipairs(rels) do
      if errors[i] then
        out[rel] = is_missing(errors[i]) and { absent = true } or { error = errors[i] }
      else
        local data = util.read(dir .. "/" .. i)
        out[rel] = data and { data = data } or { error = "the server sent nothing" }
      end
    end
  end
  vim.fn.delete(dir, "rf")
  if not ok then error(errors, 0) end
  return out
end

--- items: { rel, data, mode, is_new }. Returns rel -> error text.
function M.put(project, items)
  local out = {}
  if #items == 0 then return out end
  local dir, steps = temp_dir(), {}
  for i, item in ipairs(items) do
    local source, step = dir .. "/" .. i, {}
    util.write_private(source, item.data)
    vim.uv.fs_chmod(source, item.mode) -- a new file on the server gets the same permissions
    if item.is_new then
      local parent = ""
      for part in (vim.fs.dirname(item.rel) .. "/"):gmatch("([^/]+)/") do
        if part ~= "." then
          parent = parent == "" and part or parent .. "/" .. part
          step[#step + 1] = "mkdir " .. remote_path(project, parent)
        end
      end
    end
    -- the last marker keeps mkdir's "already exists" errors out of the result
    steps[#steps + 1] = step
    steps[#steps + 1] = { ("put %s %s"):format(quote(source), remote_path(project, item.rel)) }
  end
  local ok, errors = pcall(batch, project, steps)
  vim.fn.delete(dir, "rf")
  if not ok then error(errors, 0) end
  for i, item in ipairs(items) do out[item.rel] = errors[i * 2] end
  return out
end

--- Returns rel -> error text.
function M.remove(project, rels)
  local out, steps = {}, {}
  if #rels == 0 then return out end
  for i, rel in ipairs(rels) do steps[i] = { "rm " .. remote_path(project, rel) } end
  local errors = batch(project, steps)
  for i, rel in ipairs(rels) do out[rel] = errors[i] end
  return out
end

--- Copy a whole folder from the server. Returns the local copy and an error text for files that failed.
function M.fetch_tree(project, rel)
  local dir = temp_dir()
  local ok, errors = pcall(batch, project, {
    { ("get -r %s %s"):format(remote_path(project, rel), quote(dir .. "/tree")) },
  }, 900)
  if not ok or vim.fn.isdirectory(dir .. "/tree") == 0 then
    vim.fn.delete(dir, "rf")
    if not ok then error(errors, 0) end
    local missing = errors[1] and is_missing(errors[1])
    error({ message = missing and "this folder does not exist on the server" or errors[1] or "not a folder" }, 0)
  end
  return dir, errors[1]
end

return M
