--- Introspection --- float window UI for DDL/info display.
local helpers = require("poste-db.introspect.helpers")
local notify = require("poste-db.notify")
local util = require("poste-db.util")

local M = {}

function M.show_connection(config, conn_name, show_float)
  show_float(helpers.build_connection_lines(config), "Connection: " .. conn_name)
end

function M.show_table_list(items, db_name, show_float)
  show_float(helpers.build_table_lines(items), "Tables: " .. db_name)
end

function M.show_database_info(items, db_name, show_float)
  -- `items` can be vim.NIL or `[null]`; both must not be indexed.
  local item = util.result_entry(util.list(items)[1])
  if next(item) == nil then
    notify.warn("No database info found")
    return
  end
  show_float(helpers.build_database_info_lines(item), "Database: " .. db_name)
end

function M.show_column_info(items, table_name, col_name, show_float)
  local col = nil
  items = util.list(items)
  -- exact spelling first, then case-insensitive: postgres folds unquoted
  -- identifiers to lowercase (stored `name`, typed `Name`), MySQL columns
  -- match in any case — both answered "Column 'Name' not found".
  for _, item in ipairs(items) do
    if type(item) == "table" and item.name == col_name then
      col = item
      break
    end
  end
  if not col and type(col_name) == "string" then
    local lower = col_name:lower()
    for _, item in ipairs(items) do
      if type(item) == "table" and type(item.name) == "string" and item.name:lower() == lower then
        col = item
        break
      end
    end
  end
  if not col then
    notify.warn("Column '" .. col_name .. "' not found in table '" .. table_name .. "'")
    return false
  end
  show_float(helpers.build_column_info_lines(table_name, col), "Column: " .. col_name, "sql")
  return true
end

function M.show_ddl(items, cword, show_float)
  -- `"ddl": null` decodes to vim.NIL (truthy), so `or ""` let the userdata
  -- through and vim.split raised on it. Only a real string is displayable.
  local ddl_text = util.result_entry(util.list(items)[1]).ddl
  if type(ddl_text) ~= "string" or ddl_text == "" then
    notify.warn("No DDL found for table '" .. cword .. "'")
    return false
  end

  local lines = vim.split(ddl_text, "\n", { plain = true })
  show_float(lines, "DDL: " .. cword, "sql")
  return true
end

return M
