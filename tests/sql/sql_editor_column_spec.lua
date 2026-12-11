--- Tests for poste-db/editor/column.lua ensure_primary_key:
--- connection resolution and the refused-lookup vs no-keys cache rule.
---
--- Connection resolution regression: the db-browser ENT path renders a dataset
--- whose layout carries a table_name but no _conn_name, and
--- poste-db.state.context is untouched (the browser runs SQL directly).
--- ensure_primary_key fell back to get_state().sql.context.connection, but
--- poste.state has no `.sql` field, so pressing `i` (edit) on such a dataset
--- crashed with "attempt to index field 'sql' (a nil value)".
---
--- Cache rule regression: a refused metadata query (has_error) used to decode
--- to the same "no rows" body as a table that genuinely has no keys, and the
--- session cache stored it — every later edit on that table skipped the lookup
--- for the rest of the session. A failure must stay uncached.

local column = require("poste-db.editor.column")
local saved = {}

local function stub_state(context)
  local real = package.loaded["poste-db.state"]
  package.loaded["poste-db.state"] = { context = context }
  return function()
    if real then package.loaded["poste-db.state"] = real
    else package.loaded["poste-db.state"] = nil end
  end
end

local function install_stubs()
  saved.exec_run = package.loaded["poste-db.exec_run"]
  saved.connections = package.loaded["poste-db.connections"]
  saved.log = package.loaded["poste-db.log"]
  package.loaded["poste-db.exec_run"] = { run_sql = function() return nil end }
  package.loaded["poste-db.connections"] = {
    resolve_connection_url = function(name) return "postgres://" .. name end,
  }
  package.loaded["poste-db.log"] = { debug = function() end, redact_url = function(u) return u end }
end

