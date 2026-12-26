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

vim.o.swapfile, vim.o.columns, vim.o.lines, vim.o.hidden = false, 120, 40, true
local plugin = require("sftp-sync")
plugin.setup({
  ssh_options = { "StrictHostKeyChecking=no", "UserKnownHostsFile=" .. WORK .. "/known_hosts", "IdentitiesOnly=yes", "LogLevel=ERROR" },
  connect_timeout = 3,
})
local sync, state = require("sftp-sync.sync"), require("sftp-sync.state")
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
local function settle()
  if not vim.wait(20000, sync.idle, 5) then error("still busy after 20 seconds", 2) end
  vim.wait(30)
  if not vim.wait(20000, sync.idle, 5) then error("still busy after 20 seconds", 2) end
end

local n, L, R = 0, nil, nil -- local folder, folder on the "server"
local function git(...)
  local result = vim.system({ "git", "-C", L, ... }, { text = true }):wait()
  if result.code ~= 0 then error("git " .. table.concat({ ... }, " ") .. ": " .. result.stderr, 2) end
  return vim.trim(result.stdout)
end
local function commit(msg)
  git("add", "-A")
  git("commit", "-q", "-m", msg or "change")
end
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
  if opts.git ~= false then
    git("init", "-q", "-b", "main")
    write(L .. "/.gitignore", ".vscode/\nsecret.txt\n")
    write(L .. "/a.php", "<?php\necho 1;\n")
    write(L .. "/sub/b.php", "<?php\necho 2;\n")
    commit("first")
    for _, file in ipairs({ ".gitignore", "a.php", "sub/b.php" }) do write(R .. "/" .. file, read(L .. "/" .. file)) end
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

-- saving ---------------------------------------------------------------------------------------------------

test("save uploads a changed file", function()
  fresh()
  save("a.php", "<?php\necho 'new';")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 'new';\n")
  eq(notes, {})
  eq(echoes, { "Uploaded a.php" })
  save("a.php", "second")
  settle()
  eq(read(R .. "/a.php"), "second\n")
end)

test("save uploads a new file in new folders, readable for the web server", function()
  fresh()
  save("x/y/z/new.php", "hello")
  settle()
  eq(read(R .. "/x/y/z/new.php"), "hello\n")
  eq(bit.band(vim.uv.fs_stat(R .. "/x/y/z/new.php").mode, 292), bit.band(vim.uv.fs_stat(L .. "/x/y/z/new.php").mode, 292), "read bits")
end)

