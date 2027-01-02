local M = {}

function M.check()
  local health = vim.health
  health.start("sftp-sync")
  if vim.fn.executable("sftp") == 1 then health.ok("sftp is installed") else health.error("sftp is missing") end
  if vim.fn.has("nvim-0.11") == 0 then health.error("Neovim 0.11 or newer is needed") end
  local ok, project = pcall(require("sftp-sync.project").find)
  if not ok then
    health.error(type(project) == "table" and project.message or tostring(project))
  elseif not project then
    health.info("No " .. require("sftp-sync.project").CONFIG .. " in Neovim's current directory, so the plugin is off here")
  else
    health.ok("Project: " .. project.root)
    local trust = require("sftp-sync.state").trust(project)
    if trust == "yes" then health.ok("The project is approved") else health.info("The project is not approved yet") end
    health.info("Push on write is " .. (project.upload_on_save and "on" or "off") .. " in sftp.json")
    if project.key and not vim.uv.fs_stat(project.key) then health.error("The SSH key in sftp.json does not exist") end
    if project.has_password then health.warn('"password" is not supported; use an SSH key') end
  end
end

return M
