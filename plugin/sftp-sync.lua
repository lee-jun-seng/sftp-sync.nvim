if vim.g.loaded_sftp_sync then return end
vim.g.loaded_sftp_sync = true

local NAMES = { "push", "pull", "diff", "toggle", "log", "forget_approval" }

vim.api.nvim_create_user_command("SftpSync", function(args)
  local name, rest = args.args:match("^(%S+)%s*(.-)%s*$")
  local command = vim.list_contains(NAMES, name) and require("sftp-sync").commands[name]
  if not command then
    vim.notify("SftpSync: use one of " .. table.concat(NAMES, ", "), vim.log.levels.ERROR)
  else
    command((rest:gsub("\\ ", " ")))
  end
end, {
  nargs = "*",
  desc = "Sync files with the project's SFTP server",
  complete = function(lead, line, pos)
    local typed = line:sub(1, pos):match("SftpSync!?%s+diff%s+(.*)$")
    if not typed then
      if line:sub(1, pos):match("SftpSync!?%s+%S+%s") then return {} end
      return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, NAMES)
    end
    -- Neovim replaces only the last word, and a path can hold spaces
    local path = typed:gsub("\\ ", " ")
    return vim.tbl_map(function(found)
      return lead .. found:sub(#path + 1):gsub(" ", "\\ ")
    end, require("sftp-sync").complete_path(path))
  end,
})
