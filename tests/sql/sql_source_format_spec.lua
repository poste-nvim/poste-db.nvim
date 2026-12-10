-- Tests for lua/poste-db/source_format.lua
-- Formatter detection, priority, dialect resolution, and CLI arg building.
-- Detection is made deterministic by stubbing vim.fn.executable (nothing
-- installed) and overriding the cache for specific formatters via
-- M._test.set_detected().

local config_mod = require("poste-db.config")
local sf = require("poste-db.source_format")
local t = sf._test

local function stub_executable(result)
  vim.fn.executable = function() return result or 0 end
end

local function restore_detection()
  t.rediscover()
end

describe("source_format build_formatter_args", function()
  it("replaces __DIALECT__ with the mapped dialect", function()
    local args = t.build_formatter_args({ args = { "format", "--dialect", "__DIALECT__", "-" } }, "mysql")
    assert.same({ "format", "--dialect", "mysql", "-" }, args)
  end)

  it("maps dialect names per formatter", function()
    local fmt = { args = { "--language", "__DIALECT__" }, dialect_map = { postgres = "postgresql" } }
    assert.same({ "--language", "postgresql" }, t.build_formatter_args(fmt, "postgres"))
    assert.same({ "--language", "foo" }, t.build_formatter_args(fmt, "foo"))
  end)

  it("falls back to the formatter default dialect when none resolved", function()
    local fmt = { args = { "--dialect", "__DIALECT__" }, default_dialect = "ansi" }
    assert.same({ "--dialect", "ansi" }, t.build_formatter_args(fmt, ""))
  end)

  it("leaves literal args untouched", function()
    local fmt = { args = { "-" } }
    assert.same({ "-" }, t.build_formatter_args(fmt, "postgres"))
  end)
end)

describe("source_format dialect maps", function()

  it("maps mssql to tsql in every formatter that knows mssql", function()
    local mapped = 0
    for name, fmt in pairs(t.formatters) do
      if fmt.dialect_map and fmt.dialect_map.mssql then
        assert.equals("tsql", fmt.dialect_map.mssql, name .. " must map mssql to tsql")
        mapped = mapped + 1
      end
    end
    assert.is_true(mapped >= 1, "at least one formatter must map mssql")
  end)
end)

describe("source_format _get_priority", function()
  local saved

  before_each(function()
    saved = config_mod.config and config_mod.config.sql_formatters
  end)

  after_each(function()
    config_mod.config.sql_formatters = saved
  end)

  it("returns the built-in default order when unconfigured", function()
    config_mod.config.sql_formatters = nil
    assert.same({ "sqlfluff", "sqlfmt", "sql-formatter", "pg_format" }, t._get_priority())
  end)

  it("honors the configured priority order", function()
    config_mod.config.sql_formatters = { "sqlfmt", "pg_format" }
    assert.same({ "sqlfmt", "pg_format" }, t._get_priority())
  end)

  it("filters out unknown formatter names", function()
    config_mod.config.sql_formatters = { "nope", "sqlfluff", "wat" }
    assert.same({ "sqlfluff" }, t._get_priority())
  end)

  it("falls back to the default when the configured list is empty", function()
    config_mod.config.sql_formatters = {}
    assert.same({ "sqlfluff", "sqlfmt", "sql-formatter", "pg_format" }, t._get_priority())
  end)
end)

describe("source_format best", function()
  before_each(function() stub_executable(0) end)
  after_each(restore_detection)

  it("returns nil when no formatter detected", function()
    assert.is_nil(t.best("postgres"))
    assert.is_nil(t.best())
  end)

  it("returns the first detected formatter in priority order", function()
    t.set_detected({ sqlfmt = true })
    assert.equals("sqlfmt", t.best("postgres"))
  end)

  it("does not pick a Postgres-only formatter for another dialect", function()
    -- pg_format was marked dialect-agnostic and won for mysql
    t.set_detected({ pg_format = true, sqlfmt = true })
    assert.equals("sqlfmt", t.best("mysql"))
    -- with nothing else installed it stays the fallback; format_text then
    -- reports pg_format's own parse failure
    t.set_detected({ pg_format = true })
    assert.equals("pg_format", t.best("postgres"))
  end)

  it("prefers higher-priority installed formatters", function()
    t.set_detected({ sqlfluff = true, sqlfmt = true })
    assert.equals("sqlfluff", t.best("postgres"))
  end)

  it("uses a dialect-mapped formatter for a known dialect", function()
    t.set_detected({ ["sql-formatter"] = true })
    assert.equals("sql-formatter", t.best("postgres"))
  end)

  it("skips a formatter that cannot format the dialect when another can", function()
    -- pg_format is Postgres-only; the dead nested-if returned it for mysql
    -- ahead of an installed sqlfluff, costing a failed 10s-budget run
    t.set_detected({ pg_format = true, sqlfluff = true })
    assert.equals("sqlfluff", t.best("mysql"))
    -- with nothing dialect-capable installed, the first installed is the
    -- fallback (format_text's failure path tries the rest)
    t.set_detected({ pg_format = true })
    assert.equals("pg_format", t.best("mysql"))
  end)
end)

describe("source_format resolve_dialect", function()
  it("reads the ### dialect header from the buffer", function()
    local buf = vim.api.nvim_create_buf(false, true)
    local ok = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, {
      "### dialect MySQL",
      "select 1",
    })
    assert.is_true(ok)
    assert.equals("mysql", t.resolve_dialect(buf))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("falls back to sqlite for poste_sqlite filetype", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "poste_sqlite"
    pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { "select 1" })
    assert.equals("sqlite", t.resolve_dialect(buf))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("returns empty string when nothing applies", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "poste_sql"
    pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { "select 1" })
    assert.equals("", t.resolve_dialect(buf))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("source_format format_text", function()
  before_each(function() stub_executable(0) end)
  after_each(restore_detection)

  it("returns an error when forced to an unknown formatter", function()
    local result, err = t.format_text("select 1", { formatter = "wat" })
    assert.is_nil(result)
    assert.matches("Unknown formatter", err or "")
  end)

  it("returns an error when no formatter is installed", function()
    local result, err = t.format_text("select 1")
    assert.is_nil(result)
    assert.matches("No SQL formatter found", err or "")
  end)
end)

describe("source_format conform registration", function()
  local saved_conform = package.loaded["conform"]

  after_each(function() package.loaded["conform"] = saved_conform end)

  it("publishes the per-filetype mapping conform actually reads", function()
    local conform = { formatters = {}, formatters_by_ft = {} }
    package.loaded["conform"] = conform
    sf.setup_conform()
    -- conform reads formatters_by_ft; the old writer put the functions in
    -- formatters.by_ft, a slot nothing ever looked at
    assert.is_function(conform.formatters_by_ft.poste_sql)
    assert.is_function(conform.formatters_by_ft.poste_sqlite)
    assert.is_nil(conform.formatters.by_ft)
  end)

  it("leaves a user-provided mapping alone", function()
    local mine = function() return { "sqlfluff" } end
    local conform = { formatters = {}, formatters_by_ft = { poste_sql = mine } }
    package.loaded["conform"] = conform
    sf.setup_conform()
    assert.equals(mine, conform.formatters_by_ft.poste_sql)
  end)
end)
