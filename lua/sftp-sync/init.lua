local async = require("sftp-sync.async")
local compare = require("sftp-sync.compare")
local log = require("sftp-sync.log")
local project_of = require("sftp-sync.project")
local state = require("sftp-sync.state")
local sync = require("sftp-sync.sync")
local transport = require("sftp-sync.transport")
local ui = require("sftp-sync.ui")
local util = require("sftp-sync.util")
local M = {}

M.options = {
  config_file = ".vscode/sftp.json", -- in the project folder
  upload_on_save = true, -- in approved projects that have "uploadOnSave": true in sftp.json
  notify_success = true, -- a short line below after each push
  keys = {}, -- push, pull, diff, toggle; no keys by default
  ssh_options = {}, -- extra options for ssh, such as "StrictHostKeyChecking=accept-new"
  connect_timeout = 10, -- seconds
  timeout = 120, -- seconds, for one group of files
}

local WARN, ERROR = vim.log.levels.WARN, vim.log.levels.ERROR
local MANY = 200 -- ask before downloading more remote files than this to compare them
local leaving = false
local refused = {} -- projects refused in this session
local shown_errors = {}
local comparing = 0

local function echo(text)
  if not leaving then vim.api.nvim_echo({ { text } }, false, {}) end
end

local function count(n, one)
  return ("%d %s%s"):format(n, one, n == 1 and "" or "s")
end

--- Run fn in the background. Errors are always shown.
local function background(what, fn)
  async.run(fn, function(ok, err)
    if not ok then util.notify(what .. " failed: " .. util.message_of(err), ERROR) end
  end)
end

--- The project of a path, and the path relative to it. Shows a broken sftp.json; only once when quiet.
local function find(path, quiet)
  local ok, project, rel = pcall(project_of.find, path)
  if ok then return project, rel end
  local text = util.message_of(project)
  if not quiet or not shown_errors[text] then
    shown_errors[text] = true
    util.notify(text, ERROR)
  end
  return nil, nil, true
end

local function is_trusted(project, ask)
  local answer = state.trust(project)
  if answer == "yes" then return true end
  if not ask and (answer == "no" or refused[project.id]) then return false end
  if leaving then return false end
  local choice = ui.ask(
    ("sftp-sync: may files be exchanged between\n  local:  %s\n  remote: %s\nA push overwrites remote files without a check."):format(
      project.root, project.label),
    "&Yes, always\n&Not now\nN&ever", 2)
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

--- The buffers that show a file.
local function buffers_of(path)
  return vim.tbl_filter(function(buf)
    local name = vim.api.nvim_buf_get_name(buf)
    return vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and name ~= "" and util.realpath(name) == path
  end, vim.api.nvim_list_bufs())
end

local function has_unsaved(project, rel)
  return vim.iter(buffers_of(vim.fs.joinpath(project.root, rel))):any(function(buf) return vim.bo[buf].modified end)
end

local function reload(project, rel)
  for _, buf in ipairs(buffers_of(vim.fs.joinpath(project.root, rel))) do
    vim.api.nvim_buf_call(buf, function() vim.cmd("silent edit!") end) -- "u" brings the old text back
  end
end

-- push -----------------------------------------------------------------------------------------------------

local waiting = {} -- files that wait for their push; more writes of the same file join the first

local function push(project, rel, source)
  local id = project.id .. rel
  if waiting[id] then return end
  waiting[id] = true
  background("Push of " .. rel, function()
    sync.with_lock(project, function()
      waiting[id] = nil -- from here on, a new write needs a new push
      local err = sync.push(project, { rel }, source)[rel]
      if err then
        util.notify("Not pushed: " .. rel .. ": " .. err, ERROR)
      elseif M.options.notify_success then
        echo("Pushed " .. rel)
      end
    end)
  end)
end

function M.on_write(path)
  if not M.options.upload_on_save then return end
  local project, rel = find(path, true)
  if not project or not rel or not project.upload_on_save or project.is_ignored(rel) then return end
  if is_trusted(project) then push(project, rel, "write") end
end

local function current_file(what)
  local path = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype ~= "" or path == "" then return util.notify(what .. " needs an open file", WARN) end
  local project, rel, broken = find(path)
  if broken then return end
  if not project then return util.notify("No " .. project_of.CONFIG .. " found for this file", WARN) end
  if not rel or project.is_ignored(rel) then
    return util.notify("This file is on the ignore list, or outside the project", WARN)
  end
  if is_trusted(project, true) then return project, rel end
