local async = require("sftp-sync.async")
local git = require("sftp-sync.git")
local project_of = require("sftp-sync.project")
local state = require("sftp-sync.state")
local sync = require("sftp-sync.sync")
local transport = require("sftp-sync.transport")
local ui = require("sftp-sync.ui")
local util = require("sftp-sync.util")
local M = {}

M.options = {
  upload_on_save = true, -- in projects you approved; "uploadOnSave": false in sftp.json also turns it off
  notify_success = true, -- a short line below after each upload
  keys = {}, -- sync, upload, download, download_folder, toggle; no keys by default
  ssh_options = {}, -- extra options for ssh, such as "StrictHostKeyChecking=accept-new"
  connect_timeout = 10, -- seconds
  timeout = 120, -- seconds, for one group of files
}

local WARN, ERROR = vim.log.levels.WARN, vim.log.levels.ERROR
local leaving = false
local refused = {} -- projects refused in this session
local shown_errors = {}
local conflicts = {} -- project id .. path -> hash of the server's copy that was already reported

local function message_of(err)
  return type(err) == "table" and err.message or tostring(err)
end

local function echo(text)
  if M.options.notify_success and not leaving then vim.api.nvim_echo({ { text } }, false, {}) end
end

--- Run a job in the background, in the project's queue. Errors are always shown.
local function start(project, what, fn)
  async.run(function() return sync.with_lock(project, fn) end, function(ok, err)
    if not ok then
      util.notify(what .. " failed: " .. message_of(err), ERROR)
    end
  end)
end

--- Find the project of a file. Shows a broken sftp.json once for each save-triggered lookup.
local function find(path, quiet)
  local ok, project, rel = pcall(project_of.find, path)
  if ok then return project, rel end
  local text = message_of(project)
  if not quiet or not shown_errors[text] then
    shown_errors[text] = true
    util.notify(text, ERROR)
  end
end

local function is_trusted(project, ask)
  local answer = state.trust(project)
  if answer == "yes" then return true end
  if not ask and (answer == "no" or refused[project.id]) then return false end
  if leaving then return false end
  local choice = vim.fn.confirm(
    ("sftp-sync: may files from\n  %s\nbe sent to\n  %s\nChanges there can affect other people."):format(project.root, project.label),
    "&Yes, always\n&Not now\nN&ever", 2, "Question")
  if choice == 1 then
    state.set_trust(project, "yes")
    return true
  elseif choice == 3 then
    state.set_trust(project, "no")
  else
    refused[project.id] = true
  end
  return false
end

