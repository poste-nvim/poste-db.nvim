--- Introspection --- column-level detail fetching and display.
local const = require("poste-db.constants")
local exec = require("poste-db.introspect.exec")
local args_mod = require("poste-db.introspect.args")
local ui = require("poste-db.introspect.ui")
local notify = require("poste-db.notify")

local M = {}

function M.show_column_info(conn, db, table_name, col_name, schema, show_float)
  -- Guard before the quote strip: gsub on a nil table_name would raise
  -- before the empty-name check below could speak.
  if not table_name or table_name == "" then
    vim.schedule(function()
      notify.error("Cannot introspect column: empty table name")
    end)
    return
  end
  table_name = table_name:gsub("^`", ""):gsub("`$", ""):gsub('^"', ''):gsub('"$', '')
  col_name = col_name and col_name:gsub("^`", ""):gsub("`$", ""):gsub('^"', ''):gsub('"$', '') or ""

  local connections = require("poste-db.connections")
  local url, url_err = connections.resolve_connection_url(conn)
  if not url then
    vim.schedule(function()
      notify.error("Column info: " .. (url_err or "unknown error"))
    end)
    return
  end

  local args = { "introspect", "--connection-url", url, "--type", "columns", "--table", table_name }
  args_mod.append_schema_db(args, conn, db, schema)

  exec.run_json_items_job(args, {
    title = const.PLUGIN_TITLE,
    failure_message = "Failed to parse introspection response",
    empty_message = "No columns found for table '" .. table_name .. "'",
    stderr_prefix = "Column info stderr: ",
    exit_kind = "Column introspection",
    on_items = function(items)
      ui.show_column_info(items, table_name, col_name, show_float)
    end,
  })
end

return M
