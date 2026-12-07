--- Introspection --- table-level detail fetching and display.
local const = require("poste-db.constants")
local connections = require("poste-db.connections")
local exec = require("poste-db.introspect.exec")
local args_mod = require("poste-db.introspect.args")
local ui = require("poste-db.introspect.ui")
local notify = require("poste-db.notify")

local M = {}

local function resolve_url(conn)
  local url, url_err = connections.resolve_connection_url(conn)
  if not url then
    return nil, url_err or "unknown error"
  end
  return url, nil
end

function M.show_database_tables(conn, db_name, show_float)
  local url, url_err = resolve_url(conn)
  if not url then
    notify.error("Table listing: " .. url_err)
    return
  end

  local args = { "introspect", "--connection-url", url, "--type", "tables", "--database", db_name }
  exec.run_json_items_job(args, {
    title = const.PLUGIN_TITLE,
    failure_message = "Failed to list tables",
    empty_message = "No tables found in database '" .. db_name .. "'",
    stderr_prefix = "introspect stderr: ",
    exit_kind = "Table listing",
    on_items = function(items)
      ui.show_table_list(items, db_name, show_float)
    end,
  })
end

function M.show_database_info(conn, db_name, show_float)
  local url, url_err = resolve_url(conn)
  if not url then
    notify.error("Database info: " .. url_err)
    return
  end

  local args = { "introspect", "--connection-url", url, "--type", "database_info" }
  if db_name and db_name ~= "" then
    table.insert(args, "--database")
    table.insert(args, db_name)
  end
  exec.run_json_items_job(args, {
    title = const.PLUGIN_TITLE,
    failure_message = "Failed to get database info",
    empty_message = "No database info returned",
    stderr_prefix = "introspect stderr: ",
    exit_kind = "Database info",
    on_items = function(items)
      ui.show_database_info(items, db_name or "", show_float)
    end,
  })
end

function M.show_table_ddl(conn, db, cword, show_float, schema)
  local url, url_err = resolve_url(conn)
  if not url then
    notify.error("DDL: " .. url_err)
    return
  end

  local args = { "introspect", "--connection-url", url, "--type", "ddl", "--table", cword }
  args_mod.append_schema_db(args, conn, db, schema)

  exec.run_json_items_job(args, {
    title = const.PLUGIN_TITLE,
    failure_message = "Failed to parse DDL response",
    empty_message = "No DDL found for table '" .. cword .. "'",
    stderr_prefix = "DDL stderr: ",
    exit_kind = "DDL introspection",
    on_items = function(items)
      ui.show_ddl(items, cword, show_float)
    end,
  })
end

return M
