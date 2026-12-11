local mapping = require("poste-db.import.mapping")

describe("import mapping coerce_value", function()
  it("maps empty input to null-ish sentinels", function()
    assert.equals(vim.NIL, mapping.coerce_value(nil, "int"))
    assert.equals(vim.NIL, mapping.coerce_value(vim.NIL, "text"))
    assert.is_nil(mapping.coerce_value("", "text"))
    assert.is_nil(mapping.coerce_value("   ", "text"), "whitespace-only is empty")
  end)

  it("preserves JSON string values that look like CSV sentinels", function()
    -- JSON strings are data: `""`, "NULL" and surrounding spaces are literal
    -- text, unlike the CSV spellings of null/omitted.
    assert.equals("", mapping.coerce_value("", "text", "json"))
    assert.equals("   ", mapping.coerce_value("   ", "text", "json"))
    assert.equals("NULL", mapping.coerce_value("NULL", "text", "json"))
    assert.equals("null", mapping.coerce_value("null", "text", "json"))
    assert.equals("  padded  ", mapping.coerce_value("  padded  ", "text", "json"))
  end)

  it("keeps the CSV sentinel behavior for text cells", function()
    assert.is_nil(mapping.coerce_value("", "text"))
    assert.equals(vim.NIL, mapping.coerce_value("NULL", "text"))
  end)

  it("maps NULL spellings to vim.NIL", function()
    assert.equals(vim.NIL, mapping.coerce_value("NULL", "int"))
    assert.equals(vim.NIL, mapping.coerce_value("(NULL)", "text"))
    assert.equals("NULLish", mapping.coerce_value("NULLish", "text"), "prefix is not NULL")
  end)

  it("treats a non-string column type as untyped instead of raising", function()
    -- col_type comes off a decoded introspection response; a number/table
    -- there used to reach `:lower()` and abort the import mid-run. Untyped
    -- keeps the older permissive reading (`is_numeric("")` is true), so the
    -- digit string coerces to a number.
    for _, ct in ipairs({ 42, { nested = true }, vim.NIL, false }) do
      assert.equals(42, mapping.coerce_value("42", ct))
    end
  end)

  it("maps NULL/boolean spellings case-insensitively", function()
    -- CSV producers disagree on case: null (JSON tools), Null (report
    -- exports), True/False (Python csv). Only the all-lower and all-upper
    -- spellings used to coerce.
    assert.equals(vim.NIL, mapping.coerce_value("null", "int"))
    assert.equals(vim.NIL, mapping.coerce_value("Null", "text"))
    assert.equals(vim.NIL, mapping.coerce_value("(null)", "text"))
    assert.is_true(mapping.coerce_value("True", "boolean"))
    assert.is_true(mapping.coerce_value("TRUE", "bool"))
    assert.is_false(mapping.coerce_value("False", "boolean"))
    assert.equals("true-ish", mapping.coerce_value("true-ish", "text"), "prefix is not a boolean")
    assert.equals("nullify", mapping.coerce_value("nullify", "text"), "prefix is not NULL")
  end)

  it("reads true/false as a boolean only where a boolean fits", function()
    -- Coerced into a text column the Lua boolean becomes an unquoted TRUE in
    -- the INSERT: postgres rejects it, MySQL stores 1. The file said "true";
    -- the row holds something else. So the word is data unless the column can
    -- hold a boolean — including MySQL's spellings of one.
    assert.equals("True", mapping.coerce_value("True", "varchar"))
    assert.equals("true", mapping.coerce_value("true", "text"))
    assert.equals("FALSE", mapping.coerce_value("FALSE", "int"))
    assert.equals("true", mapping.coerce_value("true", "character varying(50)"))
    assert.is_true(mapping.coerce_value("true", "tinyint(1)"), "MySQL boolean")
    assert.is_false(mapping.coerce_value("false", "BIT"))
    assert.is_true(mapping.coerce_value("true", "bit(1)"))
    assert.is_true(mapping.coerce_value("true", ""), "no type from introspection stays permissive")
  end)

  it("coerces 1/0 only for boolean columns", function()
    assert.is_true(mapping.coerce_value("1", "boolean"), "1/0 only for boolean columns")
    assert.is_false(mapping.coerce_value("0", "bool"))
    assert.equals(1, mapping.coerce_value("1", "int"), "1 stays numeric on non-boolean columns")
  end)

  it("keeps numbers as numbers when they parse cleanly", function()
    assert.equals(42, mapping.coerce_value(" 42 ", "int"))
    assert.equals(3.5, mapping.coerce_value("3.5", "decimal"))
    assert.equals(-7, mapping.coerce_value("-7", "bigint"))
    assert.equals("1e3", mapping.coerce_value("1e3", "int"), "exponent form does not match the numeric pattern")
  end)

  it("leaves a fraction headed for an integer column as a string", function()
    -- The integer guard refuses to round, so the cell keeps the text it was
    -- given and the database decides. Rounding here would store 3 (or 4) for a
    -- file that said 3.7, with nothing left to show the mismatch.
    assert.equals("3.7", mapping.coerce_value("3.7", "integer"))
    assert.equals(3, mapping.coerce_value("3.0", "integer"), "integral floats still coerce to number")
  end)

  it("returns strings for everything else", function()
    assert.equals("abc", mapping.coerce_value("abc", "int"))
    assert.equals("2026-01-02", mapping.coerce_value("2026-01-02", "date"))
  end)

  it("keeps digits a double cannot hold", function()
    -- a double has 53 bits of mantissa: parsing these moves their own digits,
    -- so the cell stays text and dml emits the exact digits it was given
    assert.equals("9050341234567890123",
      mapping.coerce_value("9050341234567890123", "bigint"))
    assert.equals("2084515900853196878",
      mapping.coerce_value("2084515900853196878", "int8"))
    assert.equals(4503599627370496, mapping.coerce_value("4503599627370496", "bigint"),
      "within 2^52 the number survives and still coerces")
  end)

  it("lets the column type decide what a digit-string means", function()
    -- `007` is the text 007 in a varchar column and the number 7 in an int
    -- column; coercing unconditionally rewrote the former (and emitted it bare)
    assert.equals("007", mapping.coerce_value("007", "varchar"))
    assert.equals("1.50", mapping.coerce_value("1.50", "text"))
    assert.equals("42", mapping.coerce_value("42", "character varying"))
    assert.equals(7, mapping.coerce_value("007", "int"))
    assert.equals(1.5, mapping.coerce_value("1.50", "numeric(10,2)"),
      "suffixed type names are matched on their root word")
    assert.equals(42, mapping.coerce_value("42", "INT4"), "dialect spellings normalize too")
  end)

  it("reads a ClickHouse type through its Nullable wrapper", function()
    -- the importer gets the declared name as introspection spells it, and
    -- `Nullable(...)` says only that the value may be missing: the column still
    -- holds integers, so `007` in it is the number 7 and `1` in a nullable
    -- boolean is the boolean, not the text
    assert.equals(42, mapping.coerce_value("42", "Nullable(Int32)"))
    assert.equals(7, mapping.coerce_value("007", "LowCardinality(Nullable(Int32))"))
    assert.is_true(mapping.coerce_value("1", "Nullable(Bool)"))
    assert.equals("007", mapping.coerce_value("007", "Nullable(String)"), "a nullable text column keeps its digits")
  end)

  it("guards fractions for the integer names ClickHouse spells with widths", function()
    -- `UInt64` is an integer column and a fraction must not be silently
    -- rounded on the way in; the guard asks the same root-word question the
    -- editor and the alignment check ask
    assert.equals("3.7", mapping.coerce_value("3.7", "UInt64"))
    assert.equals("3.7", mapping.coerce_value("3.7", "Nullable(BigInt)"), "the guard reaches through the wrapper")
    assert.equals(3.7, mapping.coerce_value("3.7", "Nullable(Decimal(10, 2))"), "a decimal column takes it")
  end)
end)