end

--- Push the current file, local -> remote.
function M.push()
  local project, rel = current_file("Push")
  if not project then return end
  if vim.bo.modified then return util.notify("Save the file first", WARN) end
  push(project, rel, "key")
end

-- pull -----------------------------------------------------------------------------------------------------

--- Pull the current file, remote -> local.
function M.pull()
  local project, rel = current_file("Pull")
  if not project then return end
  background("Pull of " .. rel, function()
    local remote = sync.with_lock(project, function() return transport.fetch(project, rel) end)
    if remote.error then error({ message = remote.error }, 0) end
    if remote.absent then return util.notify(rel .. " is not on the remote", WARN) end
    ui.wait_for_normal_mode()
    if leaving then return end
    local mine, unsaved = sync.local_file(project, rel), has_unsaved(project, rel)
    if mine.data == remote.data and not unsaved then return util.notify("Same as remote: " .. rel) end
    local question = ("PULL remote -> local: %s %s?"):format(mine.absent and "create" or "replace", rel)
    if unsaved then question = question .. "\nIt has unsaved edits, which will be replaced too." end
    if not ui.confirm(question, "Pull") then return end
    local err = sync.pull(project, rel, remote.data, "key")
    if err then return util.notify("Not pulled: " .. rel .. ": " .. err, ERROR) end
    reload(project, rel)
    util.notify("Pulled " .. rel)
  end)
end

-- compare --------------------------------------------------------------------------------------------------

local function current_project()
  local path = vim.api.nvim_buf_get_name(0)
  local project, broken, _
  if vim.b.sftp_sync_root then
    project, _, broken = find(vim.b.sftp_sync_root)
  elseif vim.bo.buftype == "" and path ~= "" then
    project, _, broken = find(path)
  end
  if not project and not broken then project, _, broken = find(vim.fn.getcwd()) end
  if not project and not broken then util.notify("No " .. project_of.CONFIG .. " found here", WARN) end
  return project
end

