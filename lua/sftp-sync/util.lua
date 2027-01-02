local M = {}
local uv = vim.uv

function M.read(path)
  local fd = uv.fs_open(path, "r", 0)
  if not fd then return nil end
  local stat = uv.fs_fstat(fd)
  local data = stat and stat.type == "file" and uv.fs_read(fd, stat.size, 0) or nil
  uv.fs_close(fd)
  return data
end

--- Write a private file in one step, so that a reader never sees half of it.
function M.write_private(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p", 448) -- 0700
  local tmp = ("%s.%d.%d.tmp"):format(path, uv.os_getpid(), uv.hrtime())
  local fd = assert(uv.fs_open(tmp, "wx", 384)) -- 0600
  local written, err = uv.fs_write(fd, data, 0)
  uv.fs_close(fd)
  if written ~= #data then
    uv.fs_unlink(tmp)
    error("cannot write " .. path .. ": " .. tostring(err or "disk full?"))
  end
  assert(uv.fs_rename(tmp, path))
end

--- Overwrite a project file in place, which keeps its permissions and links.
function M.write_file(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd, err = uv.fs_open(path, "w", 420) -- 0644, for a new file only
  if not fd then error("cannot write " .. path .. ": " .. tostring(err)) end
  local written = uv.fs_write(fd, data, 0)
  uv.fs_close(fd)
  if written ~= #data then error("cannot write all of " .. path) end
end

function M.hash(data)
  return vim.fn.sha256(vim.base64.encode(data)) -- base64, because file content can hold NUL bytes
end

--- True when path is dir itself or inside it. Both must be normalized.
function M.inside(path, dir)
  return path == dir or vim.startswith(path, dir == "/" and "/" or dir .. "/")
end

--- Real path of a file that may not exist yet.
function M.realpath(path)
  local real = uv.fs_realpath(path)
  if real then return real end
  local parent = vim.fs.dirname(path)
  if parent == path then return path end
  return vim.fs.joinpath(M.realpath(parent), vim.fs.basename(path))
end

--- The text of a caught error.
function M.message_of(err)
  return type(err) == "table" and err.message or tostring(err)
end

function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "sftp-sync" })
end

return M
