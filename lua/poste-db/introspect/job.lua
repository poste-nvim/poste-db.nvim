--- Introspection --- async job runner for table/column introspection.
local const = require("poste-db.constants")
local notify = require("poste-db.notify")

local M = {}

function M.decode_json_table(output, failure_message)
  local ok, parsed = pcall(vim.json.decode, output)
  if not ok or type(parsed) ~= "table" then
    notify.error(failure_message)
    return nil
  end
  return parsed
end

function M.append_stderr(stderr_lines, data, log_prefix)
  if not data then return end
  local state = log_prefix and require("poste-db.state") or nil
  for _, l in ipairs(data) do
    if l ~= "" then
      stderr_lines[#stderr_lines + 1] = l
      if log_prefix then
        state.log("ERROR", log_prefix .. l)
      end
    end
  end
end

function M.notify_exit_error(kind, code, stderr_lines, title)
  local msg = kind .. " exited with code " .. code
  if stderr_lines and #stderr_lines > 0 then
    msg = msg .. "\n" .. table.concat(stderr_lines, "\n")
  end
  vim.notify(msg, vim.log.levels.ERROR, { title = title or const.PLUGIN_TITLE })
end

return M