local function reload(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and name ~= "" and util.realpath(name) == path then
      vim.api.nvim_buf_call(buf, function() vim.cmd("silent edit!") end)
    end
  end
end

local function unsaved(path)
  local target = util.realpath(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].modified and vim.bo[buf].buftype == "" then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and util.realpath(name) == target then return true end
    end
  end
  return false
end

local function take(project, rel, data, close)
  local path = vim.fs.joinpath(project.root, rel)
  if unsaved(path) then
    util.notify("Save or undo your changes in " .. rel .. " first", WARN)
    return
  end
  if not ui.confirm("Replace your copy of " .. rel .. " with the server's?", "Replace") then return end
  start(project, "Download", function()
    local backup = sync.take(project, rel, data)
    if close then close() end
    reload(path)
    conflicts[project.id .. rel] = nil
    util.notify("Took the server's copy of " .. rel .. (backup and "\nYour old copy: " .. backup or ""))
  end)
end

local function replace(project, rel, remote, close)
  if unsaved(vim.fs.joinpath(project.root, rel)) then
    util.notify("Save " .. rel .. " first", WARN)
    return
  end
  local question = remote.absent and rel .. " was deleted on the server. Send yours again?"
    or "Replace the server's copy of " .. rel .. " with yours?"
  if not ui.confirm(question, "Send") then return end
  start(project, "Upload", function()
    local expected = remote.absent and { absent = true } or { hash = util.hash(remote.data) }
    local result = sync.send(project, { { rel = rel, expected = expected } })[rel]
    if result.status == "uploaded" or result.status == "same" then
      if close then close() end
      conflicts[project.id .. rel] = nil
      util.notify("Uploaded " .. rel .. (result.backup and "\nThe server's old copy: " .. result.backup or ""))
    elseif result.status == "error" or result.status == "skipped" then
      util.notify("Not uploaded: " .. rel .. ": " .. result.error, ERROR)
    else
      util.notify("Not uploaded: " .. rel .. " changed on the server again. Try once more", WARN)
    end
  end)
end

local function show_diff(project, rel, remote)
  return ui.diff({
    rel = rel, data = remote.data, path = vim.fs.joinpath(project.root, rel),
    take = function(close) take(project, rel, remote.data, close) end,
    replace = function(close) replace(project, rel, remote, close) end,
  })
end

local function report_upload(project, rel, result, asked)
  local id = project.id .. rel
  if result.status == "uploaded" then
    conflicts[id] = nil
    echo("Uploaded " .. rel)
  elseif result.status == "same" then
    conflicts[id] = nil
    echo("Already on the server: " .. rel)
  elseif result.status == "error" or result.status == "skipped" then
    util.notify("Not uploaded: " .. rel .. ": " .. result.error, ERROR)
  else
    local gone = result.status == "gone"
    local seen = gone and "gone" or util.hash(result.remote.data)
    local first = conflicts[id] ~= seen
    conflicts[id] = seen
    util.notify(("Not uploaded: somebody %s %s on the server"):format(gone and "deleted" or "changed", rel)
      .. (asked and "" or "\nUse :SftpSync upload to decide"), WARN)
    if leaving then return end
    if asked and gone then
      replace(project, rel, result.remote)
    elseif not gone and (asked or first) then
      -- never take over the screen while the user is typing or looking at another file
      local here = util.realpath(vim.api.nvim_buf_get_name(0)) == vim.fs.joinpath(project.root, rel)
      if asked or (here and vim.api.nvim_get_mode().mode == "n") then show_diff(project, rel, result.remote) end
    end
  end
end

local waiting = {} -- files that wait for their upload; more saves of the same file join the first

local function upload(project, rel, asked)
  local id = project.id .. rel
  if waiting[id] and not asked then return end
  waiting[id] = true
  start(project, "Upload of " .. rel, function()
    waiting[id] = nil -- from here on, a new save needs a new upload
    if not asked and git.is_ignored(project, rel) then return end
    report_upload(project, rel, sync.send(project, { { rel = rel } })[rel], asked)
  end)
end

function M.on_save(path)
  if not M.options.upload_on_save then return end
  local project, rel = find(path, true)
  if not project or not rel or not project.upload_on_save or project.is_ignored(rel) then return end
  if is_trusted(project) then upload(project, rel, false) end
end

local function current_file(command)
  local path = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype ~= "" or path == "" then
    util.notify(command .. " needs an open file", WARN)
    return
  end
  local project, rel = find(path)
  if not project then
    if not next(shown_errors) then util.notify("No " .. project_of.CONFIG .. " found for this file", WARN) end
    return
  end
  if not rel or project.is_ignored(rel) then
    util.notify("This file is on the ignore list, or outside the project", WARN)
    return
  end
  if is_trusted(project, true) then return project, rel, path end
end

--- Upload the current file, and ask what to do when somebody changed it.
function M.upload()
  local project, rel = current_file("Upload")
  if not project then return end
  if vim.bo.modified then
    util.notify("Save the file first", WARN)
    return
  end
  upload(project, rel, true)
end

--- Compare the current file with the server's copy.
function M.download()
  local project, rel = current_file("Download")
  if not project then return end
  start(project, "Download", function()
    local remote = transport.fetch(project, { rel })[rel]
    if remote.error then error({ message = remote.error }, 0) end
    if remote.absent then
      util.notify(rel .. " is not on the server", WARN)
      return
    end
    local mine = sync.local_file(project, rel)
    if mine.data == remote.data then
      state.set(project, rel, util.hash(remote.data))
      util.notify(rel .. " is the same on the server")
      return
    end
    if remote.data:find("\0", 1, true) then
      take(project, rel, remote.data) -- cannot be shown side by side, so only ask
    else
      show_diff(project, rel, remote)
    end
  end)
end

local function current_project()
  local path = vim.api.nvim_buf_get_name(0)
  local project = vim.bo.buftype == "" and path ~= "" and find(path) or find(vim.fn.getcwd())
  if not project then
    util.notify("No " .. project_of.CONFIG .. " found here", WARN)
    return
  end
  if is_trusted(project, true) then return project end
end

local function count(n, one)
  return ("%d %s%s"):format(n, one, n == 1 and "" or "s")
end

local function unsaved_in(project)
  local names = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].modified and vim.bo[buf].buftype == "" then
      local ok, owner, rel = pcall(project_of.find, vim.api.nvim_buf_get_name(buf))
      if ok and owner and owner.id == project.id and rel then names[#names + 1] = rel end
    end
  end
  return names
end

--- List everything that differs from the server because of this branch, ask, then send it.
function M.sync()
  local project = current_project()
  if not project then return end
  local open = unsaved_in(project)
  if #open > 0 then
    util.notify("Save these files first:\n" .. table.concat(open, "\n"), WARN)
    return
  end
  vim.api.nvim_echo({ { "Comparing with the server..." } }, false, {})
  start(project, "Sync", function()
    local items, left_behind = sync.plan(project)
    if #left_behind > 0 then
      util.notify("Left on the server, because Git never knew them:\n" .. table.concat(left_behind, "\n"), WARN)
    end
    if #items == 0 then
      util.notify("The server already has all your changes")
      return
    end
    ui.choose({
      items = items, verb = "send", title = ("Send to %s"):format(project.host),
      on_diff = function(item)
        if item.remote and item.remote.data then
          show_diff(project, item.rel, item.remote)
        else
          util.notify(item.rel .. ": there is no copy on the server to compare with")
        end
      end,
      on_done = function(chosen)
        local jobs = {}
        for _, item in ipairs(chosen) do
          jobs[#jobs + 1] = { rel = item.rel, delete = item.action == "delete" }
        end
        start(project, "Sync", function()
          local results = sync.send(project, jobs, function(done, total)
            vim.api.nvim_echo({ { ("Sent %d of %d"):format(done, total) } }, false, {})
          end)
          local uploaded, deleted, trouble = 0, 0, {}
          for _, job in ipairs(jobs) do
            local result = results[job.rel]
            if result.status == "uploaded" then uploaded = uploaded + 1
            elseif result.status == "deleted" then deleted = deleted + 1
            elseif result.status ~= "same" then
              trouble[#trouble + 1] = job.rel .. ": " .. (result.error or "somebody changed it on the server")
            end
          end
          local text = ("Uploaded %s, deleted %d"):format(count(uploaded, "file"), deleted)
          if #trouble > 0 then text = text .. "\nNot sent:\n" .. table.concat(trouble, "\n") end
          util.notify(text, #trouble > 0 and WARN or nil)
        end)
      end,
    })
  end)
end

--- Compare a folder with the server, and choose which files to take.
function M.download_folder(folder)
  local project = current_project()
  if not project then return end

  local function go(input)
    if not input then return end
    local path = vim.fs.normalize(vim.fs.joinpath(project.root, input)):gsub("(.)/+$", "%1")
    local real = util.realpath(path)
    if not util.inside(real, project.root) then
      util.notify("The folder must be inside the project", WARN)
      return
    end
    local rel = real == project.root and "" or real:sub(#project.root + 2)
    if rel:find("%c") or (rel ~= "" and project.is_ignored(rel)) then
      util.notify("This folder is on the ignore list", WARN)
      return
    end
    vim.api.nvim_echo({ { "Reading the folder from the server..." } }, false, {})
    start(project, "Download", function()
      local items, problem = sync.plan_download(project, rel)
      if problem then util.notify("Some files could not be read:\n" .. problem, WARN) end
      if #items == 0 then
        util.notify("This folder is the same on the server")
        return
      end
      ui.choose({
        items = items, verb = "take", title = "Take from the server",
        on_diff = function(item)
          if item.data then show_diff(project, item.rel, { data = item.data }) end
        end,
        on_done = function(chosen)
          start(project, "Download", function()
            local done, trouble = 0, {}
            for _, item in ipairs(chosen) do
              local target = vim.fs.joinpath(project.root, item.rel)
              if unsaved(target) then
                trouble[#trouble + 1] = item.rel .. ": it has unsaved changes"
              else
                local ok, err = pcall(sync.take, project, item.rel, item.data)
                if ok then
                  done = done + 1
                  reload(target)
                else
                  trouble[#trouble + 1] = item.rel .. ": " .. message_of(err)
                end
              end
            end
            local text = "Took " .. count(done, "file") .. " from the server"
            if #trouble > 0 then text = text .. "\nNot taken:\n" .. table.concat(trouble, "\n") end
            util.notify(text, #trouble > 0 and WARN or nil)
          end)
        end,
      })
    end)
  end

  if folder then return go(folder) end
  local here = vim.fs.dirname(util.realpath(vim.api.nvim_buf_get_name(0)))
  local default = vim.bo.buftype == "" and here and util.inside(here, project.root) and here:sub(#project.root + 2) or ""
  vim.ui.input({ prompt = "Folder to compare: ", default = default }, go)
end

function M.toggle()
  M.options.upload_on_save = not M.options.upload_on_save
  util.notify("Upload on save is " .. (M.options.upload_on_save and "on" or "off"))
end

--- Forget the answer to "may files be sent", so that the question comes back.
function M.forget_approval()
  local project = find(vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) or "") or find(vim.fn.getcwd())
  if not project then
    util.notify("No " .. project_of.CONFIG .. " found here", WARN)
    return
  end
  state.set_trust(project, nil)
  refused[project.id] = nil
  util.notify("This project is no longer approved for uploads")
end

M.commands = {
  sync = M.sync, upload = M.upload, download = M.download, download_folder = M.download_folder,
  toggle = M.toggle, forget_approval = M.forget_approval,
}

local DESCRIPTIONS = {
  sync = "Sync all changes to the server", upload = "Upload this file", download = "Compare or download this file",
  download_folder = "Compare or download a folder", toggle = "Toggle upload on save",
}

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", M.options, opts or {})
  transport.options = {
    ssh_options = M.options.ssh_options, connect_timeout = M.options.connect_timeout, timeout = M.options.timeout,
  }
  for name, lhs in pairs(M.options.keys) do
    if lhs and DESCRIPTIONS[name] then
      vim.keymap.set("n", lhs, M.commands[name] == M.download_folder and function() M.download_folder() end
        or M.commands[name], { desc = DESCRIPTIONS[name] })
    end
  end

  local group = vim.api.nvim_create_augroup("sftp-sync", { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(args)
      if vim.bo[args.buf].buftype == "" then M.on_save(args.match) end
    end,
  })
  -- ":wq" must not cut off an upload
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      if sync.idle() then return end
      leaving = true
      vim.api.nvim_echo({ { "Finishing the upload... (Ctrl-C to stop)" } }, false, {})
      vim.cmd("redraw")
      if not vim.wait(30000, sync.idle, 20) then
        vim.api.nvim_echo({ { "sftp-sync: the upload did not finish", "ErrorMsg" } }, true, {})
      end
    end,
  })
end

return M
