local async = require("sftp-sync.async")
local util = require("sftp-sync.util")
local M = {}

local ns = vim.api.nvim_create_namespace("sftp-sync")

local function set_winbar(win, text)
  vim.wo[win][0].winbar = text:gsub("%%", "%%%%")
end

--- Wait until the user is in normal mode, so that a new tab or a question never catches their typing.
--- Runs inside async.run.
function M.wait_for_normal_mode()
  while vim.api.nvim_get_mode().mode ~= "n" do
    async.await(function(resume) vim.defer_fn(resume, 100) end)
  end
end

--- Like vim.fn.confirm, but clears the question, so that the next message does not wait for Enter.
function M.ask(question, choices, default)
  local answer = vim.fn.confirm(question, choices, default, "Question")
  vim.cmd("redraw")
  return answer
end

function M.confirm(question, yes)
  return M.ask(question, "&" .. yes .. "\n&Cancel", 2) == 1
end

-- A new tab that shows buf, without the empty buffer that "tabnew" makes.
local function open_tab(buf)
  vim.cmd("tabnew")
  local empty = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_buf(0, buf)
  if empty ~= buf and vim.api.nvim_buf_is_valid(empty) then vim.api.nvim_buf_delete(empty, { force = true }) end
  return vim.api.nvim_get_current_tabpage()
end

local function close_tab(tab, back_to)
  if not vim.api.nvim_tabpage_is_valid(tab) then return end
  if #vim.api.nvim_list_tabpages() == 1 then vim.cmd("tabnew") end
  vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(tab))
  if back_to and vim.api.nvim_tabpage_is_valid(back_to) then vim.api.nvim_set_current_tabpage(back_to) end
end

-- A read-only copy. It is loaded through a temporary file, so that Neovim detects the encoding and the line endings
-- in the same way for both sides.
local function copy_buffer(side, rel, data)
  local path = vim.fn.tempname()
  util.write_private(path, data)
  local buf = vim.fn.bufadd(path)
  vim.cmd("noautocmd call bufload(" .. buf .. ")")
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].buflisted = false
  vim.api.nvim_buf_set_name(buf, ("sftp-sync://%d/%s/%s"):format(buf, side, rel))
  vim.fn.delete(path)
  local filetype = vim.filetype.match({ filename = rel })
  if filetype then
    -- colours only: setting the filetype would start language servers for this copy
    if not pcall(vim.treesitter.start, buf, vim.treesitter.language.get_lang(filetype)) then
      vim.bo[buf].syntax = filetype
    end
  end
  return buf
end

--- Show two copies side by side, or one when the other does not exist. Nothing here can be changed.
function M.view(rel, remote, mine)
  for _, data in pairs({ remote or "", mine or "" }) do
    if data:find("\0", 1, true) then
      util.notify(rel .. " is not a text file, so it cannot be shown", vim.log.levels.WARN)
      return
    end
  end
  local back_to = vim.api.nvim_get_current_tabpage()
  local tab
  local function add(side, data)
    local buf = copy_buffer(side, rel, data)
    if tab then
      vim.cmd("rightbelow vertical sbuffer " .. buf)
    else
      tab = open_tab(buf)
    end
    local only = not (remote and mine) and " (only " .. side .. ")" or ""
    set_winbar(0, (" %s %s%s"):format(side:upper(), rel, only))
    vim.keymap.set("n", "q", function() close_tab(tab, back_to) end, { buffer = buf, nowait = true, desc = "SFTP: close" })
    if remote and mine then vim.cmd("diffthis") end
  end
  if remote then add("remote", remote) end
  if mine then add("local", mine) end
  vim.cmd("1wincmd w")
end

local HINTS = { -- the first one that fits is shown
  " x check | X check all | p pull (remote -> local) | P push (local -> remote) | Enter view diff | r refresh | q close",
  " x check | X all | p remote->local | P local->remote | Enter diff | r refresh | q close",
  " x check | X all | p pull | P push | Enter diff | r refresh | q close",
  " x X | p pull | P push | Enter | r | q",
}

local COLOURS = { ["changed"] = "DiagnosticInfo", ["only local"] = "DiagnosticOk", ["only remote"] = "DiagnosticWarn" }
local FIRST = 4 -- the line of the first file

