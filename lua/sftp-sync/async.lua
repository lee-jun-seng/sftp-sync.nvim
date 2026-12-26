-- Small coroutine helpers, so that background work reads from top to bottom.
local M = {}

--- Run fn in a coroutine. on_done(ok, result_or_error) is called at the end.
function M.run(fn, on_done)
  local co = coroutine.create(fn)
  local function step(...)
    local ok, value = coroutine.resume(co, ...)
    if not ok then
      if on_done then on_done(false, value) end
    elseif coroutine.status(co) == "dead" then
      if on_done then on_done(true, value) end
    else
      value(step) -- the coroutine yielded a function that wants a callback
    end
  end
  step()
end

--- Wait for fn(callback) inside M.run, and return what the callback receives.
function M.await(fn)
  return coroutine.yield(fn)
end

--- Run a program without blocking Neovim. Returns the vim.system result.
function M.system(cmd, opts)
  return M.await(function(resume)
    local ok, err = pcall(vim.system, cmd, opts or {}, vim.schedule_wrap(resume))
    if not ok then
      vim.schedule(function() resume({ code = 127, stdout = "", stderr = tostring(err) }) end)
    end
  end)
end

return M
