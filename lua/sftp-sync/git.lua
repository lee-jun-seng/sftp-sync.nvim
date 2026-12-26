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

-- Where the current branch started. A repository can have several long-lived branches, and the default one is not
-- always the one that work starts from, so take the closest.
local function fork_point(project)
  local closest, fewest
  for _, ref in ipairs({ "refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master",
    "refs/heads/main", "refs/heads/master" }) do
    local ok, base = git(project, { "merge-base", "HEAD", ref })
    if ok then
      base = vim.trim(base)
      local counted, count = git(project, { "rev-list", "--count", base .. "..HEAD" })
      count = counted and tonumber(vim.trim(count)) or math.huge
      if not fewest or count < fewest then closest, fewest = base, count end
    end
  end
  return closest
end

--- Files with uncommitted changes, and files changed by the user's own commits on this branch. Colleagues' commits
--- that came in with a merge are left out: sending those is up to them.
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
    local own = { "log", "--no-merges", "--format=", "--name-only", "-z", "--no-renames", "--relative" }
    local named, email = git(project, { "config", "user.email" })
    if named and vim.trim(email) ~= "" then
      vim.list_extend(own, { "--fixed-strings", "--author=<" .. vim.trim(email) .. ">" })
    end
    own[#own + 1] = base .. "..HEAD"
    local listed, names = git(project, own)
    local compared, different = git(project, { "diff", "--name-only", "-z", "--no-renames", "--relative", base, "HEAD" })
    if not (listed and compared) then error({ message = "cannot read this branch's commits" }, 0) end
    local net = {} -- without files that a later commit changed back
    for _, path in ipairs(split0(different)) do net[path] = true end
    for _, path in ipairs(split0(names)) do
      if net[path] then files[path] = true end
    end
  end
  return files, base
end

function M.in_commit(project, commit, rel)
  return (git(project, { "rev-parse", "-q", "--verify", commit .. ":./" .. rel }))
end

return M
