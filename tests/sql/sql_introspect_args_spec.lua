local args_mod = require("poste-db.introspect.args")
local constants = require("poste-db.constants")

describe("introspect arguments", function()
  local saved_connections = package.loaded["poste-db.connections"]

  after_each(function()
    package.loaded["poste-db.connections"] = saved_connections
  end)

  local function argv_for(dialect, db, schema)
    package.loaded["poste-db.connections"] = {
      get_connection_config = function() return { dialect = dialect } end,
    }
    local args = {}
    args_mod.append_schema_db(args, "conn", db, schema)
    return args
  end

  it("passes the schema for a dialect that resolves it inside a database", function()
    assert.same({ "--schema", "app", "--database", "blog" }, argv_for("postgres", "blog", "app"))
    assert.same({ "--schema", "sales", "--database", "ERP" }, argv_for("mssql", "ERP", "sales"))
  end)

  it("folds a database-shaped prefix into --database", function()
    -- ClickHouse has no schema level; the DDL/table_info arms read only the
    -- URL's database, so a namespace sent as --schema targeted the wrong one.
    assert.same({ "--database", "otherdb" }, argv_for("clickhouse", "appdb", "otherdb"))
    assert.same({ "--database", "otherdb" }, argv_for("mysql", "appdb", "otherdb"))
    -- the predicate itself stays the single source of the classification
    assert.is_true(constants.dotted_prefix_is_database("clickhouse"))
    assert.is_false(constants.dotted_prefix_is_database("postgres"))
  end)
end)
