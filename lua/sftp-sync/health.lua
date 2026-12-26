local M = {}

function M.check()
  local health = vim.health
  health.start("sftp-sync")
  for _, program in ipairs({ "sftp", "git" }) do
    if vim.fn.executable(program) == 1 then health.ok(program .. " is installed") else health.error(program .. " is missing") end
  end
  if vim.fn.has("nvim-0.11") == 0 then health.error("Neovim 0.11 or newer is needed") end
  local ok, project = pcall(require("sftp-sync.project").find, vim.fn.getcwd())
  if not ok then
    health.error(type(project) == "table" and project.message or tostring(project))
  elseif not project then
    health.info("No .vscode/sftp.json for the current folder")
  else
    health.ok("Project: " .. project.root)
    local trust = require("sftp-sync.state").trust(project)
    if trust == "yes" then health.ok("Uploads are approved") else health.info("Uploads are not approved yet") end
    if project.key and not vim.uv.fs_stat(project.key) then health.error("The SSH key in sftp.json does not exist") end
    if project.has_password then health.warn('"password" is not supported; use an SSH key') end
  end
end

return M
