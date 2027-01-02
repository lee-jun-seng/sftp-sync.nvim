-- Turns the plugin on in a directory that has the config file, and off everywhere else.
-- This file stays small: the rest is loaded only when the plugin turns on.
local config = require("sftp-sync.config")
local M = {}

local KEYS = {
  push = { "<Cmd>SftpSync push<CR>", "Push this file (local -> remote)" },
  pull = { "<Cmd>SftpSync pull<CR>", "Pull this file (remote -> local)" },
  diff = { ":SftpSync diff ", "Compare a file or folder with remote" },
  toggle = { "<Cmd>SftpSync toggle<CR>", "Toggle push on write" },
}
local NAMES = { "push", "pull", "diff", "toggle", "log", "forget_approval", "reload" }

local is_on, usable = false, false
local mapped = {} -- lhs -> description

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "sftp-sync" })
end

local function turn_on()
  local main = require("sftp-sync.main")
  main.start()
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = vim.api.nvim_create_augroup("sftp-sync-write", { clear = true }),
    callback = function(args)
      if vim.bo[args.buf].buftype == "" then main.on_write(args.match) end
    end,
  })
  for name, lhs in pairs(config.options.keys) do
    if lhs and KEYS[name] then
      vim.keymap.set("n", lhs, KEYS[name][1], { desc = KEYS[name][2] })
      mapped[lhs] = KEYS[name][2]
    end
  end
  is_on = true
end

local function turn_off()
  vim.api.nvim_create_augroup("sftp-sync-write", { clear = true })
  for lhs, desc in pairs(mapped) do
    -- leave a key alone that somebody mapped again meanwhile
    if vim.fn.maparg(lhs, "n", false, true).desc == desc then pcall(vim.keymap.del, "n", lhs) end
  end
  mapped, is_on = {}, false
end

--- Look for the config file once, and turn on or off.
local function check()
  local found = usable and config.exists()
  if found and not is_on then turn_on() elseif not found and is_on then turn_off() end
end

function M.is_on() return is_on end

--- True when no push, pull or compare is running.
function M.idle()
  return not package.loaded["sftp-sync.main"] or require("sftp-sync.main").idle()
end

local function off_message()
  return ("sftp-sync is off: no %s in %s"):format(config.file, vim.fn.fnamemodify(vim.fn.getcwd(), ":~"))
end

-- For other plugins, such as a file explorer. The path is a full path.
for _, name in ipairs({ "push", "pull", "diff" }) do
  M[name] = function(path)
    if not is_on then return notify(off_message(), vim.log.levels.WARN) end
    require("sftp-sync.main")[name](path)
  end
end

local function run(args)
  local name, rest = args.args:match("^(%S+)%s*(.-)%s*$")
  if name == "reload" then
    check()
    notify(is_on and "sftp-sync is on" or off_message())
  elseif not vim.list_contains(NAMES, name) then
    notify("SftpSync: use one of " .. table.concat(NAMES, ", "), vim.log.levels.ERROR)
  elseif not is_on then
    notify(off_message(), vim.log.levels.WARN)
  else
    require("sftp-sync.main").commands[name]((rest:gsub("\\ ", " ")))
  end
end

local function complete(lead, line, pos)
  local typed = line:sub(1, pos):match("SftpSync!?%s+diff%s+(.*)$")
  if not typed then
    if line:sub(1, pos):match("SftpSync!?%s+%S+%s") then return {} end
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, is_on and NAMES or { "reload" })
  end
  if not is_on then return {} end
  -- Neovim replaces only the last word, and a path can hold spaces
  local path = typed:gsub("\\ ", " ")
  return vim.tbl_map(function(found)
    return lead .. found:sub(#path + 1):gsub(" ", "\\ ")
  end, require("sftp-sync.main").complete_path(path))
end

function M.setup(opts)
  turn_off()
  local ok, err = pcall(config.set, opts)
  usable = ok
  if not ok then notify(type(err) == "table" and err.message or tostring(err), vim.log.levels.ERROR) end
  for name in pairs(config.options.keys) do
    if not KEYS[name] then
      notify(("Unknown name in keys: %s. Use push, pull, diff or toggle"):format(name), vim.log.levels.WARN)
    end
  end

  vim.api.nvim_create_user_command("SftpSync", run, {
    nargs = "*", desc = "Sync files with the project's SFTP server", complete = complete,
  })
  -- also fires when a window or tab with its own directory becomes the current one
  vim.api.nvim_create_autocmd("DirChanged", {
    group = vim.api.nvim_create_augroup("sftp-sync", { clear = true }),
    callback = check,
  })
  check()
end

return M
