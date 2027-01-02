-- Started by tests/run.sh
local WORK, PORT, FILTER = vim.env.SFTP_SYNC_TEST_DIR, tonumber(vim.env.SFTP_SYNC_TEST_PORT), vim.env.SFTP_SYNC_TEST_FILTER or ""
local USER = vim.uv.os_get_passwd().username

local tests, notes, answers, questions, echoes = {}, {}, {}, {}, {}
local function test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end

vim.notify = function(msg, level) notes[#notes + 1] = { msg = msg, level = level } end
vim.api.nvim_echo = function(chunks) echoes[#echoes + 1] = chunks[1][1] end
vim.fn.confirm = function(question)
  questions[#questions + 1] = question
  local answer = table.remove(answers, 1)
  if not answer then error("unexpected question: " .. question) end
  return answer
end

local PLUGIN = vim.fn.getcwd()
vim.o.swapfile, vim.o.columns, vim.o.lines, vim.o.hidden = false, 120, 40, true
local plugin = require("sftp-sync")
plugin.setup({
  ssh_options = { "StrictHostKeyChecking=no", "UserKnownHostsFile=" .. WORK .. "/known_hosts", "IdentitiesOnly=yes", "LogLevel=ERROR" },
  connect_timeout = 3,
})
local sync, state, log = require("sftp-sync.sync"), require("sftp-sync.state"), require("sftp-sync.log")
local project_of, transport, async = require("sftp-sync.project"), require("sftp-sync.transport"), require("sftp-sync.async")

local function eq(actual, expected, what)
  if not vim.deep_equal(actual, expected) then
    error(("%s: expected %s, got %s"):format(what or "value", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end
local function write(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end
local function noted(text)
  for _, note in ipairs(notes) do
    if note.msg:find(text, 1, true) then return true end
  end
  return false
end
local function expect_note(text)
  if not noted(text) then error("no message with: " .. text .. "\nmessages: " .. vim.inspect(notes), 2) end
end
local function expect_question(text)
  for _, question in ipairs(questions) do
    if question:find(text, 1, true) then return end
  end
  error("no question with: " .. text .. "\nquestions: " .. vim.inspect(questions), 2)
end
local function settle()
  if not vim.wait(20000, plugin.idle, 5) then error("still busy after 20 seconds", 2) end
  vim.wait(30)
  if not vim.wait(20000, plugin.idle, 5) then error("still busy after 20 seconds", 2) end
end

local n, L, R = 0, nil, nil -- local folder, folder on the "remote"
local function config(extra)
  write(L .. "/.vscode/sftp.json", vim.json.encode(vim.tbl_extend("force", {
    name = "test", host = "127.0.0.1", protocol = "sftp", port = PORT, username = USER, remotePath = R,
    uploadOnSave = true, privateKeyPath = WORK .. "/user_key", ignore = { ".vscode", ".git", "*.log", "/build" },
  }, extra or {})))
end
local function fresh(opts)
  opts = opts or {}
  n = n + 1
  L, R = ("%s/local%d"):format(WORK, n), ("%s/remote%d"):format(WORK, n)
  vim.fn.mkdir(L, "p")
  vim.fn.mkdir(R, "p")
  config(opts.config)
  vim.cmd("cd " .. L)
  for _, side in ipairs({ L, R }) do
    write(side .. "/a.php", "<?php\necho 1;\n")
    write(side .. "/sub/b.php", "<?php\necho 2;\n")
  end
  local project = project_of.find(L)
  if opts.trust ~= false then state.set_trust(project, "yes") end
  return project
end
local function open(rel) vim.cmd("edit! " .. vim.fn.fnameescape(L .. "/" .. rel)) end
local function save(rel, text)
  open(rel)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  vim.cmd("silent write! ++p")
end
local function keys(lhs) vim.api.nvim_feedkeys(vim.keycode(lhs), "xm", false) end
local function lines() return vim.api.nvim_buf_get_lines(0, 0, -1, false) end
local function run_async(fn)
  local done, ok, value
  async.run(fn, function(a, b) done, ok, value = true, a, b end)
  if not vim.wait(20000, function() return done end, 5) then error("timeout", 2) end
  if not ok then error(type(value) == "table" and value.message or value, 2) end
  return value
end
local function diff(path)
  vim.cmd("SftpSync diff " .. path)
  settle()
end
--- The files in the compare buffer, such as "[ ] changed a.php".
local function listed()
  eq(vim.bo.filetype, "sftp-sync", "the compare buffer is open")
  return vim.tbl_map(function(line) return (vim.trim(line):gsub("%s+", " "):gsub("^%[ ", "[ ")) end, vim.list_slice(lines(), 4))
end
local function tabs() return #vim.api.nvim_list_tabpages() end
local function log_lines()
  return vim.split(read(log.path()) or "", "\n", { trimempty = true })
end

-- push on write --------------------------------------------------------------------------------------------

test("a write pushes a changed file", function()
  fresh()
  save("a.php", "<?php\necho 'new';")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 'new';\n")
  eq(notes, {})
  eq(echoes, { "Pushed a.php" })
end)

test("a write overwrites somebody else's change, without a question", function()
  fresh()
  write(R .. "/a.php", "colleague's work\n")
  save("a.php", "mine")
  settle()
  eq(read(R .. "/a.php"), "mine\n")
  eq(questions, {})
end)

test(":wa pushes every changed buffer, a reload pushes nothing", function()
  fresh()
  open("a.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one" })
  open("sub/b.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "two" })
  vim.cmd("silent wa")
  settle()
  eq(read(R .. "/a.php") .. read(R .. "/sub/b.php"), "one\ntwo\n")
  write(L .. "/a.php", "changed by another program\n")
  open("a.php")
  vim.cmd("silent edit")
  settle()
  eq(lines(), { "changed by another program" })
  eq(read(R .. "/a.php"), "one\n")
  vim.cmd("silent write") -- nothing changed in the buffer, but this pushes it
  settle()
  eq(read(R .. "/a.php"), "changed by another program\n")
end)

test("a write creates new folders, and the file is readable for the web server", function()
  fresh()
  save("x/y/z/new.php", "hello")
  settle()
  eq(read(R .. "/x/y/z/new.php"), "hello\n")
  eq(bit.band(vim.uv.fs_stat(R .. "/x/y/z/new.php").mode, 292), bit.band(vim.uv.fs_stat(L .. "/x/y/z/new.php").mode, 292), "read bits")
end)

test("a push keeps the remote file's permissions, and a remote link stays a link", function()
  fresh()
  vim.uv.fs_chmod(R .. "/a.php", 436) -- 0664
  vim.uv.fs_rename(R .. "/sub/b.php", R .. "/sub/real.php")
  vim.uv.fs_symlink("real.php", R .. "/sub/b.php")
  local inode = vim.uv.fs_stat(R .. "/a.php").ino
  save("a.php", "new")
  save("sub/b.php", "through the link")
  settle()
  local stat = vim.uv.fs_stat(R .. "/a.php")
  eq(bit.band(stat.mode, 511), 436, "mode")
  eq(stat.ino, inode, "inode")
  eq(vim.uv.fs_lstat(R .. "/sub/b.php").type, "link")
  eq(read(R .. "/sub/real.php"), "through the link\n")
end)

test("many quick writes end with the last version", function()
  fresh()
  for i = 1, 15 do
    save("a.php", "version " .. i)
    vim.wait(i % 3 * 15)
  end
  settle()
  eq(read(R .. "/a.php"), "version 15\n")
  eq(notes, {})
end)

test("a name typed in the wrong case does not create a second file", function()
  fresh()
  if not vim.uv.fs_stat(L .. "/A.PHP") then return end -- only on a file system that ignores case
  save("A.PHP", "typed in capitals")
  settle()
  eq(vim.fn.sort(vim.fn.readdir(R)), { "a.php", "sub" })
  eq(read(R .. "/a.php"), "typed in capitals\n")
end)

test("without a config file in the current directory, the plugin is off", function()
  fresh()
  for _, dir in ipairs({ L .. "/sub", vim.fs.dirname(L) }) do -- not searched: parent folders, and the file's own project
    notes = {}
    vim.cmd("cd " .. dir)
    save("a.php", "x")
    settle()
    eq(notes, {})
    eq(read(R .. "/a.php"), "<?php\necho 1;\n")
    vim.cmd("SftpSync push")
    expect_note("sftp-sync is off: no .vscode/sftp.json in")
    notes = {}
    vim.cmd("SftpSync pull")
    diff("sub")
    eq(#notes, 2)
    eq(vim.fn.getcompletion("SftpSync diff ", "cmdline"), {})
  end
  vim.cmd("cd " .. L) -- and it is on again
  save("a.php", "y")
  settle()
  eq(read(R .. "/a.php"), "y\n")
end)

test("turns on and off with the directory: keys, write hook and commands", function()
  fresh()
  local plain = WORK .. "/plain" .. n
  vim.fn.mkdir(plain, "p")
  plugin.setup({ keys = { push = "<leader>zuP", diff = "<leader>zud" } })
  local function state_now()
    return { plugin.is_on(), vim.fn.maparg("<leader>zuP", "n") ~= "", vim.fn.maparg("<leader>zud", "n") ~= "",
      #vim.api.nvim_get_autocmds({ event = "BufWritePost", group = "sftp-sync-write" }) }
  end
  local on, off = { true, true, true, 1 }, { false, false, false, 0 }
  eq(state_now(), on)
  vim.cmd("cd " .. plain)
  eq(state_now(), off)
  eq(vim.fn.getcompletion("SftpSync ", "cmdline"), { "reload" })
  vim.cmd("cd " .. L)
  eq(state_now(), on)

  vim.cmd("tabnew")
  vim.cmd("tcd " .. plain) -- a tab with its own directory
  eq(state_now(), off)
  vim.cmd("tabprevious")
  eq(state_now(), on)
  vim.cmd("tabnext")
  eq(state_now(), off)
  vim.cmd("tabclose")
  eq(state_now(), on)

  vim.cmd("cd " .. plain)
  write(plain .. "/.vscode/sftp.json", read(L .. "/.vscode/sftp.json")) -- made while Neovim is open
  eq(state_now(), off)
  vim.cmd("SftpSync reload")
  eq(state_now(), on)
  vim.fn.delete(plain .. "/.vscode", "rf")
  vim.cmd("SftpSync reload")
  eq(state_now(), off)
  expect_note("sftp-sync is off")

  vim.keymap.set("n", "<leader>zuP", "x", { desc = "somebody else's" })
  vim.cmd("cd " .. L)
  vim.keymap.set("n", "<leader>zuP", "x", { desc = "somebody else's" })
  vim.cmd("cd " .. plain)
  eq(vim.fn.maparg("<leader>zuP", "n"), "x", "a key that was mapped again is not removed")
  vim.keymap.del("n", "<leader>zuP")
  plugin.setup({ keys = { push = false, diff = false } })
end)

test("the main code is not loaded in a directory without the config file", function()
  fresh()
  local script = WORK .. "/unused.lua"
  write(script, ([[
    vim.opt.rtp:prepend(%q)
    require("sftp-sync").setup({})
    for name in pairs(package.loaded) do if name:find("^sftp%%-sync") then io.stdout:write(name .. "\n") end end
    vim.cmd("qall!")
  ]]):format(PLUGIN))
  local result = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-S", script }, { cwd = WORK, text = true, timeout = 30000 }):wait()
  eq(vim.fn.sort(vim.split(vim.trim(result.stdout), "\n")), { "sftp-sync", "sftp-sync.config" })
end)

test("a push that is running continues after the directory changes", function()
  fresh()
  save("a.php", "x")
  vim.cmd("cd " .. WORK)
  eq(plugin.is_on(), false)
  settle()
  eq(read(R .. "/a.php"), "x\n")
end)

test("a file outside the current directory is not pushed, and a subfolder's own config file is not used", function()
  fresh()
  local other, remote = L, R
  fresh()
  vim.cmd("edit " .. other .. "/a.php")
  vim.cmd("silent write!")
  vim.cmd("SftpSync push")
  settle()
  expect_note("outside Neovim's current directory")
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  write(L .. "/sub/.vscode/sftp.json", read(other .. "/.vscode/sftp.json"))
  save("sub/b.php", "mine")
  settle()
  eq(read(R .. "/sub/b.php"), "mine\n")
  eq(vim.uv.fs_stat(remote .. "/b.php"), nil)
end)

test("a file reached through a link that leaves the project is not sent", function()
  fresh()
  write(WORK .. "/outside" .. n .. "/o.txt", "x\n")
  vim.uv.fs_symlink(WORK .. "/outside" .. n, L .. "/link")
  vim.cmd("edit " .. L .. "/link/o.txt")
  vim.cmd("silent write!")
  settle()
  eq(vim.uv.fs_stat(R .. "/link"), nil)
end)

test("ignored and private files are never pushed", function()
  fresh()
  for _, rel in ipairs({ "debug.log", "build/out.js", ".vscode/other.json", ".claude/settings.local.json", ".git/x" }) do
    save(rel, "x")
  end
  open("debug.log")
  vim.cmd("SftpSync push")
  expect_note("ignore list")
  settle()
  eq(vim.fn.sort(vim.fn.readdir(R)), { "a.php", "sub" })
end)

test("the first write asks for approval; no means nothing is sent", function()
  local project = fresh({ trust = false })
  answers = { 2 }
  save("a.php", "one")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  save("a.php", "two") -- not asked again in this session
  settle()
  eq(#questions, 1)
  expect_question(R)
  answers = { 1 }
  vim.cmd("SftpSync push")
  settle()
  eq(read(R .. "/a.php"), "two\n")
  eq(state.trust(project), "yes")
  vim.cmd("SftpSync forget_approval")
  eq(state.trust(project), nil)
end)

test("pull and diff also need the approval", function()
  fresh({ trust = false })
  write(R .. "/a.php", "remote\n")
  open("a.php")
  answers = { 2, 2 }
  vim.cmd("SftpSync pull")
  diff("sub")
  eq(#questions, 2)
  eq(tabs(), 1)
end)

test("a changed sftp.json needs a new approval", function()
  fresh()
  local other = R .. "-other"
  vim.fn.mkdir(other, "p")
  config({ remotePath = other })
  answers = { 2 }
  save("a.php", "one")
  settle()
  eq(#questions, 1)
  eq(read(other .. "/a.php"), nil)
end)

test("push on write can be turned off; a missing uploadOnSave means off", function()
  fresh()
  vim.cmd("SftpSync toggle")
  save("a.php", "x")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  vim.cmd("SftpSync toggle")
  for _, value in ipairs({ false, vim.NIL }) do
    fresh({ config = { uploadOnSave = value } })
    save("a.php", "x")
    settle()
    eq(read(R .. "/a.php"), "<?php\necho 1;\n")
    vim.cmd("SftpSync push") -- still works by hand
    settle()
    eq(read(R .. "/a.php"), "x\n")
  end
end)

test("push asks to save first", function()
  fresh()
  open("a.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  vim.cmd("SftpSync push")
  settle()
  expect_note("Save the file first")
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
end)

local ODD_NAMES = { "[id].php", "sp ace.php", " lead.php", "a*b.php", "a'b\"c.php", "back\\slash.php", "#x.php", "-dash.php", "é.php", "日本.php", "$HOME;x.php", "{a,b}.php", "q?.php", "%d.php" }

test("unusual file names can be pushed, and do not touch their neighbours", function()
  local project = fresh()
  write(R .. "/i.php", "decoy")
  write(R .. "/aXb.php", "decoy")
  for _, name in ipairs(ODD_NAMES) do write(L .. "/" .. name, "content of " .. name) end
  eq(run_async(function() return sync.push(project, ODD_NAMES, "key") end), {})
  for _, name in ipairs(ODD_NAMES) do eq(read(R .. "/" .. name), "content of " .. name, name) end
  eq(read(R .. "/i.php") .. read(R .. "/aXb.php"), "decoydecoy")
end)

test("binary, empty and large files arrive unchanged, both ways", function()
  local project = fresh()
  local files = { ["bin.dat"] = "\0\1\255\r\n\0x", ["empty.txt"] = "", ["big.dat"] = ("0123456789abcdef"):rep(200000) }
  for rel, data in pairs(files) do write(L .. "/" .. rel, data) end
  eq(run_async(function() return sync.push(project, vim.tbl_keys(files), "key") end), {})
  for rel, data in pairs(files) do
    assert(read(R .. "/" .. rel) == data, rel)
    local remote = run_async(function() return transport.fetch(project, rel) end)
    assert(remote.data == data, rel .. " fetched")
  end
end)

-- problems -------------------------------------------------------------------------------------------------

test("a server that does not answer gives a clear error", function()
  fresh({ config = { port = 1 } })
  save("a.php", "x")
  settle()
  expect_note("Not pushed: a.php")
  expect_note("Connection refused")
end)

test("a wrong key gives a clear error", function()
  vim.fn.system({ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", WORK .. "/wrong_key" })
  fresh({ config = { privateKeyPath = WORK .. "/wrong_key" } })
  -- a user name nobody has, because a shared connection would hide the wrong key
  config({ privateKeyPath = WORK .. "/wrong_key", username = "nobody-" .. n })
  state.set_trust(project_of.find(L), "yes")
  save("a.php", "x")
  settle()
  expect_note("the server refused the login")
end)

test("an unknown server is refused, with advice", function()
  fresh()
  local options = transport.options.ssh_options
  transport.options.ssh_options = { "UserKnownHostsFile=" .. WORK .. "/no_known_hosts", "ControlPath=none", "IdentitiesOnly=yes" }
  -- the first ControlPath wins, so use a new user name to avoid the shared connection
  config({ username = "someone-" .. n })
  state.set_trust(project_of.find(L), "yes")
  save("a.php", "x")
  settle()
  transport.options.ssh_options = options
  expect_note("connecting once in a terminal: ssh -p " .. PORT)
end)

test("a missing server folder is an error, and is not created", function()
  fresh()
  vim.fn.delete(R, "rf")
  save("a.php", "x")
  settle()
  expect_note("Not pushed: a.php")
  eq(vim.uv.fs_stat(R), nil)
end)

test("a broken sftp.json gives one clear error", function()
  fresh()
  write(L .. "/.vscode/sftp.json", "{ nope")
  save("a.php", "x")
  save("a.php", "y")
  settle()
  eq(#notes, 1)
  expect_note("not valid JSON")
end)

test("a file that the remote refuses gives an error, and the others still arrive", function()
  local project = fresh()
  vim.uv.fs_chmod(R .. "/a.php", 292) -- 0444
  write(L .. "/a.php", "new a")
  write(L .. "/sub/b.php", "new b")
  local errors = run_async(function() return sync.push(project, { "a.php", "sub/b.php", "gone.php" }, "key") end)
  assert(errors["a.php"]:find("Permission denied", 1, true), errors["a.php"])
  assert(errors["gone.php"]:find("gone", 1, true))
  eq(errors["sub/b.php"], nil)
  eq(read(R .. "/sub/b.php"), "new b")
end)

-- pull -----------------------------------------------------------------------------------------------------

test("pull asks, replaces the file, and does not push", function()
  fresh()
  write(R .. "/a.php", "remote\n")
  open("a.php")
  answers = { 2, 1 }
  vim.cmd("SftpSync pull")
  settle()
  eq(read(L .. "/a.php"), "<?php\necho 1;\n", "cancel changes nothing")
  vim.cmd("SftpSync pull")
  settle()
  expect_question("PULL remote -> local: replace a.php?")
  eq(read(L .. "/a.php"), "remote\n")
  eq(lines(), { "remote" })
  eq(echoes, {})
end)

test("pull warns about unsaved edits, and undo brings them back", function()
  fresh()
  write(R .. "/a.php", "remote\n")
  open("a.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  answers = { 1 }
  vim.cmd("SftpSync pull")
  settle()
  expect_question("unsaved edits")
  eq(lines(), { "remote" })
  vim.cmd("silent undo")
  eq(lines(), { "unsaved" })
end)

test("pull of a file that is the same, or not on the remote", function()
  fresh()
  open("a.php")
  vim.cmd("SftpSync pull")
  settle()
  expect_note("Same as remote")
  vim.uv.fs_unlink(R .. "/a.php")
  vim.cmd("SftpSync pull")
  settle()
  expect_note("is not on the remote")
end)

-- the functions for other plugins ---------------------------------------------------------------------------

test("push(path) and pull(path) work on another file than the current one", function()
  fresh()
  open("a.php")
  write(L .. "/sub/b c%.php", "mine\n")
  plugin.push(L .. "/sub/b c%.php")
  settle()
  eq(read(R .. "/sub/b c%.php"), "mine\n")
  write(R .. "/sub/b c%.php", "theirs\n")
  write(R .. "/new.php", "only on the remote\n")
  answers = { 1, 1 }
  plugin.pull(L .. "/sub/b c%.php")
  settle()
  plugin.pull(L .. "/new.php")
  settle()
  eq(read(L .. "/sub/b c%.php"), "theirs\n")
  eq(read(L .. "/new.php"), "only on the remote\n")
  expect_question("replace sub/b c%.php?")
  expect_question("create new.php?")
  eq(read(R .. "/a.php"), "<?php\necho 1;\n", "the current file")
end)

test("push() and pull() without a path use the current file", function()
  fresh()
  open("a.php")
  write(L .. "/a.php", "mine\n")
  vim.cmd("silent edit!")
  plugin.push()
  settle()
  eq(read(R .. "/a.php"), "mine\n")
  write(R .. "/a.php", "theirs\n")
  answers = { 1 }
  plugin.pull()
  settle()
  eq(lines(), { "theirs" })
  vim.cmd("enew | setlocal buftype=nofile") -- such as a file explorer
  plugin.push()
  expect_note("Push needs an open file")
end)

test("push(path) and pull(path) refuse folders, ignored files, files outside and unsaved edits", function()
  fresh()
  for _, name in ipairs({ "push", "pull" }) do
    for path, text in pairs({
      [L] = "Compare the folder instead", [L .. "/sub/"] = "Compare the folder instead",
      [L .. "/debug.log"] = "ignore list", [WORK .. "/user_key"] = "outside Neovim's current directory",
    }) do
      notes = {}
      plugin[name](path)
      expect_note(text)
    end
  end
  open("sub/b.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "not saved" })
  open("a.php")
  plugin.push(L .. "/sub/b.php")
  expect_note("Save the file first")
  settle()
  eq(read(R .. "/sub/b.php"), "<?php\necho 2;\n")
  eq(vim.fn.sort(vim.fn.readdir(R)), { "a.php", "sub" })
end)

test("push(path) asks for approval, and the functions only give a message while the plugin is off", function()
  fresh({ trust = false })
  answers = { 2 }
  write(L .. "/a.php", "mine\n")
  plugin.push(L .. "/a.php")
  settle()
  expect_question("may files be exchanged")
  vim.cmd("cd " .. WORK)
  for _, name in ipairs({ "push", "pull", "diff" }) do
    notes = {}
    plugin[name](L .. "/a.php")
    expect_note("sftp-sync is off")
  end
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
end)

test("diff(path) compares a file or a folder", function()
  fresh()
  write(R .. "/sub/b.php", "theirs\n")
  write(R .. "/a.php", "theirs\n")
  plugin.diff(L .. "/sub/")
  settle()
  eq(listed(), { "[ ] changed b.php" })
  keys("q")
  plugin.diff(L .. "/a.php")
  settle()
  eq(#listed(), 1)
  keys("q")
end)

-- the compare buffer ---------------------------------------------------------------------------------------

local function four()
  local project = fresh()
  write(L .. "/sub/b.php", "local b\n")
  write(R .. "/sub/b.php", "remote b\n")
  write(L .. "/sub/deep/c.php", "local c\n")
  write(R .. "/sub/deep/c.php", "remote c\n")
  write(L .. "/sub/new.php", "only here\n")
  write(R .. "/sub/old dir/old.php", "only there\n")
  write(L .. "/sub/same.php", "same\n")
  write(R .. "/sub/same.php", "same\n")
  write(L .. "/sub/x.log", "ignored\n")
  write(R .. "/sub/y.log", "ignored\n")
  open("a.php")
  return project
end

test("compare a folder: lists the differences, with nothing checked", function()
  four()
  diff("sub")
  eq(tabs(), 2)
  eq(listed(), { "[ ] changed b.php", "[ ] changed deep/c.php", "[ ] only local new.php", "[ ] only remote old dir/old.php" })
  eq(lines()[1], " sub")
  eq(lines()[2], " 2 changed, 1 only local, 1 only remote, 0 checked")
  eq(vim.bo.modifiable, false)
  keys("p")
  keys("P")
  settle()
  expect_note("No files checked")
  eq(questions, {})
  keys("q")
  eq(tabs(), 1)
  eq(read(R .. "/sub/b.php"), "remote b\n")
end)

test("x checks one file and moves down, X checks or unchecks all", function()
  four()
  diff("sub/")
  keys("x")
  eq(vim.api.nvim_win_get_cursor(0)[1], 5)
  eq(listed()[1], "[x] changed b.php")
  keys("X")
  eq(lines()[2], " 2 changed, 1 only local, 1 only remote, 4 checked")
  keys("X")
  eq(lines()[2], " 2 changed, 1 only local, 1 only remote, 0 checked")
  keys("ggx") -- not a file
  eq(lines()[2], " 2 changed, 1 only local, 1 only remote, 0 checked")
end)

test("push the checked files: one question, skips files that are only remote", function()
  four()
  diff("sub")
  keys("X")
  answers = { 2, 1 }
  keys("P")
  settle()
  eq(read(R .. "/sub/b.php"), "remote b\n", "cancel changes nothing")
  eq(#listed(), 4)
  keys("P")
  settle()
  eq(questions[2], "PUSH local -> remote: 3 files? 2 replace the remote copy, 1 is new. 1 skipped, only remote.")
  eq(read(R .. "/sub/b.php") .. read(R .. "/sub/deep/c.php") .. read(R .. "/sub/new.php"), "local b\nlocal c\nonly here\n")
  eq(read(R .. "/sub/old dir/old.php"), "only there\n")
  eq(listed(), { "[x] only remote old dir/old.php" })
  expect_note("Pushed 3 files")
  keys("P")
  expect_note("Nothing to push: 1 file is only remote")
end)

test("pull the checked files: one question, skips files that are only local", function()
  four()
  open("sub/b.php")
  diff("sub")
  keys("X")
  answers = { 1 }
  keys("p")
  settle()
  eq(questions[1], "PULL remote -> local: 3 files? 2 replace the local copy, 1 is new. 1 skipped, only local.")
  eq(read(L .. "/sub/b.php") .. read(L .. "/sub/deep/c.php") .. read(L .. "/sub/old dir/old.php"), "remote b\nremote c\nonly there\n")
  eq(read(L .. "/sub/new.php"), "only here\n")
  eq(vim.uv.fs_stat(R .. "/sub/new.php"), nil)
  eq(listed(), { "[x] only local new.php" })
  keys("q")
  eq(lines(), { "remote b" }, "the open buffer shows the pulled text")
  eq(echoes[#echoes]:find("Pushed"), nil)
end)

test("only the checked file is touched, and the list closes when nothing is left", function()
  four()
  diff("sub")
  keys("jx") -- deep/c.php
  answers = { 1 }
  keys("P")
  settle()
  eq(questions[1], "PUSH local -> remote: 1 file? 1 replaces the remote copy.")
  eq(read(R .. "/sub/deep/c.php"), "local c\n")
  eq(read(R .. "/sub/b.php"), "remote b\n")
  eq(#listed(), 3)
  keys("q")
  diff("sub/b.php")
  eq(listed(), { "[ ] changed b.php" })
  answers = { 1 }
  keys("x")
  keys("p")
  settle()
  eq(tabs(), 1)
  eq(read(L .. "/sub/b.php"), "remote b\n")
end)

test("a failed file stays in the list, with the error", function()
  four()
  vim.uv.fs_chmod(R .. "/sub/b.php", 292) -- 0444
  diff("sub")
  keys("X")
  answers = { 1 }
  keys("P")
  settle()
  assert(listed()[1]:find("^%[x%] changed b.php %(failed: .*Permission denied"), listed()[1])
  eq(#listed(), 2)
  expect_note("Pushed 2 files\nFailed:\nb.php")
end)

test("Enter shows two read-only copies, and q returns to the same line", function()
  four()
  diff("sub")
  keys("j<CR>")
  eq(tabs(), 3)
  eq(lines(), { "remote c" })
  eq(vim.bo.modifiable, false)
  assert(vim.wo.diff and vim.wo.winbar:find("REMOTE"), "remote is on the left")
  vim.cmd("wincmd l")
  eq(lines(), { "local c" })
  eq(vim.bo.modifiable, false)
  keys("q")
  eq(tabs(), 2)
  eq(vim.api.nvim_win_get_cursor(0)[1], 5)
  keys("j<CR>") -- only local
  eq(lines(), { "only here" })
  eq(#vim.api.nvim_tabpage_list_wins(0), 1)
  keys("q")
  keys("j<CR>") -- only remote
  eq(lines(), { "only there" })
  keys("q")
  eq(#listed(), 4)
end)

test("r compares again and clears the checks", function()
  four()
  diff("sub")
  keys("X")
  write(R .. "/sub/b.php", "local b\n")
  write(R .. "/sub/extra.php", "a colleague, just now\n")
  keys("r")
  settle()
  eq(listed(), { "[ ] changed deep/c.php", "[ ] only remote extra.php", "[ ] only local new.php", "[ ] only remote old dir/old.php" })
  vim.fn.delete(R .. "/sub", "rf")
  vim.fn.system({ "cp", "-R", L .. "/sub", R .. "/sub" })
  keys("r")
  settle()
  eq(tabs(), 1)
  expect_note("Same as remote")
end)

test("closing the list deletes the downloaded copies, also with :q", function()
  for _, close in ipairs({ "q", ":q<CR>", ":tabclose<CR>" }) do
    four()
    local before = vim.fn.glob(vim.fs.dirname(vim.fn.tempname()) .. "/*", false, true)
    diff("sub")
    eq(#vim.fn.glob(vim.fs.dirname(vim.fn.tempname()) .. "/*", false, true), #before + 1)
    keys(close)
    vim.wait(20)
    eq(vim.fn.glob(vim.fs.dirname(vim.fn.tempname()) .. "/*", false, true), before, close)
    eq(tabs(), 1)
  end
end)

test("push sends what is on disk, and the question mentions unsaved edits", function()
  four()
  open("sub/b.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  diff("sub/b.php")
  keys("x")
  answers = { 1 }
  keys("P")
  settle()
  expect_question("1 has unsaved edits, which will not be sent")
  eq(read(R .. "/sub/b.php"), "local b\n")
end)

test("compare paths: %, remote only, missing, outside, ignored, empty, whole project", function()
  four()
  open("sub/b.php")
  diff("%")
  eq(listed(), { "[ ] changed b.php" })
  keys("q")
  diff("sub/old dir")
  eq(listed(), { "[ ] only remote old.php" })
  keys("q")
  diff("sub/old\\ dir/old.php")
  eq(listed(), { "[ ] only remote old.php" })
  keys("q")
  diff(".")
  eq(#listed(), 4)
  eq(listed()[1], "[ ] changed sub/b.php")
  keys("q")
  diff("sub/same.php")
  expect_note("Same as remote")
  diff("nothing")
  expect_note("not found, local or remote: nothing")
  for _, outside in ipairs({ "../", "sub/../../x", "/etc" }) do
    notes = {}
    diff(outside)
    expect_note("must be inside Neovim's current directory")
  end
  diff(".vscode")
  expect_note("ignore list")
  local before = #notes
  diff("")
  eq(#notes, before)
  eq(tabs(), 1)
end)

test("a folder that is only local can be pushed", function()
  fresh()
  write(L .. "/fresh/one/f.php", "f\n")
  open("a.php")
  diff("fresh")
  eq(listed(), { "[ ] only local one/f.php" })
  keys("x")
  answers = { 1 }
  keys("P")
  settle()
  eq(read(R .. "/fresh/one/f.php"), "f\n")
end)

test("unusual file names survive a compare", function()
  fresh()
  for _, name in ipairs(ODD_NAMES) do write(R .. "/odd [x]/" .. name, "remote " .. name) end
  write(R .. "/odd [x]/dir é/f.php", "x")
  open("a.php")
  diff("odd [x]")
  eq(#listed(), #ODD_NAMES + 1)
  keys("X")
  answers = { 1 }
  keys("p")
  settle()
  for _, name in ipairs(ODD_NAMES) do eq(read(L .. "/odd [x]/" .. name), "remote " .. name, name) end
  eq(read(L .. "/odd [x]/dir é/f.php"), "x")
end)

test("more than 200 remote files: asks first, and all arrive", function()
  fresh()
  for i = 1, 230 do write(("%s/many/f%03d.txt"):format(R, i), "file " .. i) end
  open("a.php")
  answers = { 2 }
  diff("many")
  expect_question("Download 230 remote files")
  eq(tabs(), 1)
  answers = { 1, 1 }
  diff("many")
  keys("X")
  keys("p")
  settle()
  for i = 1, 230 do eq(read(("%s/many/f%03d.txt"):format(L, i)), "file " .. i) end
  expect_note("Pulled 230 files")
end)

test("compare never reads or writes through a link that leaves the project", function()
  fresh()
  local outside = WORK .. "/target" .. n
  write(outside .. "/f.php", "outside\n")
  vim.uv.fs_symlink(outside, L .. "/sub/link")
  write(R .. "/sub/link/f.php", "from the remote\n")
  write(R .. "/sub/link/g.php", "from the remote\n")
  open("a.php")
  diff("sub")
  keys("X")
  answers = { 1 }
  keys("p")
  settle()
  eq(read(outside .. "/f.php"), "outside\n")
  eq(read(outside .. "/g.php"), nil)
  diff("sub/link")
  expect_note("must be inside Neovim's current directory")
end)

test("the key hints fit the window", function()
  four()
  diff("sub")
  for _, width in ipairs({ 120, 90, 75, 45 }) do
    vim.o.columns = width
    vim.api.nvim_exec_autocmds("VimResized", {})
    local bar = vim.wo.winbar
    vim.o.columns = 120
    assert(#bar <= width and bar:find("p ", 1, true) and bar:find("P ", 1, true), width .. ": " .. bar)
  end
end)

test("the command line completes commands and local paths", function()
  fresh()
  write(L .. "/pay roll/x y.php", "x")
  write(L .. "/pay roll/debug.log", "x")
  open("a.php")
  local function complete(text) return vim.fn.getcompletion("SftpSync " .. text, "cmdline") end
  eq(complete("pu"), { "push", "pull" })
  eq(complete("diff "), { "a.php", "pay\\ roll/", "sub/" })
  eq(complete("diff su"), { "sub/" })
  eq(complete("diff sub/"), { "sub/b.php" })
  eq(complete("diff pay\\ roll/"), { "pay\\ roll/x\\ y.php" })
  eq(complete("diff ../"), {})
  eq(complete("push "), {})
end)

-- the log --------------------------------------------------------------------------------------------------

test("the log has one line for each push and pull, without the server's name", function()
  four()
  os.remove(log.path())
  save("a.php", "x")
  settle()
  write(R .. "/a.php", "remote\n")
  answers = { 1, 1 }
  vim.cmd("SftpSync pull")
  settle()
  diff("sub/new.php")
  keys("x")
  keys("P")
  settle()
  config({ port = 1 })
  state.set_trust(project_of.find(L), "yes")
  save("a.php", "y")
  settle()
  local all = log_lines()
  eq(#all, 4)
  for i, expected in ipairs({ "PUSH  ok      write    ", "PULL  ok      key      ", "PUSH  ok      compare  ", "PUSH  failed  write    " }) do
    assert(all[i]:match("^%d+%-%d%d%-%d%d %d%d:%d%d:%d%d  (.*)"):find(expected, 1, true) == 1, all[i])
  end
  assert(all[1]:find(vim.fn.fnamemodify(L .. "/a.php", ":~"), 1, true), all[1])
  assert(all[4]:find("Connection refused", 1, true) and not all[4]:find("127.0.0.1", 1, true), all[4])
  vim.cmd("SftpSync log")
  eq(vim.api.nvim_win_get_cursor(0)[1], 4)
  eq(vim.bo.modifiable, false)
end)

test("the log keeps the newest 100 lines when it is full", function()
  fresh()
  local old = {}
  for i = 1, 11000 do old[i] = ("old line %05d "):format(i) .. ("x"):rep(90) end
  require("sftp-sync.util").write_private(log.path(), table.concat(old, "\n") .. "\n")
  save("a.php", "x")
  settle()
  local all = log_lines()
  eq(#all, 101)
  eq(all[1], old[10901])
  eq(all[100], old[11000])
  assert(all[101]:find("PUSH", 1, true))
end)

test("a log that cannot be written does not stop a push", function()
  fresh()
  os.remove(log.path())
  vim.fn.mkdir(log.path(), "p")
  save("a.php", "x")
  settle()
  save("a.php", "y")
  settle()
  vim.fn.delete(log.path(), "rf")
  eq(read(R .. "/a.php"), "y\n")
  eq(#notes, 1)
  expect_note("The log cannot be written")
end)

-- small parts ----------------------------------------------------------------------------------------------

test("ignore rules", function()
  local ignored = require("sftp-sync.ignore").compile({
    "node_modules", "*.log", "/dist", "docs/*.txt", "a/**/z", "cache/", "!keep.log", "./top", "we[ir]d", "# comment", "**/deep.js",
  })
  for path, expected in pairs({
    ["node_modules/x/y.js"] = true, ["a/node_modules/b"] = true, ["my_node_modules/b"] = false,
    ["x.log"] = true, ["d/x.log"] = true, ["keep.log"] = false, ["dist/a"] = true, ["sub/dist/a"] = false,
    ["docs/a.txt"] = true, ["docs/x/a.txt"] = false, ["a/z"] = true, ["a/b/c/z"] = true, ["cache/f"] = true, ["cache"] = false,
    ["top"] = true, ["sub/top"] = false, ["weid"] = true, ["wed"] = false, ["deep.js"] = true, ["q/w/deep.js"] = true, ["plain.php"] = false,
  }) do eq(ignored(path), expected, path) end
end)

test("sftp.json: accepted and refused settings", function()
  fresh()
  local function try(changes, text)
    local ok, result = pcall(project_of.parse, text or vim.json.encode(vim.tbl_extend("force", { host = "h.example", remotePath = "/srv/app/" }, changes)), L)
    return ok and result or result.message
  end
  eq(try({}).remote, "/srv/app")
  eq(try({}, '{ // comment\n "host": "h.example", "remotePath": "/srv", "ignore": ["a",], }').host, "h.example")
  eq(try({ profiles = { dev = { host = "dev.example" } }, defaultProfile = "dev" }).host, "dev.example")
  for _, bad in ipairs({
    { host = "-oProxyCommand=x" }, { host = "a b" }, { username = "-x" }, { username = "a;b" }, { remotePath = "/" }, { remotePath = "rel" },
    { remotePath = "/srv/../etc" }, { remotePath = "/srv\nrm x" }, { protocol = "ftp" }, { port = "22" }, { port = 70000 }, { context = "../.." }, { hop = {} },
  }) do eq(type(try(bad)), "string", vim.inspect(bad)) end
end)

test("config_file: another name or folder, never pushed, and a bad path is refused", function()
  for _, name in ipairs({ ".sftp.json", "sftp.json", "conf/dev/sftp.json" }) do
    fresh()
    write(L .. "/" .. name, read(L .. "/.vscode/sftp.json") .. "\n")
    vim.fn.delete(L .. "/.vscode", "rf")
    notes = {}
    plugin.setup({ config_file = "./" .. name })
    eq(notes, {})
    local ok, err = pcall(function()
      local project = project_of.find(L .. "/sub/b.php")
      eq(project.root, L)
      state.set_trust(project, "yes")
      save("sub/b.php", "pushed with " .. name)
      vim.cmd("edit " .. L .. "/" .. name)
      vim.cmd("silent write!")
      settle()
      eq(read(R .. "/sub/b.php"), "pushed with " .. name .. "\n")
      eq(vim.uv.fs_stat(R .. "/" .. name), nil, "the config file stays local")
      diff(".")
      expect_note("Same as remote")
      for _, bad in ipairs({ "", ".", "../sftp.json", "/etc/sftp.json", "~/sftp.json", 5 }) do
        notes = {}
        plugin.setup({ config_file = bad })
        expect_note("config_file must be")
        eq(plugin.is_on(), false)
      end
    end)
    plugin.setup({ config_file = ".vscode/sftp.json" })
    if not ok then error(err, 0) end
    eq(project_of.find(), nil, "the default does not find it")
  end
end)

test("leaving Neovim waits for the push", function()
  fresh()
  local script = WORK .. "/leave.lua"
  write(script, ([[
    vim.opt.rtp:prepend(%q)
    require("sftp-sync").setup({ ssh_options = { "StrictHostKeyChecking=no", "UserKnownHostsFile=%s/known_hosts", "IdentitiesOnly=yes" } })
    vim.cmd("edit %s/a.php")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "saved while leaving" })
    vim.cmd("wq")
  ]]):format(PLUGIN, WORK, L))
  local result = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-S", script }, { cwd = L, text = true, timeout = 30000 }):wait()
  eq(result.code, 0, result.stderr)
  eq(read(R .. "/a.php"), "saved while leaving\n")
end)

test("nothing private is readable for other users", function()
  fresh()
  save("a.php", "x")
  settle()
  for name, kind in vim.fs.dir(state.dir(), { depth = math.huge }) do
    local mode = vim.uv.fs_stat(state.dir() .. "/" .. name).mode
    eq(bit.band(mode, 63), 0, kind .. " " .. name)
  end
end)

-- run ------------------------------------------------------------------------------------------------------

local failed, ran = 0, 0
for _, t in ipairs(tests) do
  if FILTER == "" or t.name:find(FILTER, 1, true) then
    ran = ran + 1
    notes, answers, questions, echoes = {}, {}, {}, {}
    local started = vim.uv.hrtime()
    local ok, err = xpcall(t.fn, debug.traceback)
    if ok and #answers > 0 then ok, err = false, "a question was not asked" end
    pcall(settle)
    vim.cmd("silent! tabonly! | silent! only! | silent! %bwipeout!")
    io.stdout:write(("%s %s (%d ms)\n"):format(ok and "ok  " or "FAIL", t.name, (vim.uv.hrtime() - started) / 1e6))
    if not ok then
      failed = failed + 1
      io.stdout:write("     " .. tostring(err):gsub("\n", "\n     ") .. "\n")
    end
  end
end
io.stdout:write(("\n%d tests, %d failed\n"):format(ran, failed))
io.stdout:flush()
vim.cmd(failed == 0 and ran > 0 and "qall!" or "cquit!")