--- "%", an absolute path, or a path from the project folder -> a path relative to the project, or nil and the reason.
local function resolve(project, input)
  local path
  if input == "%" then
    path = vim.api.nvim_buf_get_name(0)
    if vim.bo.buftype ~= "" or path == "" then return nil, "% needs an open file" end
  elseif input:find("^[/~]") then
    path = vim.fs.normalize(input, { expand_env = false })
  else
    path = vim.fs.normalize(vim.fs.joinpath(project.root, input), { expand_env = false })
  end
  path = util.realpath((path:gsub("/%.$", ""):gsub("(.)/+$", "%1")))
  if not util.inside(path, project.root) then return nil, "The path must be inside the project" end
  local rel = path == project.root and "" or path:sub(#project.root + 2)
  if rel:find("%c") then return nil, "This name holds a control character" end
  if rel ~= "" and (project.is_ignored(rel) or project.is_ignored(rel, true)) then return nil, "This path is on the ignore list" end
  return rel
end

local function read_local(project, item)
  return sync.local_file(project, item.rel).data
end

local function open_compare(project, top)
  local result, list, busy

  local function run_compare()
    comparing = comparing + 1
    local ok, found = pcall(compare.run, project, top, {
      may_download = function(n)
        if n <= MANY then return true end
        ui.wait_for_normal_mode()
        return ui.confirm(("Download %d remote files to compare them?"):format(n), "Download")
      end,
      on_progress = function(done, total)
        if total > 50 then echo(("Compared %d of %d"):format(done, total)) end
      end,
    })
    comparing = comparing - 1
    if not ok then error(found, 0) end
    if found and #found.problems > 0 then
      local shown = vim.list_slice(found.problems, 1, 10)
      if #found.problems > 10 then shown[#shown + 1] = ("... and %d more"):format(#found.problems - 10) end
      util.notify("Not compared:\n" .. table.concat(shown, "\n"), WARN)
    end
    return found
  end
  local function forget(found)
    if found then vim.fn.delete(found.dir, "rf") end
  end
  local function nothing_left(found)
    if #found.problems == 0 then util.notify("Same as remote") end
  end

  --- Ask, run the action on the files that can go this way, then drop the finished ones from the list.
  local function act(what, arrow, wrong, chosen, fn)
    if busy then return util.notify("Still working", WARN) end
    local usable = vim.tbl_filter(function(item) return item.status ~= wrong end, chosen)
    local skipped = #chosen - #usable
    if #usable == 0 then
      return util.notify(("Nothing to %s: %s %s %s"):format(what, count(skipped, "file"), skipped == 1 and "is" or "are", wrong))
    end
    local replaced, unsaved = 0, 0
    for _, item in ipairs(usable) do
      if item.status == "changed" then replaced = replaced + 1 end
      if has_unsaved(project, item.rel) then unsaved = unsaved + 1 end
    end
    local new = #usable - replaced
    local parts = {}
    if replaced > 0 then
      parts[#parts + 1] = ("%d %s the %s copy"):format(replaced, replaced == 1 and "replaces" or "replace", what == "pull" and "local" or "remote")
    end
    if new > 0 then parts[#parts + 1] = ("%d %s new"):format(new, new == 1 and "is" or "are") end
    local question = ("%s %s: %s? %s."):format(what:upper(), arrow, count(#usable, "file"), table.concat(parts, ", "))
    if skipped > 0 then question = question .. (" %d skipped, %s."):format(skipped, wrong) end
    if unsaved > 0 then
      question = question .. ("\n%s unsaved edits, which will %s."):format(unsaved == 1 and "1 has" or unsaved .. " have",
        what == "pull" and "be replaced too" or "not be sent")
    end
    if not ui.confirm(question, what == "pull" and "Pull" or "Push") then return end

    busy = true
    background(what == "pull" and "Pull" or "Push", function()
      local ok, errors = pcall(fn, usable)
      busy = false
      if not ok then error(errors, 0) end
      local done, trouble = {}, {}
      for _, item in ipairs(usable) do
        item.failed = errors[item.rel]
        if item.failed then trouble[#trouble + 1] = item.name .. ": " .. item.failed else done[item] = true end
      end
      result.items = vim.tbl_filter(function(item) return not done[item] end, result.items)
      local text = ("%s %s"):format(what == "pull" and "Pulled" or "Pushed", count(#usable - #trouble, "file"))
      if #trouble > 0 then text = text .. "\nFailed:\n" .. table.concat(vim.list_slice(trouble, 1, 10), "\n") end
      util.notify(text, #trouble > 0 and ERROR or nil)
      if not list.is_open() then return end
      if #result.items == 0 then list.close() else list.update(result.items) end
    end)
  end

  local function open()
    list = ui.list({
      title = top == "" and vim.fs.basename(project.root) .. " (whole project)" or top,
      root = project.config_dir, items = result.items,
      on_view = function(item)
        ui.view(item.rel, item.remote and util.read(item.remote), item.status ~= "only remote" and read_local(project, item) or nil)
      end,
      on_pull = function(chosen)
        act("pull", "remote -> local", "only local", chosen, function(items)
          local errors = {}
          for _, item in ipairs(items) do
            local data = util.read(item.remote)
            errors[item.rel] = not data and "the downloaded copy is gone; refresh first" or sync.pull(project, item.rel, data, "compare")
            if not errors[item.rel] then reload(project, item.rel) end
          end
          return errors
        end)
      end,
      on_push = function(chosen)
        act("push", "local -> remote", "only remote", chosen, function(items)
          return sync.with_lock(project, function()
            return sync.push(project, vim.tbl_map(function(item) return item.rel end, items), "compare", function(done, total)
              if total > 20 then echo(("Pushed %d of %d"):format(done, total)) end
            end)
          end)
        end)
      end,
      on_refresh = function()
        if busy then return util.notify("Still working", WARN) end
        busy = true
        echo("Comparing with remote...")
        background("Compare", function()
          local ok, found = pcall(run_compare)
          busy = false
          if not ok then error(found, 0) end
          if not found then return end
          if not list.is_open() then return forget(found) end
          forget(result)
          result = found
          if #result.items == 0 then
            nothing_left(result)
            list.close()
          else
            list.update(result.items)
            echo("")
          end
        end)
      end,
      on_close = function() forget(result) end,
    })
  end

  echo("Comparing with remote...")
  background("Compare", function()
    result = run_compare()
    if not result then return end
    if #result.items == 0 then
      nothing_left(result)
      return forget(result)
    end
    ui.wait_for_normal_mode()
    echo("")
    open()
  end)
end

--- Compare a file or folder with the remote. Without a path, nothing happens.
function M.diff(input)
  input = vim.trim(input or "")
  if input == "" then return end
  local project = current_project()
  if not project then return end
  local rel, problem = resolve(project, input)
  if not rel then return util.notify(problem, WARN) end
  if is_trusted(project, true) then open_compare(project, rel) end
end

--- Local paths that start with lead, for the command line. One level at a time.
function M.complete_path(lead)
  local path = vim.b.sftp_sync_root or vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) or ""
  local ok, project = pcall(project_of.find, path)
  if not ok or not project then ok, project = pcall(project_of.find, vim.fn.getcwd()) end
  if not ok or not project then return {} end
  local folder, start = lead:match("^(.*/)([^/]*)$")
  folder, start = folder or "", start or lead
  if folder:find("^[/~]") or ("/" .. folder):find("/../", 1, true) then return {} end
  local out = {}
  for name, kind in vim.fs.dir(vim.fs.joinpath(project.root, folder)) do
    local is_dir = kind == "directory"
    if vim.startswith(name, start) and (is_dir or kind == "file") and not project.is_ignored(folder .. name, is_dir) then
      out[#out + 1] = folder .. name .. (is_dir and "/" or "")
    end
  end
  table.sort(out)
  return out
end

-- other commands -------------------------------------------------------------------------------------------

function M.toggle()
  M.options.upload_on_save = not M.options.upload_on_save
  util.notify("Push on write is " .. (M.options.upload_on_save and "on" or "off"))
end

--- Show the log, newest line last.
function M.log()
  if not vim.uv.fs_stat(log.path()) then return util.notify("The log is empty") end
  vim.cmd("tabedit " .. vim.fn.fnameescape(log.path()))
  vim.cmd("silent edit")
  vim.bo.readonly, vim.bo.modifiable, vim.bo.swapfile = true, false, false
  vim.cmd("normal! G")
end

--- Forget the answer to the approval question, so that it comes back.
function M.forget_approval()
  local project = current_project()
  if not project then return end
  state.set_trust(project, nil)
  refused[project.id] = nil
  util.notify("This project is no longer approved")
end

--- True when no push, pull or compare is running.
function M.idle()
  return comparing == 0 and sync.idle()
end

M.commands = {
  push = M.push, pull = M.pull, diff = M.diff, toggle = M.toggle, log = M.log, forget_approval = M.forget_approval,
}

local KEYS = {
  push = { "<Cmd>SftpSync push<CR>", "Push this file (local -> remote)" },
  pull = { "<Cmd>SftpSync pull<CR>", "Pull this file (remote -> local)" },
  diff = { ":SftpSync diff ", "Compare a file or folder with remote" },
  toggle = { "<Cmd>SftpSync toggle<CR>", "Toggle push on write" },
}

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", M.options, opts or {})
  local ok, err = pcall(project_of.set_config, M.options.config_file)
  if not ok then util.notify(util.message_of(err), ERROR) end
  transport.options = {
    ssh_options = M.options.ssh_options, connect_timeout = M.options.connect_timeout, timeout = M.options.timeout,
  }
  for name, lhs in pairs(M.options.keys) do
    if not KEYS[name] then
      util.notify(("Unknown name in keys: %s. Use push, pull, diff or toggle"):format(name), WARN)
    elseif lhs then
      vim.keymap.set("n", lhs, KEYS[name][1], { desc = KEYS[name][2] })
    end
  end

  local group = vim.api.nvim_create_augroup("sftp-sync", { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(args)
      if vim.bo[args.buf].buftype == "" then M.on_write(args.match) end
    end,
  })
  -- ":wq" must not cut off a push
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      leaving = true
      if sync.idle() then return end
      vim.api.nvim_echo({ { "Finishing the push... (Ctrl-C to stop)" } }, false, {})
      vim.cmd("redraw")
      if not vim.wait(30000, sync.idle, 20) then
        vim.api.nvim_echo({ { "sftp-sync: the push did not finish", "ErrorMsg" } }, true, {})
      end
    end,
  })
end

return M
