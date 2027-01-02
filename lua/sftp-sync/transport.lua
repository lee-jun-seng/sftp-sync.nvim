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

-- "ls" must print accented names as they are, while error texts stay in English.
local LOCALE = { LC_ALL = "", LANG = "C", LC_MESSAGES = "C", LC_CTYPE = vim.fn.has("mac") == 1 and "UTF-8" or "C.UTF-8" }

--- Run steps, each a list of sftp commands. Returns the error text of each step, or nil for no error, and the
--- output lines of each step. Raises when the connection or the project's remote folder does not work.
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
    env = vim.tbl_extend("force", LOCALE, { SHELL = "/bin/sh" }), -- sftp starts $SHELL for each marker
    timeout = (timeout or M.options.timeout) * 1000,
  })
  local stderr = "\n" .. (result.stderr or "")
  local errors, output = {}, {}
  for i = 1, #steps do
    local _, from = stderr:find(("\n@@%d\n"):format(i), 1, true)
    local to = from and stderr:find(("\n@@%d\n"):format(i + 1), from, true)
    if not to then error({ message = explain(project, result) }, 0) end
    errors[i] = failure_of(stderr:sub(from + 1, to))
    output[i] = {}
  end
  if result.code ~= 0 then error({ message = explain(project, result) }, 0) end

  -- sftp repeats each command in its output, so the same markers also separate the output
  local step = 0
  for line in vim.gsplit(result.stdout or "", "\n", { plain = true }) do
    local marker = line:match("^sftp> !echo @@(%d+) >&2$")
    if marker then
      step = tonumber(marker)
    elseif output[step] and not vim.startswith(line, "sftp> ") then
      table.insert(output[step], line)
    end
  end
  return errors, output
end

local function temp_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p", 448)
  return dir
end

local function is_missing(err)
  return err:find("not found", 1, true) or err:find("No such file", 1, true)
end

--- Copy remote files into dir, a private local folder.
--- Returns rel -> { path = ... }, { absent = true } or { error = ... }.
function M.download(project, rels, dir)
  local out, steps = {}, {}
  if #rels == 0 then return out end
  local part = vim.fs.joinpath(dir, tostring(vim.uv.hrtime()))
  vim.fn.mkdir(part, "p", 448)
  for i, rel in ipairs(rels) do
    steps[i] = { ("get %s %s"):format(remote_path(project, rel), quote(part .. "/" .. i)) }
  end
  local errors = batch(project, steps)
  for i, rel in ipairs(rels) do
    local path = part .. "/" .. i
    if errors[i] then
      out[rel] = is_missing(errors[i]) and { absent = true } or { error = errors[i] }
    else
      out[rel] = vim.uv.fs_stat(path) and { path = path } or { error = "the server sent nothing" }
    end
  end
  return out
end

--- Read one remote file. Returns { data = ... }, { absent = true } or { error = ... }.
function M.fetch(project, rel)
  local dir = temp_dir()
  local ok, result = pcall(M.download, project, { rel }, dir)
  local copy = ok and result[rel]
  if copy and copy.path then
    local data = util.read(copy.path)
    copy = data and { data = data } or { error = "the remote copy cannot be read" }
  end
  vim.fn.delete(dir, "rf")
  if not ok then error(result, 0) end
  return copy
end

-- One line of "ls -lan": permissions, links, user, group, size, date (3 parts), name.
local function parse_entry(line)
  return line:match("^(%S)%S*%s+%S+%s+%S+%s+%S+%s+%d+%s+%S+%s+%d+%s+[%d:]+ (.+)$")
end

--- List the files in a remote folder and its subfolders, without the ignored ones.
--- Returns { absent = true }, { file = true } when rel is a file, or { files = { rel... }, problems = { text... } }.
function M.list(project, top)
  local files, problems, level = {}, {}, { top }
  while #level > 0 do
    local next_level = {}
    for first = 1, #level, 50 do
      local dirs = vim.list_slice(level, first, first + 49)
      local errors, output = batch(project, vim.tbl_map(function(rel)
        return { "ls -lan " .. remote_path(project, rel) }
      end, dirs), 900)
      for i, rel in ipairs(dirs) do
        if errors[i] then
          if rel == top then
            if is_missing(errors[i]) then return { absent = true } end
            error({ message = errors[i] }, 0)
          end
          problems[#problems + 1] = rel .. ": " .. errors[i]
        end
        local prefix = (rel == "" and project.remote or project.remote .. "/" .. rel) .. "/"
        local is_folder = false
        for _, line in ipairs(output[i]) do
          local kind, path = parse_entry(line)
          local name = path and vim.startswith(path, prefix) and path:sub(#prefix + 1)
          if name == "." then is_folder = true end
          if name and name ~= "" and name ~= "." and name ~= ".." and not name:find("[/%c]") then
            local child = rel == "" and name or rel .. "/" .. name
            if not project.is_ignored(child, kind == "d") then
              if kind == "d" then
                next_level[#next_level + 1] = child
              elseif kind == "-" or kind == "l" then
                files[#files + 1] = child
              end
            end
          end
        end
        if rel == top and not is_folder and not errors[i] then return { file = true } end
      end
    end
    level = next_level
  end
  return { files = files, problems = problems }
end

--- items: { rel, data, mode }. Overwrites without a check. Returns rel -> error text.
function M.put(project, items)
  local out = {}
  if #items == 0 then return out end
  local dir, sources = temp_dir(), {}
  for i, item in ipairs(items) do
    sources[i] = dir .. "/" .. i
    util.write_private(sources[i], item.data)
    vim.uv.fs_chmod(sources[i], item.mode) -- a new remote file gets the same permissions
  end
  local function put(i) return { ("put %s %s"):format(quote(sources[i]), remote_path(project, items[i].rel)) } end

  local ok, err = pcall(function()
    local steps, retry = {}, {}
    for i in ipairs(items) do steps[i] = put(i) end
    local errors = batch(project, steps)
    for i, item in ipairs(items) do
      out[item.rel] = errors[i]
      if errors[i] and is_missing(errors[i]) and item.rel:find("/", 1, true) then retry[#retry + 1] = i end
    end
    if #retry == 0 then return end

    -- the folder does not exist there yet
    local folders, made = {}, {}
    steps = { folders } -- a step of its own, to ignore "already exists" errors
    for _, i in ipairs(retry) do
      local parent = ""
      for part in (vim.fs.dirname(items[i].rel) .. "/"):gmatch("([^/]+)/") do
        parent = parent == "" and part or parent .. "/" .. part
        if not made[parent] then
          made[parent] = true
          folders[#folders + 1] = "mkdir " .. remote_path(project, parent)
        end
      end
      steps[#steps + 1] = put(i)
    end
    errors = batch(project, steps)
    for n, i in ipairs(retry) do out[items[i].rel] = errors[n + 1] end
  end)
  vim.fn.delete(dir, "rf")
  if not ok then error(err, 0) end
  return out
end

return M
