-- Remembers what each file looked like on the server at the last sync.
-- One small file per entry, so that several Neovims can work at the same time.
local util = require("sftp-sync.util")
local M = {}

function M.dir()
  return vim.fs.joinpath(vim.fn.stdpath("state"), "sftp-sync")
end

local function entry_path(project, rel)
  return vim.fs.joinpath(M.dir(), "projects", project.id, util.hash(rel) .. ".json")
end

local function read_json(path)
  local text = util.read(path)
  local ok, value = pcall(vim.json.decode, text or "")
  return ok and type(value) == "table" and value or nil
end

--- { rel, hash } or nil
function M.get(project, rel)
  local entry = read_json(entry_path(project, rel))
  return entry and entry.rel == rel and entry or nil
end

function M.set(project, rel, hash)
  util.write_private(entry_path(project, rel), vim.json.encode({ rel = rel, hash = hash }))
end

function M.forget(project, rel)
  vim.uv.fs_unlink(entry_path(project, rel))
end

function M.all(project)
  local dir, entries = vim.fs.joinpath(M.dir(), "projects", project.id), {}
  for name in vim.fs.dir(dir) do
    local entry = name:match("%.json$") and read_json(vim.fs.joinpath(dir, name))
    if entry and entry.rel and entry.hash then entries[entry.rel] = entry end
  end
  return entries
end

-- An upload that breaks off can leave the first part of our own file on the server.
-- Keep a copy until the upload is complete, to recognise that part later.
function M.start_upload(project, rel, data)
  util.write_private(entry_path(project, rel) .. ".sending", data)
end

function M.finish_upload(project, rel)
  vim.uv.fs_unlink(entry_path(project, rel) .. ".sending")
end

function M.is_own_partial_upload(project, rel, remote)
  local sent = util.read(entry_path(project, rel) .. ".sending")
  return sent ~= nil and sent:sub(1, #remote) == remote
end

--- Keep a copy of something that is about to be replaced. Returns its path.
function M.backup(project, rel, side, data)
  local name = ("%s.%s.%s"):format(os.date("%Y%m%d-%H%M%S"), side, rel:gsub("[^%w._-]", "_"):sub(-120))
  local path = vim.fs.joinpath(M.dir(), "backups", project.id:sub(1, 12), name)
  local n = 1
  while vim.uv.fs_stat(path) do
    n = n + 1
    path = vim.fs.joinpath(vim.fs.dirname(path), n .. "." .. name)
  end
  util.write_private(path, data)
  return path
end

local function trust_path(project)
  return vim.fs.joinpath(M.dir(), "trust", util.hash(project.config_dir) .. ".json")
end

--- "yes", "no" or nil. An answer counts only for the exact sftp.json it was given for.
function M.trust(project)
  local entry = read_json(trust_path(project))
  return entry and entry.config == project.config_hash and entry.answer or nil
end

function M.set_trust(project, answer)
  if answer then
    util.write_private(trust_path(project), vim.json.encode({ config = project.config_hash, answer = answer }))
  else
    vim.uv.fs_unlink(trust_path(project))
  end
end

return M
