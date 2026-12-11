--- Column metadata introspection and primary key detection.
--- Handles building and running SQL queries for PK/enum metadata.

local util = require("poste-db.util")
local notify = require("poste-db.notify")
local const = require("poste-db.constants")
local ident = require("poste-db.ident")
local M = {}

local state = nil
local function get_state()
  if not state then state = require("poste-db.state") end
  return state
end

---------------------------------------------------------------------------
-- Metadata query templates
---------------------------------------------------------------------------

local METADATA_QUERIES = {
  primary_keys = {
    postgres = [[
      SELECT c.column_name, c.column_default,
        CASE WHEN pk.attname IS NOT NULL THEN 1 ELSE 0 END AS IS_PK
      FROM information_schema.columns c
      LEFT JOIN (
        SELECT a.attname FROM pg_index i
        JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
        JOIN pg_class cl ON cl.oid = i.indrelid
        JOIN pg_namespace n ON n.oid = cl.relnamespace
        WHERE i.indisprimary AND cl.relname = %s AND n.nspname = %s
      ) pk ON pk.attname = c.column_name
      WHERE c.table_name = %s AND c.table_schema = %s
    ]],
    mysql = [[
      SELECT c.COLUMN_NAME, c.COLUMN_DEFAULT, c.EXTRA,
        CASE WHEN k.COLUMN_NAME IS NOT NULL THEN 1 ELSE 0 END AS IS_PK
      FROM INFORMATION_SCHEMA.COLUMNS c
      LEFT JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE k
        ON k.TABLE_NAME = c.TABLE_NAME AND k.COLUMN_NAME = c.COLUMN_NAME
        AND k.CONSTRAINT_NAME = 'PRIMARY' AND k.TABLE_SCHEMA = c.TABLE_SCHEMA
      WHERE c.TABLE_NAME = %s
    ]],
    sqlite = [[
      SELECT name AS column_name, dflt_value AS column_default, pk AS IS_PK
      FROM pragma_table_info(%s)
    ]],
    mssql = [[
      SELECT c.COLUMN_NAME AS column_name, c.COLUMN_DEFAULT AS column_default,
        CASE WHEN k.COLUMN_NAME IS NOT NULL THEN 1 ELSE 0 END AS IS_PK
      FROM INFORMATION_SCHEMA.COLUMNS c
      LEFT JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE k
        ON k.TABLE_NAME = c.TABLE_NAME AND k.COLUMN_NAME = c.COLUMN_NAME
        AND k.CONSTRAINT_NAME IN (
          SELECT CONSTRAINT_NAME FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS
          WHERE CONSTRAINT_TYPE = 'PRIMARY KEY'
            AND TABLE_SCHEMA = c.TABLE_SCHEMA AND TABLE_NAME = c.TABLE_NAME)
      WHERE c.TABLE_NAME = %s AND c.TABLE_SCHEMA = %s
    ]],
  },
  enums = {
    postgres = [[
      SELECT t.typname AS type_name, e.enumlabel AS enum_value
      FROM pg_type t
      JOIN pg_enum e ON t.oid = e.enumtypid
      ORDER BY t.typname, e.enumsortorder
    ]],
    mysql = [[
      SELECT COLUMN_NAME, COLUMN_TYPE FROM INFORMATION_SCHEMA.COLUMNS
      WHERE TABLE_NAME = %s AND DATA_TYPE = 'enum'
    ]],
  },
}

--- Cached table metadata, keyed "connection:database:table":
---   { [column_name] = { default = any, pk = true, enum = string[] },
---     _by_type     = { [lowercased type] = string[] } }   -- postgres enums
---
--- The cache holds the METADATA, not "this table was already queried". A
--- boolean hit returned early and never touched the new layout — and PK flags
--- live on a single layout — so the second dataset for a table (a re-run
--- query, a second browser <CR>) had no primary key at all: the commit fell
--- back to an all-column WHERE ("may update several rows") and the PK column
--- turned editable again.
local meta_cache = {}

function M.clear_pk_cache()
  meta_cache = {}
end

---------------------------------------------------------------------------
-- Query builders
---------------------------------------------------------------------------

