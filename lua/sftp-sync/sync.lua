-- The rules that protect other people's work. Every function that talks to the server runs inside async.run.
local async = require("sftp-sync.async")
local git = require("sftp-sync.git")
local state = require("sftp-sync.state")
local transport = require("sftp-sync.transport")
local util = require("sftp-sync.util")
local M = {}

local CHUNK = 20

-- One job at a time for each project, so that two checks never mix.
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

--- Compare the server's copy with what we know.
--- "same", "free" (nothing there), "known" (safe to replace), "changed" or "deleted" (somebody else did that).
function M.judge(project, rel, remote, mine)
  local entry = state.get(project, rel)
  if remote.absent then
    return entry and "deleted" or "free"
  end
  if mine and remote.data == mine then return "same" end
  if entry and entry.hash == util.hash(remote.data) then return "known" end
  if state.is_own_partial_upload(project, rel, remote.data) then return "known" end
  if git.was_committed(project, rel, remote.data) then return "known" end
  return "changed"
end

local function must_match(expected, remote)
  if expected.absent then return remote.absent == true end
  return remote.data ~= nil and util.hash(remote.data) == expected.hash
end

--- jobs: { rel, delete = bool, expected = { hash | absent } or nil }
--- "expected" is the server's copy that the user saw and agreed to replace.
--- Returns rel -> { status, error, remote }. status: uploaded, deleted, same, changed, gone, skipped, error
function M.send(project, jobs, on_progress)
  local results = {}
  for first = 1, #jobs, CHUNK do
    local chunk, rels = {}, {}
    for i = first, math.min(first + CHUNK - 1, #jobs) do
      chunk[#chunk + 1] = jobs[i]
      rels[#rels + 1] = jobs[i].rel
    end
    local remotes = transport.fetch(project, rels)
    local puts, removes = {}, {}
    for _, job in ipairs(chunk) do
      local rel, remote, mine = job.rel, remotes[job.rel], M.local_file(project, job.rel)
      local result = { remote = remote }
      results[rel] = result
      if remote.error then
        result.status, result.error = "error", remote.error
      elseif mine.special then
        result.status, result.error = "skipped", "not a normal file (" .. mine.special .. ")"
      elseif job.delete and not mine.absent then
        result.status, result.error = "skipped", "the file is back on this computer"
      elseif not job.delete and mine.absent then
        result.status, result.error = "skipped", "the file is gone from this computer"
      else
        local verdict = M.judge(project, rel, remote, mine.data)
        local agreed = job.expected and must_match(job.expected, remote)
        if job.delete and remote.absent then
          state.forget(project, rel)
          result.status = "same"
        elseif verdict == "same" then
          state.set(project, rel, util.hash(mine.data))
          state.finish_upload(project, rel)
          result.status = "same"
        elseif not (agreed or verdict == "known" or verdict == "free") then
          result.status = verdict -- changed or deleted by somebody else
          if verdict == "deleted" then result.status = "gone" end
        else
          if not remote.absent and (job.expected or job.delete) then
            result.backup = state.backup(project, rel, "server", remote.data)
          end
          if job.delete then
            removes[#removes + 1] = rel
          else
            state.start_upload(project, rel, mine.data)
            puts[#puts + 1] = { rel = rel, data = mine.data, mode = mine.mode, is_new = remote.absent }
          end
        end
      end
    end

    local errors = transport.put(project, puts)
    for _, item in ipairs(puts) do
      if errors[item.rel] then
        results[item.rel].status, results[item.rel].error = "error", errors[item.rel]
      else
        state.set(project, item.rel, util.hash(item.data))
        state.finish_upload(project, item.rel)
        results[item.rel].status = "uploaded"
      end
    end
    errors = transport.remove(project, removes)
    for _, rel in ipairs(removes) do
      if errors[rel] then
        results[rel].status, results[rel].error = "error", errors[rel]
      else
        state.forget(project, rel)
        results[rel].status = "deleted"
      end
    end
    if on_progress then on_progress(math.min(first + CHUNK - 1, #jobs), #jobs) end
  end
  return results
end

--- What "sync all" would do. Reads the server, changes nothing.
--- Items: { rel, action = new|change|delete|conflict|problem, selected, note, expected }
function M.plan(project)
  if not git.is_repo(project) then error({ message = "sync needs a Git repository" }, 0) end
  local files, base = git.changed(project)
  local entries = state.all(project)
  local candidates, left_behind = {}, {}
  for rel in pairs(entries) do files[rel] = files[rel] or "synced before" end

  for rel, why in pairs(files) do
    if not project.is_ignored(rel) and not rel:find("%c") then
      local mine, entry = M.local_file(project, rel), entries[rel]
      if mine.data then
        if not (entry and entry.hash == util.hash(mine.data)) then
          candidates[#candidates + 1] = { rel = rel, mine = mine }
        end
      elseif mine.absent then
        local on_branch = git.in_head(project, rel) or (base and git.in_commit(project, base, rel))
        if on_branch or git.ever_tracked(project, rel) then
          candidates[#candidates + 1] = { rel = rel, mine = mine, other_branch = not on_branch }
        elseif why == "synced before" then
          left_behind[#left_behind + 1] = rel
        end
      end
    end
  end
  table.sort(candidates, function(a, b) return a.rel < b.rel end)

  local items = {}
  for first = 1, #candidates, CHUNK do
    local rels = {}
    for i = first, math.min(first + CHUNK - 1, #candidates) do rels[#rels + 1] = candidates[i].rel end
    local remotes = transport.fetch(project, rels)
    for i = first, first + #rels - 1 do
      local c = candidates[i]
      local remote = remotes[c.rel]
      local item = { rel = c.rel, remote = remote }
      if remote.error then
        item.action, item.note = "problem", remote.error
      elseif c.mine.absent then
        if remote.absent then
          state.forget(project, c.rel)
        elseif M.judge(project, c.rel, remote) == "changed" then
          item.action, item.note = "conflict", "deleted here, but somebody changed it on the server"
        else
          item.action, item.selected = "delete", not c.other_branch
          item.note = c.other_branch and "not on this branch" or nil
        end
      else
        local verdict = M.judge(project, c.rel, remote, c.mine.data)
        if verdict == "same" then
          state.set(project, c.rel, util.hash(c.mine.data))
        elseif verdict == "changed" then
          item.action, item.note = "conflict", "somebody changed it on the server"
        elseif verdict == "deleted" then
          item.action, item.note = "conflict", "somebody deleted it on the server"
        else
          item.action, item.selected = verdict == "free" and "new" or "change", true
        end
      end
      if item.action then items[#items + 1] = item end
    end
  end
  return items, left_behind
end

--- Replace the local file with the server's copy. Keeps a backup of the local one.
function M.take(project, rel, data)
  local mine = M.local_file(project, rel)
  if mine.special then error({ message = rel .. " is not a normal file (" .. mine.special .. ")" }, 0) end
  local parent = vim.fs.dirname(mine.path)
  if not util.inside(util.realpath(parent), project.root) then
    error({ message = rel .. " leads outside the project" }, 0)
  end
  local backup = mine.data and mine.data ~= data and state.backup(project, rel, "local", mine.data) or nil
  util.write_file(mine.path, data)
  state.set(project, rel, util.hash(data))
  return backup
end

--- Compare a folder on the server with the local one. Items: { rel, action = new|change, selected, note, data }
function M.plan_download(project, folder)
  local dir, problem = transport.fetch_tree(project, folder)
  local tree, items = dir .. "/tree", {}
  for name, kind in vim.fs.dir(tree, { depth = math.huge }) do
    local rel = folder == "" and name or folder .. "/" .. name
    if kind == "file" and not project.is_ignored(rel) and not rel:find("%c") then
      local data, mine = util.read(vim.fs.joinpath(tree, name)), M.local_file(project, rel)
      if data and mine.data == data then
        state.set(project, rel, util.hash(data))
      elseif data and mine.absent then
        items[#items + 1] = { rel = rel, action = "new", selected = true, data = data }
      elseif data and mine.data then
        local clean = git.was_committed(project, rel, mine.data)
        items[#items + 1] = {
          rel = rel, action = "change", selected = clean, data = data,
          note = not clean and "your copy has uncommitted changes" or nil,
        }
      elseif mine.special then
        items[#items + 1] = { rel = rel, action = "problem", note = "not a normal file here (" .. mine.special .. ")" }
      end
    end
  end
  vim.fn.delete(dir, "rf")
  table.sort(items, function(a, b) return a.rel < b.rel end)
  return items, problem
end

function M.idle()
  for _, lock in pairs(locks) do
    if lock.busy then return false end
  end
  return true
end

return M
