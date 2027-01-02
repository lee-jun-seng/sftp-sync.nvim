-- Remembers which projects the user approved. Nothing about single files is stored.
local util = require("sftp-sync.util")
local M = {}

function M.dir()
  return vim.fs.joinpath(vim.fn.stdpath("state"), "sftp-sync")
end

local function read_json(path)
  local text = util.read(path)
  local ok, value = pcall(vim.json.decode, text or "")
  return ok and type(value) == "table" and value or nil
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
