-- The project is Neovim's current directory. Its config file is .vscode/sftp.json by default.
local util = require("sftp-sync.util")
local ignore = require("sftp-sync.ignore")
local M = {}

M.CONFIG = ".vscode/sftp.json"

-- Never sent, whatever sftp.json says: they hold private settings or internal data.
local ALWAYS_IGNORED = { ".git", ".vscode", ".claude", ".DS_Store" }

local cache = {}

--- Use another config file. path is relative to Neovim's current directory.
function M.set_config(path)
  local clean = type(path) == "string" and vim.fs.normalize(path, { expand_env = false }) or ""
  if clean == "" or clean == "." or clean:find("^[/~]") or clean:find("%c") or ("/" .. clean .. "/"):find("/../", 1, true) then
    error({ message = "config_file must be a path inside the project, such as \".sftp.json\"" }, 0)
  end
  M.CONFIG, cache = clean, {}
end

local function fail(msg)
  error({ message = M.CONFIG .. ": " .. msg }, 0)
end

local function need_string(raw, key)
  local value = raw[key]
  if type(value) ~= "string" or value == "" then fail(("%q is missing"):format(key)) end
  if value:find("%c") then fail(("%q holds a control character"):format(key)) end
  return value
end

local function pick_profile(raw)
  if vim.islist(raw) then
    if #raw ~= 1 then fail("only one server per file is supported") end
    raw = raw[1]
  end
  if type(raw) ~= "table" then fail("expected an object") end
  if raw.profiles then
    local name = raw.defaultProfile
    if type(name) ~= "string" or type(raw.profiles[name]) ~= "table" then
      fail('"profiles" needs a valid "defaultProfile"')
    end
    raw = vim.tbl_extend("force", raw, raw.profiles[name])
  end
  return raw
end

function M.parse(text, root)
  local ok, raw = pcall(vim.json.decode, text, { skip_comments = true, luanil = { object = true, array = true } })
  if not ok then
    -- VS Code also accepts a comma after the last item
    ok, raw = pcall(vim.json.decode, (text:gsub(",(%s*[}%]])", "%1")),
      { skip_comments = true, luanil = { object = true, array = true } })
  end
  if not ok then fail("not valid JSON") end
  raw = pick_profile(raw)

  if (raw.protocol or "sftp") ~= "sftp" then fail('only "protocol": "sftp" is supported') end
  if raw.hop then fail('"hop" is not supported; use ProxyJump in ~/.ssh/config') end

  local host, username = need_string(raw, "host"), raw.username and need_string(raw, "username")
  if not host:match("^[%w_][%w._-]*$") and not host:match("^[%x:]+$") then fail('"host" is not a valid name') end
  if username and not username:match("^[%w_][%w._@\\-]*$") then fail('"username" is not a valid name') end

  local port = raw.port
  if port ~= nil and (type(port) ~= "number" or port % 1 ~= 0 or port < 1 or port > 65535) then
    fail('"port" is not valid')
  end

  local remote = need_string(raw, "remotePath"):gsub("/+$", "")
  if remote:sub(1, 1) ~= "/" then fail('"remotePath" must be a full path, and not the top folder "/"') end
  if (remote .. "/"):find("/%.%.?/") then fail('"remotePath" must not contain "." or ".."') end

  local base = root
  if raw.context ~= nil then
    base = util.realpath(vim.fs.normalize(vim.fs.joinpath(root, need_string(raw, "context"))))
    if not util.inside(base, root) then fail('"context" must be inside the project') end
  end

  local patterns = {}
  if type(raw.ignore) == "table" then
    for _, pattern in ipairs(raw.ignore) do
      if type(pattern) == "string" then patterns[#patterns + 1] = pattern end
    end
  end
  local listed, always = ignore.compile(patterns), ignore.compile(ALWAYS_IGNORED)

  return {
    root = base,
    host = host,
    username = username,
    port = port,
    key = raw.privateKeyPath and vim.fs.normalize(need_string(raw, "privateKeyPath")) or nil,
    remote = remote,
    upload_on_save = raw.uploadOnSave == true,
    has_password = raw.password ~= nil and raw.privateKeyPath == nil,
    is_ignored = function(rel, is_dir)
      -- a config file says where the server is, also the one of another project in a subfolder
      return vim.endswith(base .. "/" .. rel, "/" .. M.CONFIG) or always(rel, is_dir) or listed(rel, is_dir)
    end,
    config_hash = util.hash(text),
    config_dir = root,
    id = util.hash(table.concat({ root, base, username or "", host, tostring(port or ""), remote }, "\n")),
    label = ("%s%s:%s"):format(username and username .. "@" or "", host, remote),
  }
end

--- The project in Neovim's current directory, or nil when there is no config file: the plugin is then off.
--- With a path, also returns the path relative to the project, or nil when it is outside.
--- Raises { message = ... } for a broken config file.
function M.find(path)
  local root = util.realpath(vim.fs.normalize(vim.fn.getcwd(), { expand_env = false }))
  local config = vim.fs.joinpath(root, M.CONFIG)
  local stat = vim.uv.fs_stat(config)
  if not stat or stat.type ~= "file" then return nil end
  local text = util.read(config)
  if not text then fail("cannot be read") end
  local hit = cache[root]
  if not hit or hit.text ~= text then
    hit = { text = text, project = M.parse(text, root) }
    cache[root] = hit
  end
  if not path or path == "" or path:match("^[%w+.-]+://") then return hit.project end
  local real = util.realpath((vim.fs.normalize(vim.fn.fnamemodify(path, ":p"), { expand_env = false }):gsub("(.)/$", "%1")))
  return hit.project, M.relative(hit.project, real)
end

--- Path relative to the project, or nil when it is outside or cannot be sent safely.
function M.relative(project, real)
  if not util.inside(real, project.root) or real == project.root then return nil end
  local rel = real:sub(#project.root + 2)
  if rel:find("%c") then return nil end
  return rel
end

return M