test("save keeps the server file's permissions, and a link on the server stays a link", function()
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

test("many quick saves end with the last version", function()
  fresh()
  for i = 1, 15 do
    save("a.php", "version " .. i)
    vim.wait(i % 3 * 15)
  end
  settle()
  eq(read(R .. "/a.php"), "version 15\n")
  eq(notes, {})
end)

test("save stops when somebody changed the server's copy", function()
  fresh()
  write(R .. "/a.php", "colleague's work\n")
  save("a.php", "mine")
  settle()
  eq(read(R .. "/a.php"), "colleague's work\n")
  expect_note("somebody changed a.php on the server")
  eq(#vim.api.nvim_list_tabpages(), 2, "the diff opens")
  eq(lines(), { "colleague's work" })
  keys("q")
  eq(#vim.api.nvim_list_tabpages(), 1)
  notes = {}
  save("a.php", "mine again") -- reported again, but the tab does not open a second time
  settle()
  eq(read(R .. "/a.php"), "colleague's work\n")
  expect_note("somebody changed a.php on the server")
  eq(#vim.api.nvim_list_tabpages(), 1)
end)

test("save stops when a colleague changes the file after my upload", function()
  fresh()
  save("a.php", "mine 1")
  settle()
  write(R .. "/a.php", "colleague\n")
  save("a.php", "mine 2")
  settle()
  eq(read(R .. "/a.php"), "colleague\n")
end)

test("save stops when somebody deleted the file on the server", function()
  fresh()
  save("a.php", "mine 1")
  settle()
  vim.uv.fs_unlink(R .. "/a.php")
  save("a.php", "mine 2")
  settle()
  eq(read(R .. "/a.php"), nil)
  expect_note("somebody deleted a.php on the server")
  answers = { 1 }
  vim.cmd("SftpSync upload")
  settle()
  eq(read(R .. "/a.php"), "mine 2\n")
end)

test("the conflict window does not open while the user types or looks at another file", function()
  fresh()
  write(R .. "/a.php", "colleague\n")
  save("a.php", "mine")
  open("sub/b.php")
  settle()
  eq(#vim.api.nvim_list_tabpages(), 1)
  expect_note("somebody changed a.php")
end)

test("an older committed version on the server is safe to replace, an unknown one is not", function()
  fresh()
  write(L .. "/a.php", "version 2\n")
  commit()
  write(L .. "/a.php", "version 3\n")
  commit() -- the server still has version 1
  save("a.php", "version 4")
  settle()
  eq(read(R .. "/a.php"), "version 4\n")
end)

test("a newer commit that is not on this branch counts as somebody's work", function()
  fresh()
  git("checkout", "-q", "-b", "colleague")
  write(L .. "/a.php", "theirs\n")
  commit()
  git("checkout", "-q", "main")
  write(R .. "/a.php", "theirs\n")
  save("a.php", "mine")
  settle()
  eq(read(R .. "/a.php"), "theirs\n")
end)

test("a file with the same name but no known history is not overwritten", function()
  fresh()
  write(R .. "/new.php", "colleague made this\n")
  save("new.php", "I made this too")
  settle()
  eq(read(R .. "/new.php"), "colleague made this\n")
end)

test("gitignored files with unusual names are not sent; tracked ones are", function()
  fresh()
  write(L .. "/.gitignore", ".vscode/\n*.local\n")
  write(L .. "/tracked.local", "x\n")
  git("add", "-A", "-f")
  git("rm", "-r", "-q", "--cached", ".vscode")
  git("commit", "-q", "-m", "x")
  save("[a] b.local", "private")
  save("tracked.local", "public")
  settle()
  eq(vim.uv.fs_stat(R .. "/[a] b.local"), nil)
  eq(read(R .. "/tracked.local"), "public\n")
end)

test("another worktree inside the project folder is not sent", function()
  fresh()
  git("worktree", "add", "-q", "-b", "other", L .. "/wt")
  save("wt/a.php", "other task")
  settle()
  eq(vim.uv.fs_stat(R .. "/wt"), nil)
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
end)

test("a name typed in the wrong case does not create a second file", function()
  fresh()
  if not vim.uv.fs_stat(L .. "/A.PHP") then return end -- only on a file system that ignores case
  save("A.PHP", "typed in capitals")
  settle()
  eq(vim.fn.sort(vim.fn.readdir(R)), { ".gitignore", "a.php", "sub" })
  eq(read(R .. "/a.php"), "typed in capitals\n")
end)

test("ignored, private and gitignored files are never sent on save", function()
  fresh()
  save("debug.log", "x")
  save("build/out.js", "x")
  save("secret.txt", "x")
  save(".vscode/other.json", "{}")
  save(".claude/settings.local.json", "{}")
  settle()
  for _, rel in ipairs({ "debug.log", "build/out.js", "secret.txt", ".vscode", ".claude" }) do
    eq(vim.uv.fs_stat(R .. "/" .. rel), nil, rel)
  end
  eq(notes, {})
end)

test("projects without sftp.json are not affected", function()
  fresh()
  local other = WORK .. "/plain" .. n
  write(other .. "/f.txt", "x\n")
  vim.cmd("edit " .. other .. "/f.txt")
  vim.cmd("silent write!")
  settle()
  eq(notes, {})
  eq(questions, {})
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

test("the first save asks for approval; no means nothing is sent", function()
  local project = fresh({ trust = false })
  answers = { 2 }
  save("a.php", "one")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  save("a.php", "two") -- not asked again in this session
  settle()
  eq(#questions, 1)
  assert(questions[1]:find(R, 1, true), "the question names the server folder")
  answers = { 1 }
  vim.cmd("SftpSync upload")
  settle()
  eq(read(R .. "/a.php"), "two\n")
  eq(state.trust(project), "yes")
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

test("upload on save can be turned off, in the plugin and in sftp.json", function()
  fresh()
  vim.cmd("SftpSync toggle")
  save("a.php", "x")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  vim.cmd("SftpSync toggle")
  fresh({ config = { uploadOnSave = false } })
  save("a.php", "x")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
end)

test("unusual file names work and do not touch their neighbours", function()
  fresh()
  local names = { "[id].php", "sp ace.php", "a*b.php", "a'b\"c.php", "back\\slash.php", "#x.php", "-dash.php", "é.php", "$HOME;x.php", "{a,b}.php", "q?.php", "%d.php" }
  write(R .. "/i.php", "decoy")
  write(R .. "/aXb.php", "decoy")
  local jobs = {}
  for _, name in ipairs(names) do
    write(L .. "/" .. name, "content of " .. name)
    jobs[#jobs + 1] = { rel = name }
  end
  local project = project_of.find(L)
  run_async(function() return sync.send(project, jobs) end)
  for _, name in ipairs(names) do eq(read(R .. "/" .. name), "content of " .. name, name) end
  for _, name in ipairs(names) do vim.uv.fs_unlink(L .. "/" .. name) end
  for _, job in ipairs(jobs) do job.delete = true end
  local results = run_async(function() return sync.send(project, jobs) end)
  for _, name in ipairs(names) do
    eq(results[name].status, "deleted", name)
    eq(read(R .. "/" .. name), nil, name)
  end
  eq(read(R .. "/i.php") .. read(R .. "/aXb.php"), "decoydecoy")
end)

test("binary, empty and large files arrive unchanged", function()
  local project = fresh()
  local files = { ["bin.dat"] = "\0\1\255\r\n\0x", ["empty.txt"] = "", ["big.dat"] = ("0123456789abcdef"):rep(200000) }
  local jobs = {}
  for rel, data in pairs(files) do
    write(L .. "/" .. rel, data)
    jobs[#jobs + 1] = { rel = rel }
  end
  run_async(function() return sync.send(project, jobs) end)
  for rel, data in pairs(files) do assert(read(R .. "/" .. rel) == data, rel) end
end)

-- problems -------------------------------------------------------------------------------------------------

test("a server that does not answer gives a clear error", function()
  fresh({ config = { port = 1 } })
  save("a.php", "x")
  settle()
  expect_note("Upload of a.php failed")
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

test("the comparison's key hints fit on a narrow screen", function()
  fresh()
  write(R .. "/a.php", "server\n")
  vim.o.columns = 50
  open("a.php")
  vim.cmd("SftpSync download")
  settle()
  local bar, width = vim.wo.winbar, vim.api.nvim_win_get_width(0)
  vim.o.columns = 120
  assert(#bar <= width, bar)
  for _, hint in ipairs({ "a take", "o send", "q close" }) do assert(bar:find(hint, 1, true), bar) end
end)

test("a missing server folder is an error, and is not created", function()
  fresh()
  vim.fn.delete(R, "rf")
  save("a.php", "x")
  settle()
  expect_note("failed")
  eq(vim.uv.fs_stat(R), nil)
end)

test("a file that the server refuses gives an error, and the others still arrive", function()
  local project = fresh()
  vim.uv.fs_chmod(R .. "/a.php", 292) -- 0444
  write(L .. "/a.php", "new a")
  write(L .. "/sub/b.php", "new b")
  local results = run_async(function() return sync.send(project, { { rel = "a.php" }, { rel = "sub/b.php" } }) end)
  eq(results["a.php"].status, "error")
  assert(results["a.php"].error:find("Permission denied", 1, true), results["a.php"].error)
  eq(results["sub/b.php"].status, "uploaded")
  eq(read(R .. "/sub/b.php"), "new b")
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

test("an upload that broke off can be repeated", function()
  local project = fresh()
  write(L .. "/a.php", "a long new version of the file")
  state.start_upload(project, "a.php", "a long new version of the file")
  write(R .. "/a.php", "a long new ver") -- only the first part arrived
  local results = run_async(function() return sync.send(project, { { rel = "a.php" } }) end)
  eq(results["a.php"].status, "uploaded")
  eq(read(R .. "/a.php"), "a long new version of the file")
end)

-- the windows ----------------------------------------------------------------------------------------------

test("conflict window: send mine, with a backup of the server's copy", function()
  local project = fresh()
  write(R .. "/a.php", "colleague\n")
  save("a.php", "mine")
  settle()
  answers = { 1 }
  keys("o")
  settle()
  eq(read(R .. "/a.php"), "mine\n")
  eq(#vim.api.nvim_list_tabpages(), 1)
  local backups = vim.fn.glob(state.dir() .. "/backups/" .. project.id:sub(1, 12) .. "/*server*", false, true)
  eq(#backups, 1)
  eq(read(backups[1]), "colleague\n")
end)

test("conflict window: cancel changes nothing", function()
  fresh()
  write(R .. "/a.php", "colleague\n")
  save("a.php", "mine")
  settle()
  answers = { 2, 2 }
  keys("o")
  keys("a")
  settle()
  eq(read(R .. "/a.php"), "colleague\n")
  eq(read(L .. "/a.php"), "mine\n")
end)

test("conflict window: refuses when the server's copy changed again meanwhile", function()
  fresh()
  write(R .. "/a.php", "colleague 1\n")
  save("a.php", "mine")
  settle()
  write(R .. "/a.php", "colleague 2\n")
  answers = { 1 }
  keys("o")
  settle()
  eq(read(R .. "/a.php"), "colleague 2\n")
  expect_note("changed on the server again")
end)

test("conflict window: take the server's copy, with a backup of mine", function()
  local project = fresh()
  write(R .. "/a.php", "colleague\n")
  save("a.php", "mine")
  settle()
  answers = { 1 }
  keys("a")
  settle()
  eq(read(L .. "/a.php"), "colleague\n")
  open("a.php")
  eq(lines(), { "colleague" })
  local backups = vim.fn.glob(state.dir() .. "/backups/" .. project.id:sub(1, 12) .. "/*local*", false, true)
  eq(read(backups[1]), "mine\n")
  notes = {}
  save("a.php", "built on the colleague's version") -- now it is known, so it uploads
  settle()
  eq(read(R .. "/a.php"), "built on the colleague's version\n")
end)

test("download shows a diff, and replaces only after a yes", function()
  fresh()
  write(R .. "/a.php", "server\n")
  open("a.php")
  vim.cmd("SftpSync download")
  settle()
  eq(#vim.api.nvim_list_tabpages(), 2)
  eq(read(L .. "/a.php"), "<?php\necho 1;\n")
  answers = { 1 }
  keys("a")
  settle()
  eq(read(L .. "/a.php"), "server\n")
end)

test("download refuses to replace a file with unsaved changes", function()
  fresh()
  write(R .. "/a.php", "server\n")
  open("a.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  vim.cmd("SftpSync download")
  settle()
  keys("a")
  settle()
  eq(read(L .. "/a.php"), "<?php\necho 1;\n")
  expect_note("Save or undo your changes")
end)

test("download of a file that is not on the server, or is the same", function()
  fresh()
  open("a.php")
  vim.cmd("SftpSync download")
  settle()
  expect_note("is the same on the server")
  vim.uv.fs_unlink(R .. "/a.php")
  vim.cmd("SftpSync download")
  settle()
  expect_note("is not on the server")
end)

-- sync all -------------------------------------------------------------------------------------------------

local function plan(project)
  local out = {}
  local items = run_async(function() return (sync.plan(project)) end)
  for _, item in ipairs(items) do out[item.rel] = item.action .. (item.selected and "+" or "") end
  return out
end

test("sync sends new, changed, renamed and deleted files, also committed ones", function()
  local project = fresh()
  write(L .. "/c.php", "c\n")
  commit()
  write(R .. "/c.php", "c\n")
  git("checkout", "-q", "-b", "feature")
  write(L .. "/committed.php", "from claude\n")
  commit()
  write(L .. "/a.php", "changed\n")
  write(L .. "/new folder/n.php", "new\n")
  git("mv", "sub/b.php", "sub/renamed.php")
  vim.uv.fs_unlink(L .. "/c.php")
  write(L .. "/x.log", "ignored\n")
  eq(plan(project), {
    ["committed.php"] = "new+", ["a.php"] = "change+", ["new folder/n.php"] = "new+",
    ["sub/b.php"] = "delete+", ["sub/renamed.php"] = "new+", ["c.php"] = "delete+",
  })
  open("a.php")
  vim.cmd("SftpSync")
  settle()
  eq(vim.bo.filetype, "sftp-sync")
  eq(#lines(), 6)
  eq(read(R .. "/c.php"), "c\n", "nothing happens before the answer")
  keys("y")
  settle()
  eq(read(R .. "/a.php"), "changed\n")
  eq(read(R .. "/new folder/n.php"), "new\n")
  eq(read(R .. "/committed.php"), "from claude\n")
  eq(read(R .. "/sub/renamed.php"), "<?php\necho 2;\n")
  eq(read(R .. "/sub/b.php"), nil)
  eq(read(R .. "/c.php"), nil)
  expect_note("Uploaded 4 files, deleted 2")
  eq(plan(project), {}, "a second sync has nothing to do")
end)

test("sync lists my commits since the closest main branch, not colleagues' commits", function()
  local project = fresh()
  git("config", "user.email", "test@example.invalid")
  local function theirs(rel, text)
    write(L .. "/" .. rel, text)
    git("add", "-A")
    git("-c", "user.email=colleague@example.invalid", "commit", "-q", "-m", "theirs", "--author", "C <colleague@example.invalid>")
  end
  git("update-ref", "refs/remotes/origin/production", "HEAD") -- the default branch is far behind
  git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/production")
  for i = 1, 3 do
    write(L .. "/old" .. i .. ".php", "already on main")
    commit()
  end
  git("update-ref", "refs/remotes/origin/main", "HEAD")
  git("checkout", "-q", "-b", "feature")
  git("branch", "-q", "-D", "main")
  theirs("theirs.php", "from a colleague")
  write(L .. "/mine.php", "my commit")
  write(L .. "/a.php", "changed, then changed back")
  commit()
  write(L .. "/a.php", "<?php\necho 1;\n")
  commit()
  eq(plan(project), { ["mine.php"] = "new+" })
end)

test("sync: cancel does nothing, and x leaves a file out", function()
  fresh()
  write(L .. "/a.php", "changed\n")
  write(L .. "/z.php", "new\n")
  open("sub/b.php")
  vim.cmd("SftpSync sync")
  settle()
  keys("q")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  vim.cmd("SftpSync sync")
  settle()
  keys("x") -- a.php is the first line
  keys("y")
  settle()
  eq(read(R .. "/a.php"), "<?php\necho 1;\n")
  eq(read(R .. "/z.php"), "new\n")
end)

test("sync never overwrites or deletes a colleague's change", function()
  local project = fresh()
  write(L .. "/a.php", "mine\n")
  write(R .. "/a.php", "colleague\n")
  vim.uv.fs_unlink(L .. "/sub/b.php")
  write(R .. "/sub/b.php", "colleague too\n")
  write(L .. "/ok.php", "fine\n")
  eq(plan(project), { ["a.php"] = "conflict", ["sub/b.php"] = "conflict", ["ok.php"] = "new+" })
  open("ok.php")
  vim.cmd("SftpSync")
  settle()
  keys("ggx") -- conflicts cannot be selected
  keys("y")
  settle()
  eq(read(R .. "/a.php"), "colleague\n")
  eq(read(R .. "/sub/b.php"), "colleague too\n")
  eq(read(R .. "/ok.php"), "fine\n")
end)

test("sync notices a change that happens while the list is open", function()
  fresh()
  write(L .. "/a.php", "mine\n")
  open("sub/b.php")
  vim.cmd("SftpSync")
  settle()
  write(R .. "/a.php", "colleague, just now\n")
  keys("y")
  settle()
  eq(read(R .. "/a.php"), "colleague, just now\n")
  expect_note("Not sent:")
end)

test("sync after a branch switch restores files, and does not preselect deletions", function()
  local project = fresh()
  git("checkout", "-q", "-b", "feature")
  save("a.php", "feature version")
  save("only-here.php", "feature")
  settle()
  commit()
  git("checkout", "-q", "main")
  eq(plan(project), { ["a.php"] = "change+", ["only-here.php"] = "delete" })
end)

test("a file that Git never knew stays on the server when it is deleted locally", function()
  local project = fresh()
  save("scratch.php", "x")
  settle()
  eq(read(R .. "/scratch.php"), "x\n")
  vim.uv.fs_unlink(L .. "/scratch.php")
  eq(plan(project), {})
  open("a.php")
  vim.cmd("SftpSync")
  settle()
  expect_note("Left on the server, because Git never knew them:\nscratch.php")
  eq(read(R .. "/scratch.php"), "x\n")
end)

test("sync works with more files than one group", function()
  fresh()
  for i = 1, 45 do write(("%s/many/f%02d.txt"):format(L, i), "file " .. i) end
  open("a.php")
  vim.cmd("SftpSync")
  settle()
  keys("y")
  settle()
  for i = 1, 45 do eq(read(("%s/many/f%02d.txt"):format(R, i)), "file " .. i) end
  expect_note("Uploaded 45 files")
end)

test("sync asks to save open files first", function()
  fresh()
  open("a.php")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  vim.cmd("SftpSync")
  settle()
  expect_note("Save these files first:\na.php")
end)

test("a project in a subfolder of the repository", function()
  local project = fresh()
  vim.fn.mkdir(R .. "/app", "p")
  vim.fn.delete(L .. "/.vscode", "rf")
  local top, server = L, R
  L, R = top .. "/app", server .. "/app"
  config()
  project = project_of.find(L)
  state.set_trust(project, "yes")
  write(top .. "/outside.php", "x\n")
  write(L .. "/in.php", "x\n")
  eq(plan(project), { ["in.php"] = "new+" })
end)

-- folders --------------------------------------------------------------------------------------------------

test("download a folder: takes new and changed files, protects uncommitted ones", function()
  fresh()
  write(L .. "/sub/c.php", "c\n")
  commit()
  write(L .. "/sub/c.php", "my unfinished work\n")
  write(R .. "/sub/b.php", "server b\n")
  write(R .. "/sub/c.php", "server c\n")
  write(R .. "/sub/deep/new.php", "server new\n")
  write(R .. "/sub/x.log", "ignored\n")
  open("a.php")
  vim.cmd("SftpSync download_folder sub")
  settle()
  eq(#lines(), 3)
  eq(read(L .. "/sub/b.php"), "<?php\necho 2;\n", "nothing happens before the answer")
  keys("y")
  settle()
  eq(read(L .. "/sub/b.php"), "server b\n")
  eq(read(L .. "/sub/deep/new.php"), "server new\n")
  eq(read(L .. "/sub/c.php"), "my unfinished work\n")
  eq(read(L .. "/sub/x.log"), nil)
end)

test("download a folder: never writes through a link that leaves the project", function()
  local project = fresh()
  local outside = WORK .. "/target" .. n
  write(outside .. "/f.php", "outside\n")
  vim.uv.fs_symlink(outside, L .. "/sub/link")
  write(R .. "/sub/link/f.php", "from the server\n")
  write(R .. "/sub/link/g.php", "from the server\n")
  eq(sync.local_file(project, "sub/link/f.php").special, "link")
  open("a.php")
  vim.cmd("SftpSync download_folder sub")
  settle()
  keys("y")
  settle()
  eq(read(outside .. "/f.php"), "outside\n")
  eq(read(outside .. "/g.php"), nil)
end)

test("download a folder: outside the project, missing, and the same", function()
  fresh()
  open("a.php")
  vim.cmd("SftpSync download_folder ../")
  settle()
  expect_note("must be inside the project")
  vim.cmd("SftpSync download_folder nothing-here")
  settle()
  expect_note("does not exist on the server")
  vim.cmd("SftpSync download_folder sub")
  settle()
  expect_note("This folder is the same on the server")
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
  fresh({ git = false })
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

test("leaving Neovim waits for the upload", function()
  fresh()
  local script = WORK .. "/leave.lua"
  write(script, ([[
    vim.opt.rtp:prepend(%q)
    require("sftp-sync").setup({ ssh_options = { "StrictHostKeyChecking=no", "UserKnownHostsFile=%s/known_hosts", "IdentitiesOnly=yes" } })
    vim.cmd("edit %s/a.php")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "saved while leaving" })
    vim.cmd("wq")
  ]]):format(vim.fn.getcwd(), WORK, L))
  local result = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-S", script }, { text = true, timeout = 30000 }):wait()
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
