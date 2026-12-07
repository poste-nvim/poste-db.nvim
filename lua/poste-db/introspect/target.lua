--- Introspection --- target resolver: map table/column names to DDL targets.
local util = require("poste-db.util")

local M = {}

function M.resolve_directive_action(entry)
  if not entry then return nil end
  if entry.kind == "database" then
    return { kind = "database", db_name = entry.db_name }
  end
  if entry.kind == "connection" then
    return { kind = "connection", conn_name = entry.conn_name }
  end
  return nil
end

--- Turn a detected target into the introspect action the argv layer runs.
--- Names are read as strings: the target is built from decoded JSON, and a
--- non-string there must drop the action, not raise on `:lower()`.
--- @param target table|nil
--- @param db string|nil Fallback database
--- @return table|nil
function M.resolve_detected_action(target, db)
  if not target then return nil end

  if target.kind == "list_tables" then
    local list_db = util.named(target.db)
    if list_db then return { kind = "list_tables", db = list_db } end
    return nil
  end

  if target.kind == "column" and target.parent_table and target.column_name then
    local parent_table = util.named(target.parent_table)
    local column_name = util.named(target.column_name)
    -- `K` on `FROM name` where the column is also `name` cannot tell a
    -- table from a column; the detection already chose one, so defer.
    if not parent_table or not column_name then return nil end
    if parent_table:lower() == column_name:lower() then return nil end
    return {
      kind = "column",
      db = target.db or db,
      parent_table = parent_table,
      parent_schema = target.parent_schema,
      column_name = column_name,
    }
  end

  if target.kind == "ddl" and target.table_name then
    local table_name = util.named(target.table_name)
    if not table_name then return nil end
    return {
      kind = "ddl",
      db = target.db or db,
      schema = target.schema,
      table_name = table_name,
    }
  end

  return nil
end

return M
