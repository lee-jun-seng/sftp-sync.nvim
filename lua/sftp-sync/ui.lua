local util = require("sftp-sync.util")
local M = {}

local function winbar(win, text)
  vim.wo[win][0].winbar = text:gsub("%%", "%%%%")
end

-- Load the server's copy through a temporary file, so that Neovim detects its encoding and line endings
-- in the same way as for the local file.
local function server_buffer(rel, data)
  local path = vim.fn.tempname()
  util.write_private(path, data)
  local filetype = vim.filetype.match({ filename = rel })
  vim.cmd("noautocmd keepalt edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].buflisted = false
  vim.api.nvim_buf_set_name(buf, ("sftp-sync://%d/%s"):format(buf, rel))
  vim.fn.delete(path)
  if filetype then
    -- colours only: setting the filetype would start language servers for this copy
    if not pcall(vim.treesitter.start, buf, vim.treesitter.language.get_lang(filetype)) then
      vim.bo[buf].syntax = filetype
    end
  end
  return buf
end

--- Show the server's copy (left) beside the local file (right) in a new tab.
--- actions: { take = fn, replace = fn }, both optional.
function M.diff(opts)
  if opts.data:find("\0", 1, true) then
    util.notify(opts.rel .. " is not a text file, so the two copies cannot be shown side by side", vim.log.levels.WARN)
    return nil
  end
  vim.cmd("tabnew")
  local empty = vim.api.nvim_get_current_buf()
  local tab = vim.api.nvim_get_current_tabpage()
  local server = server_buffer(opts.rel, opts.data)
  local server_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_buf_is_valid(empty) and empty ~= server then vim.api.nvim_buf_delete(empty, { force = true }) end

  vim.cmd("rightbelow vertical new")
  local mine_win = vim.api.nvim_get_current_win()
  if opts.path and vim.uv.fs_stat(opts.path) then
    local unused = vim.api.nvim_get_current_buf()
    vim.cmd("edit " .. vim.fn.fnameescape(opts.path))
    if vim.api.nvim_buf_is_valid(unused) and unused ~= vim.api.nvim_get_current_buf() then
      vim.api.nvim_buf_delete(unused, { force = true })
    end
  else
    vim.bo.buftype, vim.bo.bufhidden, vim.bo.modifiable = "nofile", "wipe", false
  end
  vim.cmd("diffthis")
  winbar(mine_win, " YOURS")
  vim.api.nvim_set_current_win(server_win)
  vim.cmd("diffthis")

  local function close()
    if vim.api.nvim_tabpage_is_valid(tab) then
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        vim.api.nvim_win_call(win, function() vim.cmd("diffoff") end)
      end
      if #vim.api.nvim_list_tabpages() > 1 then
        vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(tab))
      end
    end
  end

  local hints = { " SERVER " }
  local function key(lhs, text, fn)
    if not fn then return end
    hints[#hints + 1] = lhs .. " " .. text
    vim.keymap.set("n", lhs, function() fn(close) end, { buffer = server, nowait = true, desc = "SFTP: " .. text })
  end
  key("a", "take this", opts.take)
  key("o", "send mine", opts.replace)
  key("q", "close", function() close() end)
  local text = table.concat(hints, " | ")
  if #text > vim.api.nvim_win_get_width(server_win) then -- a phone, for example
    text = text:gsub(" SERVER  | ", ""):gsub("take this", "take"):gsub("send mine", "send"):gsub(" | ", "|")
  end
  winbar(server_win, text)
  return tab
end

function M.confirm(question, yes)
  return vim.fn.confirm(question, "&" .. yes .. "\n&Cancel", 2, "Question") == 1
end

local LABELS = { new = "new", change = "change", delete = "DELETE", conflict = "conflict", problem = "problem" }

--- Ask which files to handle. on_done receives the selected items, and is not called after a cancel.
function M.choose(opts)
  local items, buf = opts.items, vim.api.nvim_create_buf(false, true)
  local ns = vim.api.nvim_create_namespace("sftp-sync")
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "sftp-sync"

  local function selectable(item) return item.action ~= "conflict" and item.action ~= "problem" end
  local function render()
    local lines = {}
    for i, item in ipairs(items) do
      local box = not selectable(item) and " ! " or item.selected and "[x]" or "[ ]"
      lines[i] = ("%s %-8s %s%s"):format(box, LABELS[item.action], item.rel,
        item.note and "  (" .. item.note:gsub("%s+", " ") .. ")" or "")
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for i, item in ipairs(items) do
      local group = item.action == "delete" and "DiagnosticError"
        or not selectable(item) and "DiagnosticWarn"
        or item.action == "new" and "DiagnosticOk" or "DiagnosticInfo"
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 4, { end_col = 12, hl_group = group })
    end
    return lines
  end

  local widest = 0
  for _, line in ipairs(render()) do widest = math.max(widest, vim.fn.strdisplaywidth(line)) end
  local footer = " y " .. opts.verb .. " | x on/off | CR diff | q cancel "
  local width = math.min(math.max(widest + 1, #footer + 2, #opts.title + 4), vim.o.columns - 4)
  local height = math.min(#items, math.max(vim.o.lines - 8, 3))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", style = "minimal", border = "rounded",
    width = width, height = height,
    row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0), col = math.floor((vim.o.columns - width) / 2),
    title = " " .. opts.title .. " ", footer = footer,
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false

  local function current() return items[vim.api.nvim_win_get_cursor(win)[1]] end
  local function map(modes, lhs, fn)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, nowait = true })
  end
  local function close()
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
  end
  map("n", "x", function()
    local item = current()
    if selectable(item) then
      item.selected = not item.selected
      render()
    end
  end)
  map("n", "<CR>", function() opts.on_diff(current()) end)
  map("n", "q", close)
  map("n", "<Esc>", close)
  map("n", "y", function()
    local chosen = vim.tbl_filter(function(item) return selectable(item) and item.selected end, items)
    if #chosen == 0 then
      util.notify("Nothing is selected")
      return
    end
    close()
    opts.on_done(chosen)
  end)
  return win, buf
end

return M
