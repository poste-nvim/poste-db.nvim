--- Notification facade: one place that stamps the plugin title onto
--- `vim.notify`.
---
--- Every user-facing message used to inline
--- `vim.notify(msg, level, { title = const.PLUGIN_TITLE })`, which spread the
--- title constant (and three different aliases for it: `const.PLUGIN_TITLE`,
--- `constants.PLUGIN_TITLE`, `C.TITLE`) over 40+ modules. Call sites now name
--- only the level they mean.
---
--- `vim.notify` is resolved on every call, never cached: specs stub the global
--- and must keep seeing their stub.
---
--- Not to be confused with `poste-db.log`, whose `info`/`warn`/`error` write to
--- the log file, or `poste-db.db_browser.notify`, whose `info`/`warn` render
--- non-blocking flash floats instead of parking a "Press ENTER" prompt.

local const = require("poste-db.constants")

local M = {}

---@param msg string
---@param level integer one of `vim.log.levels`
---@param opts? table extra `vim.notify` opts; `title` defaults to the plugin title
local function emit(msg, level, opts)
  -- Copy rather than mutate: callers reuse their opts table (introspect's
  -- run_json_items_job passes one to several notifies). `opts.title == nil`
  -- is the only trigger for the default, so an explicit `false` survives.
  local merged = {}
  if opts then
    for key, value in pairs(opts) do
      merged[key] = value
    end
  end
  if merged.title == nil then
    merged.title = const.PLUGIN_TITLE
  end
  vim.notify(msg, level, merged)
end

---@param msg string
---@param opts? table
function M.info(msg, opts)
  emit(msg, vim.log.levels.INFO, opts)
end

---@param msg string
---@param opts? table
function M.warn(msg, opts)
  emit(msg, vim.log.levels.WARN, opts)
end

---@param msg string
---@param opts? table
function M.error(msg, opts)
  emit(msg, vim.log.levels.ERROR, opts)
end

--- Escape hatch for a computed level; the named helpers cover every fixed one.
---@param msg string
---@param level integer
---@param opts? table
function M.notify(msg, level, opts)
  emit(msg, level, opts)
end

return M
