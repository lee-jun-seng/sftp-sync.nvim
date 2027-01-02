-- Push and pull. Functions that talk to the server run inside async.run.
local async = require("sftp-sync.async")
local log = require("sftp-sync.log")
local transport = require("sftp-sync.transport")
local util = require("sftp-sync.util")
local M = {}

local CHUNK = 20

-- One job at a time for each project, so that two pushes of the same file never mix.
local locks = {}

function M.with_lock(project, fn)
  local lock = locks[project.id] or { waiting = {} }
  locks[project.id] = lock
  if lock.busy then
    async.await(function(resume) table.insert(lock.waiting, resume) end)
  end
  lock.busy = true
  -- pcall works across a coroutine yield in LuaJIT
  local ok, result = pcall(fn)
  local next_job = table.remove(lock.waiting, 1)
  if next_job then
    vim.schedule(next_job) -- stays busy: the lock passes straight to the next job
  else
    lock.busy = false
  end
  if not ok then error(result, 0) end
  return result
end

function M.idle()
  for _, lock in pairs(locks) do
    if lock.busy then return false end
  end
  return true
end

--- { data, mode }, { absent = true } or { special = "why it cannot be synced" }
function M.local_file(project, rel)
  local path = vim.fs.joinpath(project.root, rel)
  local stat = vim.uv.fs_lstat(path)
  if not stat then return { absent = true, path = path } end
  if stat.type ~= "file" then return { special = stat.type, path = path } end
  -- a linked folder could lead outside the project
  if util.realpath(path) ~= path then return { special = "link", path = path } end
  local data = util.read(path)
  if not data then return { special = "unreadable", path = path } end
  return { data = data, mode = bit.band(stat.mode, 511), path = path }
end

--- Send the local files as they are on disk now, over whatever is on the remote. Returns rel -> error text.
function M.push(project, rels, source, on_progress)
  local errors, broken = {}, nil
  for first = 1, #rels, CHUNK do
    local items = {}
    for i = first, math.min(first + CHUNK - 1, #rels) do
      local rel = rels[i]
      local mine = M.local_file(project, rel)
      if mine.data then
        items[#items + 1] = { rel = rel, data = mine.data, mode = mine.mode }
      else
        errors[rel] = mine.absent and "the local file is gone" or "not a normal file (" .. mine.special .. ")"
      end
    end
    if not broken then
      local ok, result = pcall(transport.put, project, items)
      if ok then
        for rel, err in pairs(result) do errors[rel] = err end
      else
        broken = util.message_of(result) -- no connection: do not try again for every group
      end
    end
    for _, item in ipairs(items) do errors[item.rel] = errors[item.rel] or broken end
    for i = first, math.min(first + CHUNK - 1, #rels) do log.add(project, "PUSH", source, rels[i], errors[rels[i]]) end
    if on_progress then on_progress(math.min(first + CHUNK - 1, #rels), #rels) end
  end
  return errors
end

--- Write the remote copy over the local file. Returns an error text, or nil.
function M.pull(project, rel, data, source)
  local ok, err = pcall(function()
    local mine = M.local_file(project, rel)
    if mine.special then error({ message = "not a normal file (" .. mine.special .. ")" }, 0) end
    if not util.inside(util.realpath(vim.fs.dirname(mine.path)), project.root) then
      error({ message = "leads outside the project" }, 0)
    end
    util.write_file(mine.path, data)
  end)
  err = not ok and util.message_of(err) or nil
  log.add(project, "PULL", source, rel, err)
  return err
end

return M