describe("import mapping build_column_map", function()
  local table_cols = {
    { name = "ID", col_type = "int", is_pk = true },
    { name = "Name", col_type = "text", is_pk = false },
    { name = "Bonus", col_type = "decimal", is_pk = false },
  }

  it("matches case-insensitively and tracks order", function()
    local col_map, unmatched_import, unmatched_table = mapping.build_column_map(
      { "name", "id" }, table_cols)
    assert.equals(2, #col_map)
    assert.equals("Name", col_map[1].table_col.name, "name matches first by import order")
    assert.equals("ID", col_map[2].table_col.name)
    local unmatched_names = vim.tbl_map(function(tc) return tc.name end, unmatched_table)
    assert.same({ "Bonus" }, unmatched_names)
    assert.same({}, unmatched_import)
  end)

  it("reports unmatched columns on both sides", function()
    local col_map, unmatched_import, unmatched_table = mapping.build_column_map(
      { "id", "ghost" }, table_cols)
    assert.equals(1, #col_map)
    assert.same({ "ghost" }, unmatched_import)
    assert.equals(2, #unmatched_table, "Name and Bonus unmatched")
  end)

  it("skips a table column whose name is not a string", function()
    -- a malformed introspection row can carry null/number where a name
    -- belongs; `tc.name:lower()` used to abort the mapping
    local cols = {
      { name = "id", col_type = "int" },
      { name = vim.NIL, col_type = "text" },
      { name = 42, col_type = "text" },
    }
    local col_map, _, unmatched_table = mapping.build_column_map({ "id" }, cols)
    assert.equals(1, #col_map)
    assert.equals(2, #unmatched_table)
  end)
end)

describe("import mapping build_row_values", function()
  it("places values by table index and leaves gaps nil", function()
    local col_map = {
      { import_idx = 2, table_idx = 3 },
      { import_idx = 1, table_idx = 1 },
    }
    local row = { "a", "b", "c" }
    assert.same({ "a", nil, "b" }, mapping.build_row_values(row, col_map))
  end)
end)

describe("import mapping validate_and_type", function()
  local table_cols = {
    { name = "id", col_type = "int", is_pk = true },
    { name = "name", col_type = "text", is_pk = false },
  }

  local function col_map()
    return {
      { import_idx = 1, import_name = "id", table_col = table_cols[1], table_idx = 1 },
      { import_idx = 2, import_name = "name", table_col = table_cols[2], table_idx = 2 },
    }
  end

  it("separates valid rows from rows with null primary keys", function()
    local import_rows = {
      { "1", "alice" },
      { "NULL", "bob" },
    }
    local valid, bad = mapping.validate_and_type(import_rows, col_map())
    assert.equals(1, #valid)
    assert.same({ 1, "alice" }, valid[1])
    assert.equals(1, #bad)
    assert.matches("primary key column 'id' cannot be null", bad[1].errors[1])
    -- row_idx is reported as ri+1, i.e. the line number in the original file
    -- counting the header row — pinned as-is.
    assert.equals(3, bad[1].row_idx)
  end)

  it("allows null PK when the column is auto-generated", function()
    local cols = col_map()
    cols[1].table_col = { name = "id", col_type = "int", is_pk = true, extra = "auto_increment" }
    local valid, bad = mapping.validate_and_type({ { "NULL", "x" } }, cols)
    assert.equals(1, #valid)
    assert.equals(0, #bad)
  end)

  it("does not raise when a null PK column carries a JSON-null extra", function()
    -- `extra` is decoded wire data; `extra:find` on vim.NIL aborted the preview
    local cols = col_map()
    cols[1].table_col = { name = "id", col_type = "int", is_pk = true, extra = vim.NIL }
    local ok, valid, bad = pcall(mapping.validate_and_type, { { "NULL", "x" } }, cols)
    assert.is_true(ok)
    assert.equals(0, #valid)
    assert.equals(1, #bad)
  end)
end)

describe("import mapping the file to the INSERT, end to end", function()
  -- mapping and dml are the two halves of one promise: what the cell says is
  -- what the column stores. Either half alone can look right and still
  -- rewrite the value, so this drives the real chain (validate_and_type ->
  -- normalize_columns -> generate_insert) the way import/execute does.
  local table_cols = {
    { name = "id", col_type = "bigint", is_pk = true },
    { name = "code", col_type = "varchar(20)", is_pk = false },
    { name = "active", col_type = "boolean", is_pk = false },
    { name = "note", col_type = "text", is_pk = false },
  }
  local col_map = {
    { import_idx = 1, import_name = "id", table_col = table_cols[1], table_idx = 1 },
    { import_idx = 2, import_name = "code", table_col = table_cols[2], table_idx = 2 },
    { import_idx = 3, import_name = "active", table_col = table_cols[3], table_idx = 3 },
    { import_idx = 4, import_name = "note", table_col = table_cols[4], table_idx = 4 },
  }

  local function insert_of(row)
    local dml = require("poste-db.dml")
    local valid = mapping.validate_and_type({ row }, col_map)
    return dml.generate_insert("public", "t", mapping.normalize_columns(table_cols),
      valid[1], "postgres")
  end

  it("keeps text in a text column and a number in a numeric one", function()
    assert.equals([[INSERT INTO "public"."t" ("id", "code", "active", "note") VALUES (42, '007', NULL, 'true');]],
      insert_of({ "42", "007", "NULL", "true" }))
  end)

  it("writes a real boolean where a boolean belongs", function()
    assert.equals([[INSERT INTO "public"."t" ("id", "code", "active", "note") VALUES (1, 'x', TRUE, NULL);]],
      insert_of({ "1", "x", "true", "NULL" }))
  end)

  it("omits a column the file has nothing for", function()
    -- an empty cell is 'leave this column out' (DEFAULT applies), not NULL
    local dml = require("poste-db.dml")
    local cols = { { name = "id", col_type = "bigint", is_pk = true },
                   { name = "note", col_type = "text", is_pk = false } }
    local cm = { { import_idx = 1, import_name = "id", table_col = cols[1], table_idx = 1 } }
    local valid = mapping.validate_and_type({ { "7" } }, cm)
    assert.equals([[INSERT INTO "public"."t" ("id") VALUES (7);]],
      dml.generate_insert("public", "t", mapping.normalize_columns(cols), valid[1], "postgres"))
  end)

  it("imports the literal text [Auto] instead of the editor placeholder", function()
    local dml = require("poste-db.dml")
    local cols = { { name = "id", col_type = "bigint", is_pk = true },
                   { name = "note", col_type = "text", is_pk = false } }
    local cm = {
      { import_idx = 1, import_name = "id", table_col = cols[1], table_idx = 1 },
      { import_idx = 2, import_name = "note", table_col = cols[2], table_idx = 2 },
    }
    local valid = mapping.validate_and_type({ { "1", "[Auto]" } }, cm)
    assert.equals(
      [[INSERT INTO "public"."t" ("id", "note") VALUES (1, '[Auto]');]],
      dml.generate_insert("public", "t", mapping.normalize_columns(cols), valid[1], "postgres", nil, false))
  end)
end)