local function build_pk_query(dialect, table_name, db, schema)
  table_name = util.named(table_name)
  if not table_name then return nil end
  db = util.named(db)
  schema = util.named(schema)
  local template = METADATA_QUERIES.primary_keys[dialect]
  if not template then return nil end
  -- `quote_literal`, not `:gsub(\"'\")`: MySQL reads a backslash as an escape
  -- inside the literal, so a table/schema name ending in `\` escaped the
  -- closing quote and the rest of the query became part of the string.
  local lit = function(s) return ident.quote_literal(s, dialect) end
  local safe_table = lit(table_name)
  if const.is_mysql(dialect) then
    local sql = string.format(template, safe_table)
    if db and db ~= "" then
      sql = sql .. string.format(" AND c.TABLE_SCHEMA = %s", lit(db))
    end
    return sql
  elseif dialect == "postgres" then
    -- The layout's schema (browser node / SQL qualifier) wins; a
    -- schema-qualified table_name is the fallback shape export.lua
    -- documents. Quote-aware split: `my-schema.users`, `"App".users` and
    -- `s$.t` all failed the old [%w_]+ pattern and silently queried
    -- table_schema = 'public' with the whole dotted string as the name.
    local parts = ident.split_qualified(table_name)
    local bare = table_name
    if parts then
      bare = parts[#parts]
      schema = schema or parts[#parts - 1]
    end
    schema = schema or "public"
    safe_table = lit(bare)
    local safe_schema = lit(schema)
    return string.format(template, safe_table, safe_schema, safe_table, safe_schema)
  elseif dialect == "sqlite" then
    return string.format(template, safe_table)
  elseif dialect == "mssql" then
    local parts = ident.split_qualified(table_name)
    local bare = table_name
    if parts then
      bare = parts[#parts]
      schema = schema or parts[#parts - 1]
    end
    schema = schema or "dbo"
    return string.format(template, lit(bare), lit(schema))
  end
  return nil
end

local function build_enum_query(dialect, table_name, db)
  table_name = util.named(table_name)
  if not table_name then return nil end
  db = util.named(db)
  local template = METADATA_QUERIES.enums[dialect]
  if not template then return nil end
  local lit = function(s) return ident.quote_literal(s, dialect) end
  local safe_table = lit(table_name)
  if const.is_mysql(dialect) then
    local sql = string.format(template, safe_table)
    if db and db ~= "" then
      sql = sql .. string.format(" AND TABLE_SCHEMA = %s", lit(db))
    end
    return sql
  elseif dialect == "postgres" then
    return template
  end
  return nil
end

---------------------------------------------------------------------------
-- Query execution helpers
---------------------------------------------------------------------------

-- NB: no src_file is threaded into exec_run — it ignores opts.src_file
-- entirely (write_temp_file makes its own tempname), so this used to ship a
-- phantom filename that showed up nowhere.
local function run_introspection_query(query, connection, database)
  local exec_run = require("poste-db.exec_run")
  local opts = {
    database = database,
    mode = "greedy",
    log_source = "introspect",
  }
  if connection:match("^%w+://") then
    opts.conn_url = connection
  else
    opts.log_extra = { connection = connection }
    local connections = require("poste-db.connections")
    -- Metadata lookup must not block the editor opening an ssh tunnel.
    local resolved, _ = connections.resolve_connection_url(connection, { ensure_tunnel = false })
    if resolved and resolved ~= "" then
      opts.conn_url = resolved
    end
  end
  local parsed = exec_run.run_sql(query, opts)
  if not parsed then return nil end
  -- A refused introspection query and a table that genuinely has no keys arrive
  -- with the same payload the parsers read (no rows), and the caller's cache rule
  -- is "only on success" — so the verdict has to be consulted here, not inferred
  -- from the rows. Returning nil for a failure keeps that promise: the metadata is
  -- absent for this edit and the next one retries, and the user is told which of
  -- the two happened.
  if parsed.has_error then
    local reason = exec_run.first_error(parsed)
    notify.warn("Table metadata lookup failed: " .. tostring(reason or "the server reported a failure"))
    return nil
  end
  local body_ok, body = pcall(vim.json.decode, parsed.body or "{}")
  if not body_ok or not body then return nil end
  return body
end

---------------------------------------------------------------------------
-- Result parsers — body in, column metadata out
--
-- Parsing and applying are separate on purpose: the parsed table is what the
-- cache stores, so a second layout for the same table gets the metadata
-- without a round-trip. Parsers never touch a layout.
---------------------------------------------------------------------------

--- @param body table decoded introspection response
--- @param dialect string
--- @return table map column name -> { default = any, pk = boolean }
local function parse_pk_results(body, dialect)
  local meta = {}
  local is_pk_col_idx = (const.is_mysql(dialect) and 4) or 3
  for _, raw_res in ipairs(util.list(body.results)) do
    -- `results: [null]` / a null `rows` is decoded wire data; indexing or
    -- `ipairs` on it used to abort the whole metadata pass.
    local res = util.result_entry(raw_res)
    if type(res.rows) == "table" then
      for _, row in ipairs(res.rows) do
        if type(row) ~= "table" then goto continue end
        -- `row[1] or ""` keeps a decoded null (truthy userdata), so the
        -- metadata key became the literal "vim.NIL" and never matched the
        -- column — a silent loss of PK/default info rather than a raise.
        local col_name = util.named(row[1])
        if col_name then
          local entry = meta[col_name] or {}
          local col_default = row[2]
          if col_default ~= vim.NIL and col_default ~= nil then
            entry.default = col_default
          end
          local is_pk = row[is_pk_col_idx]
          -- "Part of the key" is any value above zero, not exactly 1: SQLite's
          -- `pragma_table_info` reports `pk` as the column's 1-based POSITION
          -- in the key (0 = not in it), so a composite key's second column
          -- answered 2 and went unflagged — the commit's WHERE then named only
          -- the first column and rewrote every row sharing it. The MySQL and
          -- Postgres templates emit a 0/1 CASE, which this reading covers too.
          -- A driver may hand the number back as text; both spellings count.
          if (type(is_pk) == "number" and is_pk > 0)
              or (type(is_pk) == "string" and is_pk:match("^[1-9]%d*$") ~= nil) then
            entry.pk = true
          end
          meta[col_name] = entry
        end
        ::continue::
      end
    end
  end
  return meta
end

--- MySQL/MariaDB: `SHOW COLUMNS`-style rows carry the enum values inside the
--- type text (`enum('a','b')`).
--- @return table map column name -> string[]
local function parse_mysql_enum_body(body)
  local meta = {}
  for _, raw_res in ipairs(util.list(body.results)) do
    local res = util.result_entry(raw_res)
    if type(res.rows) == "table" then
      for _, row in ipairs(res.rows) do
        if type(row) ~= "table" then goto continue end
        local col_name = util.named(row[1])
        local col_type = util.named(row[2]) or ""
        local values = {}
        -- Doubled-quote aware: enum('a''b','c') holds TWO labels, and the
        -- flat '([^']*)' pattern split the first into a | b — the picker
        -- offered values the column cannot hold and hid the real one.
        local i = 1
        while true do
          local start = col_type:find("'", i, true)
          if not start then break end
          local buf = {}
          local j = start + 1
          while j <= #col_type do
            local c = col_type:sub(j, j)
            if c == "'" then
              if col_type:sub(j + 1, j + 1) == "'" then
                buf[#buf + 1] = "'"
                j = j + 1
              else
                break
              end
            else
              buf[#buf + 1] = c
            end
            j = j + 1
          end
          table.insert(values, table.concat(buf))
          i = j + 1
        end
        if col_name and #values > 0 then
          meta[col_name] = values
        end
        ::continue::
      end
    end
  end
  return meta
end

--- Postgres: `pg_enum` rows pair a type name with one value; the column only
--- names the TYPE, so the result is keyed by type, not by column.
--- @return table map lowercased type name -> string[]
local function parse_postgres_enum_body(body)
  local meta = {}
  for _, raw_res in ipairs(util.list(body.results)) do
    local res = util.result_entry(raw_res)
    if type(res.rows) == "table" then
      for _, row in ipairs(res.rows) do
        if type(row) ~= "table" then goto continue end
        local type_name = util.named(row[1])
        local enum_value = util.named(row[2])
        if type_name and enum_value then
          local key = type_name:lower()
          meta[key] = meta[key] or {}
          table.insert(meta[key], enum_value)
        end
        ::continue::
      end
    end
  end
  return meta
end

--- @return table map column name (mysql) or type name (postgres) -> string[]
local function parse_enum_results(body, dialect)
  if const.is_mysql(dialect) then
    return parse_mysql_enum_body(body)
  elseif dialect == "postgres" then
    return parse_postgres_enum_body(body)
  end
  return {}
end

--- Write cached metadata onto a layout's columns.
--- @param layout table
--- @param meta table|nil cached metadata (see `meta_cache`)
--- @param enums table|nil map column name / type name -> string[]
local function apply_column_meta(layout, meta, enums)
  for _, col in ipairs(layout.columns) do
    local entry = meta and meta[col.name]
    if entry then
      if entry.default ~= nil then col.default = entry.default end
      if entry.pk then col.primary_key = true end
    end
    local values = enums and (enums[col.name] or (col.ctype and enums[col.ctype:lower()]))
    if values then col.enum_values = values end
  end
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

--- Fetch primary key info for a table via SQL query.
--- Sets primary_key=true and default/enum_values on matching columns.
--- @param tab table Tab state with layout
function M.ensure_primary_key(tab)
  if not tab or not tab.layout then return end
  local layout = tab.layout
  -- Every field here is decoded wire data or copied from it (see
  -- format.plan_resultset_layout). `x or ""` keeps a truthy vim.NIL and lets
  -- a number/table through, and the name then reached `:gsub`/`..` unguarded
  -- — aborting every cell edit and commit with an editor error.
  local table_name = util.named(layout.table_name)
  if not table_name then return end

  local sql_state = get_state()
  local connection = util.named(layout._conn_name)
      or util.named(sql_state.context and sql_state.context.connection) or ""
  local database = util.named(layout._database) or util.named(layout.database) or ""
  if database == "" and sql_state.context then
    database = util.named(sql_state.context.database) or ""
  end
  if connection == "" then return end
  local schema = util.named(layout.schema)
  -- Schema in the key: app.users and public.users are different tables with
  -- different keys; the bare-name key served one's metadata to the other.
  local cache_key = connection .. ":" .. database .. ":" .. (schema or "") .. ":" .. table_name
  local cached = meta_cache[cache_key]
  if cached then
    apply_column_meta(layout, cached.columns, cached.enums)
    return
  end

  for _, col in ipairs(layout.columns) do
    if col.primary_key then
      -- Already known (the browser's column list carries `pk` on sqlite and
      -- `key` on mysql): nothing to fetch, nothing to cache.
      return
    end
  end

  local dialect = util.named(layout.dialect) or ""
  local db = database
  local layout_connection = util.named(layout.connection)
  if db == "" and layout_connection then
    -- Strip the query string first: `…/shop?ssl-mode=REQUIRED` answered nil
    -- and the mysql PK query then ran UNSCOPED across every database.
    db = layout_connection:gsub("[?#].*$", ""):match("/([^/]+)$")
  end

  local pk_query = build_pk_query(dialect, table_name, db, schema)
  if not pk_query then
    return
  end

  local log = require("poste-db.log")
  log.debug(string.format("PK introspection: table=%s query=%s conn=%s db=%s", table_name, pk_query, log.redact_url(connection), database))
  local body = run_introspection_query(pk_query, connection, database)
  local columns_meta = (body and body.results) and parse_pk_results(body, dialect) or nil

  local enums_meta
  local enum_query = build_enum_query(dialect, table_name, db)
  if enum_query then
    local enum_body = run_introspection_query(enum_query, connection, database)
    -- run_introspection_query already decodes the JSON body (same as the
    -- PK path); a second decode of the decoded table answered nil and the
    -- picker had no values for a real enum column.
    if enum_body and enum_body.results then
      enums_meta = parse_enum_results(enum_body, dialect)
    end
  end

  apply_column_meta(layout, columns_meta, enums_meta)

  -- Cache only on success so a transient introspection failure is retried
  -- on the next edit/commit instead of being permanently skipped.
  if columns_meta then
    meta_cache[cache_key] = { columns = columns_meta, enums = enums_meta }
  end
end

M._test = {
  parse_pk_results = parse_pk_results,
  parse_mysql_enum_body = parse_mysql_enum_body,
  parse_postgres_enum_body = parse_postgres_enum_body,
  build_pk_query = build_pk_query,
}

return M
