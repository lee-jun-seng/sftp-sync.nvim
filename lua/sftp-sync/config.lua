-- The options, and the one place where a project's config file can be.
local M = {}

M.options = {
  config_file = ".vscode/sftp.json", -- from Neovim's current directory
  upload_on_save = true, -- in approved projects that have "uploadOnSave": true in sftp.json
  notify_success = true, -- a short line below after each push
  keys = {}, -- push, pull, diff, toggle; no keys by default
  ssh_options = {}, -- extra options for ssh, such as "StrictHostKeyChecking=accept-new"
  connect_timeout = 10, -- seconds
  timeout = 120, -- seconds, for one group of files
}

M.file = M.options.config_file -- checked and cleaned

--- Change options. Raises { message = ... } for a config_file that is not allowed.
function M.set(opts)
  M.options = vim.tbl_deep_extend("force", M.options, opts or {})
  local path = M.options.config_file
  local clean = type(path) == "string" and vim.fs.normalize(path, { expand_env = false }) or ""
  if clean == "" or clean == "." or clean:find("^[/~]") or clean:find("%c") or ("/" .. clean .. "/"):find("/../", 1, true) then
    error({ message = "config_file must be a path inside the project, such as \".sftp.json\"" }, 0)
  end
  M.file = clean
end

--- True when the config file exists in Neovim's current directory.
function M.exists()
  local stat = vim.uv.fs_stat(vim.fn.getcwd() .. "/" .. M.file)
  return stat ~= nil and stat.type == "file"
end

return M
