if vim.g.loaded_sftp_sync then return end
vim.g.loaded_sftp_sync = true

vim.api.nvim_create_user_command("SftpSync", function(args)
  local commands = require("sftp-sync").commands
  local name = args.fargs[1] or "sync"
  if not commands[name] then
    vim.notify("SftpSync: unknown command " .. name, vim.log.levels.ERROR)
  elseif name == "download_folder" then
    commands[name](args.fargs[2])
  else
    commands[name]()
  end
end, {
  nargs = "*",
  desc = "Sync files with the project's SFTP server",
  complete = function(lead)
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end,
      { "sync", "upload", "download", "download_folder", "toggle", "forget_approval" })
  end,
})