--- The compare buffer, in its own tab.
--- opts: title, root, items, and the actions on_view(item), on_pull(items), on_push(items), on_refresh(), on_close().
--- Returns { update(items), close(), is_open() }.
function M.list(opts)
  local items, list = opts.items, {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].filetype = "sftp-sync"
  vim.b[buf].sftp_sync_root = opts.root
  vim.api.nvim_buf_set_name(buf, ("sftp-sync://%d/compare/%s"):format(buf, opts.title))

  local function render()
    local counts, checked = { changed = 0, ["only local"] = 0, ["only remote"] = 0 }, 0
    for _, item in ipairs(items) do
      counts[item.status] = counts[item.status] + 1
      if item.checked then checked = checked + 1 end
    end
    local lines = {
      " " .. opts.title,
      (" %d changed, %d only local, %d only remote, %d checked"):format(
        counts.changed, counts["only local"], counts["only remote"], checked),
      "",
    }
    for _, item in ipairs(items) do
      lines[#lines + 1] = (" [%s] %-11s  %s%s"):format(item.checked and "x" or " ", item.status, item.name,
        item.failed and "  (failed: " .. item.failed:gsub("%s+", " ") .. ")" or "")
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = #lines[1], hl_group = "Title" })
    for i, item in ipairs(items) do
      local row, line = FIRST + i - 2, lines[FIRST + i - 1]
      vim.api.nvim_buf_set_extmark(buf, ns, row, 5, { end_col = 16, hl_group = COLOURS[item.status] })
      if item.failed then
        vim.api.nvim_buf_set_extmark(buf, ns, row, 18 + #item.name, { end_col = #line, hl_group = "DiagnosticError" })
      end
    end
  end

  render()
  local tab = open_tab(buf)
  local win = vim.api.nvim_get_current_win()
  vim.wo[win][0].cursorline = true
  vim.wo[win][0].wrap = false
  vim.wo[win][0].number, vim.wo[win][0].relativenumber = false, false
  vim.api.nvim_win_set_cursor(win, { FIRST, 2 })

  local function hint()
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then return end
    local width = vim.api.nvim_win_get_width(win)
    for i, text in ipairs(HINTS) do
      if #text <= width or i == #HINTS then return set_winbar(win, text) end
    end
  end
  hint()

  local group = vim.api.nvim_create_augroup("sftp-sync-list-" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, { group = group, callback = hint })
  local open = true
  local function finish()
    if not open then return end
    open = false
    opts.on_close()
    vim.schedule(function()
      vim.api.nvim_del_augroup_by_id(group)
      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
    end)
  end
  -- also for ":q" and ":tabclose"
  vim.api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(win), callback = finish })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = finish })

  local function current() return items[vim.api.nvim_win_get_cursor(0)[1] - FIRST + 1] end
  local function checked()
    return vim.tbl_filter(function(item) return item.checked end, items)
  end
  local function map(lhs, desc, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "SFTP: " .. desc })
  end
  map("x", "check or uncheck this file", function()
    local item = current()
    if not item then return end
    item.checked = not item.checked
    render()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    vim.api.nvim_win_set_cursor(0, { math.min(row + 1, FIRST + #items - 1), 2 })
  end)
  map("X", "check or uncheck all files", function()
    local all = #checked() < #items
    for _, item in ipairs(items) do item.checked = all end
    render()
  end)
  local function act(fn)
    return function()
      local chosen = checked()
      if #chosen == 0 then return util.notify("No files checked") end
      fn(chosen)
    end
  end
  map("p", "pull the checked files, remote -> local", act(opts.on_pull))
  map("P", "push the checked files, local -> remote", act(opts.on_push))
  map("<CR>", "view the difference", function()
    local item = current()
    if item then opts.on_view(item) end
  end)
  map("r", "compare again", opts.on_refresh)
  map("q", "close", function() close_tab(tab) end)

  function list.update(new_items)
    if not open then return end
    items = new_items
    render()
    if vim.api.nvim_win_get_buf(win) == buf then
      local row = vim.api.nvim_win_get_cursor(win)[1]
      vim.api.nvim_win_set_cursor(win, { math.max(math.min(row, FIRST + #items - 1), math.min(FIRST, 3 + #items)), 2 })
    end
  end
  function list.close() close_tab(tab) end
  function list.is_open() return open end
  return list
end

return M
