--- Introspection --- the argv fields shared by the table/column fetchers.
local util = require("poste-db.util")

local M = {}

--- Append `--schema` / `--database` to an introspect argv. On MySQL/MariaDB a
--- schema IS a database, so it rides on `--database` (as it always did);
--- everywhere else it goes on `--schema` and `--database` keeps the real
--- context database — the old `--database <schema>` repointed the connection
--- at a database named like the schema ("database app does not exist").
---
--- Both callers typed this inline and had already drifted: column.lua checked
--- `schema ~= vim.NIL`, table.lua only `schema ~= ""`, so a decoded null went
--- into the argv as the literal token `v:null`. Only strings are forwarded.
--- @param args string[] argv built so far, mutated in place
--- @param conn string|nil connection name (for its dialect)
--- @param db string|nil
--- @param schema string|nil
function M.append_schema_db(args, conn, db, schema)
  db = util.named(db)
  schema = util.named(schema)
  if schema then
    local connections = require("poste-db.connections")
    local cfg = connections.get_connection_config(conn)
    local dialect = cfg and cfg.dialect or ""
    if require("poste-db.constants").is_mysql(dialect) then
      db = schema
      schema = nil
    end
  end
  if schema then
    args[#args + 1] = "--schema"
    args[#args + 1] = schema
  end
  if db then
    args[#args + 1] = "--database"
    args[#args + 1] = db
  end
end

return M
