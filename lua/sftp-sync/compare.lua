-- Finds the differences between a local and a remote path. Changes nothing. Runs inside async.run.
local sync = require("sftp-sync.sync")
local transport = require("sftp-sync.transport")
local util = require("sftp-sync.util")
local M = {}

local CHUNK = 50

local function local_files(project, top)
  local files = {}
  local function walk(rel)
    for name, kind in vim.fs.dir(vim.fs.joinpath(project.root, rel)) do
      local child = rel == "" and name or rel .. "/" .. name
      if not name:find("%c") and not project.is_ignored(child, kind == "directory") then
        if kind == "directory" then walk(child) elseif kind == "file" then files[#files + 1] = child end
      end
    end
  end
  walk(top)
  return files
end

--- opts.may_download(count) is asked before the download. opts.on_progress(done, total).
--- Returns nil when may_download says no. Otherwise:
---   items: { rel, name, status = "changed" | "only local" | "only remote", remote = path of the downloaded copy }
---   problems: texts about files that could not be compared
---   dir: the folder with the remote copies. The caller deletes it.
function M.run(project, top, opts)
  local stat = vim.uv.fs_lstat(vim.fs.joinpath(project.root, top))
  local remote_rels, problems, mine = {}, {}, {}
  local single = stat and stat.type == "file"
  if single then
    remote_rels, mine[top] = { top }, true
  else
    local listing = transport.list(project, top)
    if listing.file then
      if stat then error({ message = top .. " is a file on the remote, but not here" }, 0) end
      single, remote_rels = true, { top }
    elseif listing.absent then
      if not stat then error({ message = "not found, local or remote: " .. top }, 0) end
    else
      remote_rels, problems = listing.files, listing.problems
    end
    if stat and stat.type == "directory" then
      for _, rel in ipairs(local_files(project, top)) do mine[rel] = true end
    end
  end
  if not opts.may_download(#remote_rels) then return nil end

  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p", 448)
  local items = {}
  local function add(rel, status, remote)
    local name = single and vim.fs.basename(rel) or top == "" and rel or rel:sub(#top + 2)
    items[#items + 1] = { rel = rel, name = name, status = status, remote = remote }
  end
  local ok, err = pcall(function()
    for first = 1, #remote_rels, CHUNK do
      local rels = vim.list_slice(remote_rels, first, first + CHUNK - 1)
      local copies = transport.download(project, rels, dir)
      for _, rel in ipairs(rels) do
        local copy, file = copies[rel], sync.local_file(project, rel)
        if copy.error then
          mine[rel] = nil
          -- a link to a folder is not a file to compare
          if not copy.error:find("not a regular file", 1, true) or single then
            problems[#problems + 1] = rel .. ": " .. copy.error
          end
        elseif copy.path then
          mine[rel] = nil
          if file.special then
            problems[#problems + 1] = rel .. ": not a normal file here (" .. file.special .. ")"
          elseif file.absent then
            add(rel, "only remote", copy.path)
          elseif util.read(copy.path) ~= file.data then
            add(rel, "changed", copy.path)
          end
        end
      end
      if opts.on_progress then opts.on_progress(math.min(first + CHUNK - 1, #remote_rels), #remote_rels) end
    end
  end)
  if not ok then
    vim.fn.delete(dir, "rf")
    error(err, 0)
  end
  for rel in pairs(mine) do add(rel, "only local") end
  table.sort(items, function(a, b) return a.rel < b.rel end)
  return { items = items, problems = problems, dir = dir }
end

return M