--- Install an exec_run stub whose run_sql consults `handler(query)` and records
--- every query. The stub is per-test; install_stubs' nil-returning default is
--- the "no binary / transport dead" shape.
local function stub_exec_run(handler)
  local calls = {}
  package.loaded["poste-db.exec_run"] = {
    run_sql = function(query)
      calls[#calls + 1] = query
      return handler(query)
    end,
    first_error = function() return "permission denied for table users" end,
  }
  return calls
end

--- One ensure_primary_key call sends the PK query *and* the enum query, so the
--- retry assertions count PK queries by their distinguishing table rather than
--- the raw call count.
local function pk_queries(calls)
  local n = 0
  for _, q in ipairs(calls) do
    if q:find("information_schema%.columns", 1, false) then n = n + 1 end
  end
  return n
end

--- A delivered, successful PK body the way exec_run builds it: the legacy
--- envelope (JSON body) plus the flag fields the refused-lookup guard reads.
local function pk_body(is_pk)
  return {
    has_error = false,
    body = vim.json.encode({
      results = { { rows = { { "id", vim.NIL, is_pk } } } },
    }),
  }
end

local function restore_stubs()
  for k, v in pairs(saved) do package.loaded[k] = v end
  column.clear_pk_cache()
end

local function layout_with(extra)
  local l = {
    table_name = "users",
    dialect = "postgres",
    columns = { { name = "id", type = "INT", ctype = "integer" } },
  }
  for k, v in pairs(extra or {}) do l[k] = v end
  return l
end

describe("editor column ensure_primary_key connection resolution", function()
  before_each(function()
    install_stubs()
  end)

  after_each(function()
    restore_stubs()
  end)

  it("no _conn_name and no context connection skips introspection without error", function()
    local restore_state = stub_state({ connection = nil, database = nil })
    local tab = { layout = layout_with(nil) }
    assert.does_not_error(function() column.ensure_primary_key(tab) end)
    assert.falsy(tab.layout.columns[1].primary_key)
    restore_state()
  end)

  it("falls back to poste-db.state.context.connection, not a nil poste.state.sql", function()
    local restore_state = stub_state({ connection = "dev", database = "app" })
    local tab = { layout = layout_with(nil) }
    assert.does_not_error(function() column.ensure_primary_key(tab) end)
    restore_state()
  end)

  it("uses _conn_name carried by the layout even without a SQL context", function()
    local restore_state = stub_state({ connection = nil, database = nil })
    local tab = { layout = layout_with({ _conn_name = "browser_conn", _database = "browser_db" }) }
    assert.does_not_error(function() column.ensure_primary_key(tab) end)
    restore_state()
  end)
end)

--- The refused shape the way exec_run delivers it: the job ran, the statement
--- did not, and the per-statement result carries no rows — textually the same
--- "no keys" payload a keyless table produces. `results` is present (one
--- failed statement), which is exactly why the pre-fix code cached it.
local function refused_response()
  return {
    has_error = true,
    results = { { failed = true } },
    body = vim.json.encode({ type = "affected", results = { { failed = true } }, has_error = true }),
  }
end

describe("editor column refused metadata lookup vs no keys", function()
  before_each(function()
    install_stubs()
  end)

  after_each(function()
    restore_stubs()
  end)

  -- All four tests carry the connection on the layout (`_conn_name`): the
  -- module caches the first `require("poste-db.state")` it sees for its whole
  -- lifetime, and the earlier describe in this file has already pinned it to a
  -- connection-less stub — so the context fallback is unreachable here.

  it("a refused lookup is not cached as no-keys — the next edit retries the query", function()
    local calls = stub_exec_run(refused_response)
    local tab = { layout = layout_with({ _conn_name = "browser_conn", _database = "app" }) }
    column.ensure_primary_key(tab)
    column.ensure_primary_key(tab)
    assert.equals(2, pk_queries(calls))
  end)

  it("a refused lookup leaves the layout's key verdict unset", function()
    stub_exec_run(refused_response)
    local tab = { layout = layout_with({ _conn_name = "browser_conn", _database = "app" }) }
    column.ensure_primary_key(tab)
    assert.falsy(tab.layout.columns[1].primary_key)
  end)

  it("a success after a refused lookup is parsed and then cached", function()
    local refused = true
    local calls = stub_exec_run(function()
      if refused then return refused_response() end
      return pk_body(1)
    end)
    local tab = { layout = layout_with({ _conn_name = "browser_conn", _database = "app" }) }
    column.ensure_primary_key(tab)
    assert.falsy(tab.layout.columns[1].primary_key)
    refused = false
    column.ensure_primary_key(tab)
    assert.equals(2, pk_queries(calls))
    assert.truthy(tab.layout.columns[1].primary_key)
    -- The success is cached: a third edit asks nothing.
    column.ensure_primary_key(tab)
    assert.equals(2, pk_queries(calls))
  end)

  it("a genuine no-keys answer is cached — the next edit asks nothing", function()
    local calls = stub_exec_run(function() return pk_body(0) end)
    local tab = { layout = layout_with({ _conn_name = "browser_conn", _database = "app" }) }
    column.ensure_primary_key(tab)
    assert.falsy(tab.layout.columns[1].primary_key)
    column.ensure_primary_key(tab)
    assert.equals(1, pk_queries(calls))
  end)
end)
--- SQLite's `pragma_table_info` reports `pk` as the column's 1-based position
--- in the key, not a 0/1 flag. Reading it as `== 1` flagged only the first
--- column of a composite key; `dml.build_where` then identified the row by that
--- column alone and the commit rewrote every row sharing it.
describe("editor column composite primary key", function()
  before_each(function()
    install_stubs()
  end)

  after_each(function()
    restore_stubs()
  end)

  local function sqlite_layout()
    return {
      table_name = "t",
      dialect = "sqlite",
      _conn_name = "local",
      columns = {
        { name = "a", type = "INTEGER", ctype = "integer" },
        { name = "b", type = "INTEGER", ctype = "integer" },
        { name = "c", type = "TEXT", ctype = "text" },
      },
    }
  end

  it("flags every column of a sqlite composite key, by key position", function()
    stub_exec_run(function()
      return {
        has_error = false,
        body = vim.json.encode({ results = { { rows = {
          { "a", vim.NIL, 1 }, { "b", vim.NIL, 2 }, { "c", vim.NIL, 0 },
        } } } }),
      }
    end)
    local tab = { layout = sqlite_layout() }
    column.ensure_primary_key(tab)
    assert.is_true(tab.layout.columns[1].primary_key)
    assert.is_true(tab.layout.columns[2].primary_key, "position 2 is still part of the key")
    assert.falsy(tab.layout.columns[3].primary_key)
  end)

  it("reads a position the driver hands back as text", function()
    stub_exec_run(function()
      return {
        has_error = false,
        body = vim.json.encode({ results = { { rows = {
          { "a", vim.NIL, "1" }, { "b", vim.NIL, "2" }, { "c", vim.NIL, "0" },
        } } } }),
      }
    end)
    local tab = { layout = sqlite_layout() }
    column.ensure_primary_key(tab)
    assert.is_true(tab.layout.columns[1].primary_key)
    assert.is_true(tab.layout.columns[2].primary_key)
    assert.falsy(tab.layout.columns[3].primary_key)
  end)
end)

describe("editor column schema scoping", function()
  before_each(function() install_stubs() end)
  after_each(function() restore_stubs() end)

  it("pins the layout schema in both the PK subquery and the outer filter", function()
    local calls = stub_exec_run(function() return pk_body(1) end)
    column.ensure_primary_key({ layout = layout_with({
      _conn_name = "dev", schema = "app",
    }) })
    local pk = calls[1]
    assert.truthy(pk:find("n.nspname = 'app'", 1, true))
    assert.truthy(pk:find("c.table_schema = 'app'", 1, true))
  end)

  it("splits a hyphenated or quoted qualifier instead of querying public", function()
    local calls = stub_exec_run(function() return pk_body(1) end)
    column.ensure_primary_key({ layout = layout_with({
      _conn_name = "dev", table_name = "my-schema.users",
    }) })
    assert.truthy(calls[1]:find("c.table_name = 'users'", 1, true))
    assert.truthy(calls[1]:find("c.table_schema = 'my-schema'", 1, true))
  end)

  it("does not serve one schema's cached metadata to another", function()
    local calls = stub_exec_run(function() return pk_body(1) end)
    column.ensure_primary_key({ layout = layout_with({ _conn_name = "dev", schema = "app" }) })
    column.ensure_primary_key({ layout = layout_with({ _conn_name = "dev", schema = "public" }) })
    assert.equals(2, pk_queries(calls))
  end)

  it("extracts the mysql database from a URL that carries a query string", function()
    local calls = stub_exec_run(function() return pk_body(1) end)
    column.ensure_primary_key({ layout = {
      table_name = "users", dialect = "mysql",
      columns = { { name = "id", type = "INT" } },
      _conn_name = "dev",
      connection = "mysql://u:p@h/shop?ssl-mode=REQUIRED",
    } })
    assert.truthy(calls[1]:find("c.TABLE_SCHEMA = 'shop'", 1, true))
  end)

  it("splits enum labels on doubled quotes, not inside them", function()
    -- enum('a''b','c') holds TWO labels; the flat pattern offered a | b | c
    local layout = {
      table_name = "t", dialect = "mysql",
      columns = { { name = "id", type = "INT" }, { name = "status", type = "enum('a''b','c')" } },
      _conn_name = "dev",
    }
    stub_exec_run(function(query)
      -- the enum query reads INFORMATION_SCHEMA.COLUMNS too; the PK query
      -- is the one that joins KEY_COLUMN_USAGE
      if query:find("KEY_COLUMN_USAGE", 1, true) then
        -- mysql PK rows are 4-wide (name, default, EXTRA, IS_PK)
        return { has_error = false, body = vim.json.encode({ results = { { rows = { { "id", vim.NIL, "", 1 } } } } }) }
      end
      return { has_error = false, body = vim.json.encode({ results = { { rows = { { "status", "enum('a''b','c')" } } } } }) }
    end)
    column.ensure_primary_key({ layout = layout })
    local status_col
    for _, c in ipairs(layout.columns) do
      if c.name == "status" then status_col = c end
    end
    assert.same({ "a'b", "c" }, status_col.enum_values)
  end)
end)

-- The metadata parsers read a decoded result body: `"results": [null]`, a
-- null `rows`, or a `[null]` row are all wire shapes, not tables to index.
describe("editor column metadata parsers on hostile wire shapes", function()
  it("skip null/non-table results and rows instead of raising", function()
    local t = column._test
    local body = {
      results = { vim.NIL, { rows = vim.NIL }, { rows = { vim.NIL, { "id", vim.NIL, 1 } } } },
    }
    assert.same({ id = { pk = true } }, t.parse_pk_results(body, "postgres"))
    assert.same({ c = { "a", "b" } },
      t.parse_mysql_enum_body({ results = { vim.NIL, { rows = { vim.NIL, { "c", "enum('a','b')" } } } } }))
    assert.same({ t = { "x" } },
      t.parse_postgres_enum_body({ results = { { rows = { vim.NIL, { "t", "x" } } } } }))
  end)
end)

describe("editor column mssql primary key query", function()
  it("scopes the lookup to the table's schema", function()
    -- there was no mssql template at all, so ensure_primary_key silently
    -- returned without a PK: commit fell back to an all-column WHERE
    local q = column._test.build_pk_query("mssql", "sales.orders", "ERP", nil)
    assert.truthy(q, "mssql has a PK query")
    assert.truthy(q:find("'orders'", 1, true))
    assert.truthy(q:find("'sales'", 1, true))
    assert.truthy(q:find("PRIMARY KEY", 1, true))
  end)

  it("defaults to dbo and honours an explicit schema", function()
    local bare = column._test.build_pk_query("mssql", "orders", "ERP", nil)
    assert.truthy(bare:find("'dbo'", 1, true))
    local explicit = column._test.build_pk_query("mssql", "orders", "ERP", "sales")
    assert.truthy(explicit:find("'sales'", 1, true))
  end)

  it("escapes MySQL backslashes so the literal cannot swallow the query", function()
    -- doubling only `'` let a name ending in `\` escape the closing quote
    local q = column._test.build_pk_query("mysql", "x\\", "db", nil)
    assert.truthy(q:find("'x\\\\'", 1, true), q)
    assert.truthy(q:find("'db'", 1, true), q)
  end)
end)

-- The layout's table_name/database/schema are decoded wire data (or copied
-- from it). `x or ""` keeps the truthy vim.NIL and lets a number/table
-- through, and the name then reached `:gsub`/`..` — raising out of
-- ensure_primary_key, which every cell edit and commit calls unpcall'd.
describe("editor column primary key lookup on hostile layout fields", function()
  it("returns quietly when the table name is not a name", function()
    install_stubs()
    local calls = stub_exec_run(function() return nil end)
    for _, name in ipairs({ vim.NIL, 42, {}, "" }) do
      assert.has_no.errors(function()
        column.ensure_primary_key({
          layout = { table_name = name, dialect = "postgres", columns = {} },
        })
      end)
    end
    assert.same({}, calls)
  end)

  it("treats null or non-string connection metadata as absent", function()
    install_stubs()
    local calls = stub_exec_run(function() return nil end)
    assert.has_no.errors(function()
      column.ensure_primary_key({
        layout = {
          _conn_name = "dev",
          table_name = "users",
          database = 42,
          schema = vim.NIL,
          connection = {},
          dialect = "mysql",
          columns = {},
        },
      })
    end)
    -- mysql sends the PK query and the enum query; both must be built from
    -- the usable name/database, with the null schema simply absent.
    assert.equals(2, #calls)
    assert.is_truthy(calls[1]:find("TABLE_NAME = 'users'", 1, true))
  end)
end)
