-- Questions for Git. Every function here must run inside async.run.
local async = require("sftp-sync.async")
local M = {}

local function git(project, args, opts)
  -- a Neovim started by Git itself (for a commit message) has these set
  local cmd = { "env", "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_PREFIX",
    "GIT_LITERAL_PATHSPECS=1", "GIT_OPTIONAL_LOCKS=0", "git", "-C", project.root }
  vim.list_extend(cmd, args)
  local result = async.system(cmd, opts)
  return result.code == 0, result.stdout or "", result.stderr or "", result.code
end

local function split0(text)
  return vim.split(text, "\0", { plain = true, trimempty = true })
end

function M.is_repo(project)
  local ok, out = git(project, { "rev-parse", "--is-inside-work-tree" })
  return ok and vim.trim(out) == "true"
end

--- True when Git ignores the file and does not track it. Raises when Git cannot tell, so that a
--- private file is never sent by accident.
function M.is_ignored(project, rel)
  if not M.is_repo(project) then return false end
  -- check-ignore does not accept GIT_LITERAL_PATHSPECS, and reads names from stdin literally anyway
  local result = async.system({ "env", "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_PREFIX",
    "-u", "GIT_LITERAL_PATHSPECS", "git", "-C", project.root, "check-ignore", "-z", "--stdin" }, { stdin = "./" .. rel .. "\0" })
  if result.code > 1 then error({ message = "git check-ignore failed: " .. vim.trim(result.stderr or "") }, 0) end
  return result.code == 0
end

--- True when this exact content of the file was ever committed on the current branch.
function M.was_committed(project, rel, data)
  local ok, blob = git(project, { "hash-object", "--no-filters", "--stdin" }, { stdin = data })
  if not ok then return false end
  blob = vim.trim(blob)
  local found, head = git(project, { "rev-parse", "-q", "--verify", "HEAD:./" .. rel })
  if found and vim.trim(head) == blob then return true end
  if not git(project, { "cat-file", "-e", blob }) then return false end
  local logged, commit = git(project, { "log", "-1", "--format=%h", "--find-object=" .. blob, "HEAD", "--", "./" .. rel })
  return logged and vim.trim(commit) ~= ""
end

function M.in_head(project, rel)
  return (git(project, { "rev-parse", "-q", "--verify", "HEAD:./" .. rel }))
end

--- True when any branch ever had this file.
function M.ever_tracked(project, rel)
  local ok, commit = git(project, { "log", "--all", "-1", "--format=%h", "--", "./" .. rel })
  return ok and vim.trim(commit) ~= ""
end

local function fork_point(project)
  for _, ref in ipairs({ "refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master",
    "refs/heads/main", "refs/heads/master" }) do
    if git(project, { "rev-parse", "-q", "--verify", ref .. "^{commit}" }) then
      local ok, base = git(project, { "merge-base", "HEAD", ref })
      return ok and vim.trim(base) or nil
    end
  end
end

--- Files with uncommitted changes, and files changed by this branch's own commits.
--- Returns rel -> true and the commit where the branch started.
function M.changed(project)
  local ok, out, err = git(project, { "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--", "." })
  if not ok then error({ message = "git status failed: " .. vim.trim(err) }, 0) end
  local _, prefix = git(project, { "rev-parse", "--show-prefix" })
  prefix = prefix:gsub("\n$", "")

  local files = {}
  for _, entry in ipairs(split0(out)) do
    local path = entry:sub(4)
    if vim.startswith(path, prefix) then files[path:sub(#prefix + 1)] = true end
  end
  local base = fork_point(project)
  if base then
    local listed, names = git(project, { "diff", "--name-only", "-z", "--no-renames", "--relative", base, "HEAD" })
    if listed then
      for _, path in ipairs(split0(names)) do files[path] = true end
    end
  end
  return files, base
end

function M.in_commit(project, commit, rel)
  return (git(project, { "rev-parse", "-q", "--verify", commit .. ":./" .. rel }))
end

return M
