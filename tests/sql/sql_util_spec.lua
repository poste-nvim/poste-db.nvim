local util = require("poste-db.util")
local width = require("poste-db.width")

describe("util utf8 helpers", function()
  it("utf8_char_bytes returns correct byte widths", function()
    assert.equals(1, util.utf8_char_bytes(0x24))
    assert.equals(2, util.utf8_char_bytes(0xC2))
    assert.equals(3, util.utf8_char_bytes(0xE2))
    assert.equals(4, util.utf8_char_bytes(0xF0))
  end)

  it("width.truncate preserves ASCII strings under limit", function()
    -- was util.truncate_displaywidth, a deprecated forwarder to the same
    -- implementation; the maintained name lives next to the width oracle
    assert.equals("hello", width.truncate("hello", 10))
  end)

  it("width.truncate stops before multibyte overflow", function()
    local s = "a│b"
    assert.equals("a│", width.truncate(s, 2))
  end)

  it("width.truncate handles empty strings", function()
    assert.equals("", width.truncate("", 5))
    assert.equals("", width.truncate(nil, 5))
  end)

  it("utf8_safe_cut keeps short strings unchanged", function()
    assert.equals("abc", util.utf8_safe_cut("abc", 10))
    assert.equals("", util.utf8_safe_cut(nil, 10))
  end)

  it("utf8_safe_cut cuts ASCII exactly at the budget", function()
    assert.equals(string.rep("x", 10), util.utf8_safe_cut(string.rep("x", 20), 10))
  end)

  it("utf8_safe_cut backs the cut off a multibyte character", function()
    -- each CJK char is 3 bytes: budget 10 would split the 4th character
    local s = string.rep("\u{6570}", 5)
    assert.equals(string.rep("\u{6570}", 3), util.utf8_safe_cut(s, 10))
  end)

  it("utf8_safe_cut answers empty for a zero or negative budget", function()
    -- A negative budget used to fall through to `s:sub(1, cut)`, and Lua
    -- reads a negative index as from-the-end — `("abc"):sub(1, -1)` is the
    -- whole string, so a caller bug asked for a truncation and got everything.
    assert.equals("abc", util.utf8_safe_cut("abc", 3))
    assert.equals("", util.utf8_safe_cut("abc", 0))
    assert.equals("", util.utf8_safe_cut("abc", -1))
  end)
end)

describe("util ellipsize", function()
  it("leaves strings that fit untouched", function()
    assert.equals("SELECT 1", util.ellipsize("SELECT 1", 20))
    assert.equals("数数数", util.ellipsize("数数数", 6))  -- exactly 6 cells
  end)

  it("cuts in display cells, never mid-glyph, and appends ...", function()
    -- each glyph is 3 bytes but 2 cells; budget 8 minus the ... reserve leaves
    -- 5 cells = two glyphs, and the old byte-based cut landed mid-glyph
    local out = util.ellipsize("数数数数数", 8)
    assert.equals("数数...", out)
    assert.equals(7, vim.fn.strdisplaywidth(out))  -- 4 cells + 3 dots
  end)

  it("budgets display cells, so the result fits the screen budget", function()
    -- 10 CJK chars = 30 bytes but 20 cells: a byte-length check called for
    -- a cut (and split a glyph); a cell budget of 20 fits without one
    local ten_cjk = string.rep("\u{6570}", 10)
    assert.equals(ten_cjk, util.ellipsize(ten_cjk, 20))
    -- and a 10-cell budget produces a valid, on-budget string
    local out = util.ellipsize(ten_cjk, 10)
    assert.equals("数数数...", out)
    assert.is_true(vim.fn.strdisplaywidth(out) <= 10)
  end)

  it("tolerates nil and tiny budgets", function()
    assert.equals("", util.ellipsize(nil, 10))
    assert.equals("a", util.ellipsize("abcdef", 1))
    assert.equals("ab", util.ellipsize("abcdef", 2))
  end)
end)

describe("util.unquote_ident", function()
  it("strips one matching pair of identifier quotes", function()
    assert.equals("users", util.unquote_ident("`users`"))
    assert.equals("users", util.unquote_ident('"users"'))
    assert.equals("", util.unquote_ident('""'))
  end)

  it("keeps names whose ends merely look like quotes", function()
    -- round-56 toml lesson: only a MATCHING pair quotes; a lone leading or
    -- trailing quote is part of the name.
    assert.equals("`users", util.unquote_ident("`users"))
    assert.equals('users"', util.unquote_ident('users"'))
    assert.equals("`", util.unquote_ident("`"))
  end)

  it("tolerates nil and bare names", function()
    assert.equals("", util.unquote_ident(nil))
    assert.equals("users", util.unquote_ident("users"))
  end)
end)

describe("util.named", function()
  it("passes a real name through", function()
    assert.equals("my-blog", util.named("my-blog"))
    -- a name may be whitespace-shaped SQL text, not padding: only the empty
    -- string itself counts as absent
    assert.equals(" ", util.named(" "))
  end)

  it("reads an empty name as absent", function()
    -- the response envelope normalises an unknown connection/database to ""
    -- (exec_run's `or ""`), and readers that only tested nil took it for a
    -- bound target: the chat scope announced a connection with no name, and a
    -- session started with `--database ""`, which the CLI applies as a URL
    -- rewrite — the statement ran with the database stripped off
    assert.is_nil(util.named(""))
    assert.is_nil(util.named(nil))
  end)

  it("reads any non-string as absent", function()
    assert.is_nil(util.named(42))
    assert.is_nil(util.named(true))
    assert.is_nil(util.named({ "db" }))
    assert.is_nil(util.named(vim.NIL), "JSON null decodes to vim.NIL, a truthy userdata")
    assert.is_nil(util.named(function() return "db" end))
  end)
end)

describe("util.one_line", function()
  it("flattens every CR/LF to a space, one byte for one", function()
    local s = 'public."a\nb"'
    assert.equals('public."a b"', util.one_line(s))
    assert.equals(#s, #util.one_line(s), "byte length is preserved for highlight offsets")
    -- CRLF is two bytes and each becomes a space, keeping the length stable.
    assert.equals("a  b c", util.one_line("a\r\nb\rc"))
  end)

  it("always yields a string, with ? for no name", function()
    assert.equals("?", util.one_line(nil))
    assert.equals("42", util.one_line(42))
  end)
end)

describe("util.affected_rows", function()
  it("passes a real count through", function()
    assert.equals(0, util.affected_rows(0))
    assert.equals(7, util.affected_rows(7))
  end)

  it("reads a count that arrived as text as a count", function()
    assert.equals(7, util.affected_rows("7"))
  end)

  it("reads no count at all as nil, including a decoded JSON null", function()
    -- vim.NIL is truthy: left alone it reaches the response envelope as
    -- "something was affected" and a SELECT renders as "0 rows affected"
    assert.is_nil(util.affected_rows(nil))
    assert.is_nil(util.affected_rows(vim.NIL))
  end)

  it("reads unparseable text as nil rather than as a number", function()
    assert.is_nil(util.affected_rows(""))
    assert.is_nil(util.affected_rows("nope"))
  end)
end)

describe("util.each_line", function()
  it("splits on newlines and keeps a trailing empty line", function()
    local lines = {}
    for line in util.each_line("a\nbc\n") do lines[#lines + 1] = line end
    assert.same({ "a", "bc", "" }, lines)
  end)

  it("yields one empty line for nil, matching the old concatenation", function()
    local lines = {}
    for line in util.each_line(nil) do lines[#lines + 1] = line end
    assert.same({ "" }, lines)
  end)
end)

describe("util.trim / util.collapse_ws", function()
  it("trims both ends and reads nil as empty", function()
    assert.equals("abc", util.trim("  abc \t"))
    assert.equals("", util.trim(nil))
    assert.equals("a b", util.trim(" a b "))
  end)

  it("collapses interior whitespace runs to one space", function()
    assert.equals("a b c", util.collapse_ws("  a \t b\n\n c  "))
    assert.equals("", util.collapse_ws(nil))
    assert.equals("SELECT 1", util.collapse_ws("SELECT   1"))
  end)
end)

describe("util.fuzzy_match", function()
  it("matches prefixes and subsequences, case-insensitively", function()
    assert.is_true(util.fuzzy_match("truncate", "tr"))
    assert.is_true(util.fuzzy_match("Insert Into", "ii"))
    assert.is_false(util.fuzzy_match("select", "tr"))
  end)

  it("matches everything on an empty pattern", function()
    assert.is_true(util.fuzzy_match("anything", ""))
    assert.same({}, select(2, util.fuzzy_match("anything", "", true)))
  end)

  it("returns 1-based positions for the browser's highlight path", function()
    local ok, positions = util.fuzzy_match("items", "its", true)
    assert.is_true(ok)
    -- i at 1, t at 2, s at 5
    assert.same({ 1, 2, 5 }, positions)
  end)

  it("returns false without positions when the pattern does not fit", function()
    local ok, positions = util.fuzzy_match("abc", "abd", true)
    assert.is_false(ok)
    assert.is_nil(positions)
  end)
end)

describe("util null/list guards", function()
  it("is_null treats both nil and a decoded JSON null as null", function()
    assert.is_true(util.is_null(nil))
    assert.is_true(util.is_null(vim.NIL))
    -- false is a real value, not null (LEARNINGS #4)
    assert.is_false(util.is_null(false))
    assert.is_false(util.is_null(""))
    assert.is_false(util.is_null({}))
  end)

  it("list yields an ipairs-safe table for JSON null and non-tables", function()
    assert.same({}, util.list(vim.NIL))
    assert.same({}, util.list(nil))
    assert.same({}, util.list("not a list"))
    local arr = { 1, 2, 3 }
    assert.equals(arr, util.list(arr))
  end)

  it("records keeps only table entries of a decoded listing", function()
    local first, second = { name = "a" }, { name = "b" }
    assert.same({ first, second },
      util.records({ first, vim.NIL, 42, "x", second }))
    assert.same({}, util.records(vim.NIL))
    assert.same({}, util.records("not a list"))
  end)

  it("record_names keeps the usable names of a decoded listing", function()
    assert.same({ "a", "b" }, util.record_names({
      { name = "a" }, vim.NIL, 42, { name = vim.NIL }, { name = "" },
      { name = "b" },
    }))
    assert.same({}, util.record_names(vim.NIL))
    assert.same({}, util.record_names("not a list"))
  end)
end)

describe("util non-finite handling", function()
  it("is_non_finite recognises only the three doubles JSON cannot carry", function()
    assert.is_true(util.is_non_finite(math.huge))
    assert.is_true(util.is_non_finite(-math.huge))
    assert.is_true(util.is_non_finite(0 / 0))
    assert.is_false(util.is_non_finite(1))
    assert.is_false(util.is_non_finite("inf"))
    assert.is_false(util.is_non_finite(nil))
  end)

  it("finite_number falls back for an out-of-range literal instead of summing inf", function()
    -- a corrupt stream's `execution_time_ms: 1e999` decodes to math.huge
    assert.equals(0, util.finite_number(1e999, 0))
    assert.equals(0, util.finite_number("nope", 0))
    assert.equals(3, util.finite_number("3", 0))
    assert.is_nil(util.finite_number(vim.NIL, nil))
  end)

  it("finite_number clamps a finite magnitude past the exact-integer range", function()
    -- 1e300 is finite, but %d clamps it to the int64 ceiling and log10 makes
    -- a 301-digit gutter: both are nonsense for a row/byte count.
    assert.equals(util.MAX_SAFE_INTEGER, util.finite_number(1e300, 0))
    assert.equals(-util.MAX_SAFE_INTEGER, util.finite_number(-1e300, 0))
    assert.equals(42, util.finite_number(42, 0))
  end)

  it("affected_rows reads an infinite count as no count", function()
    assert.is_nil(util.affected_rows(1e999))
  end)

  it("json_encode_safe spells non-finite leaves as the binary does", function()
    assert.equals('{"x":"Infinity"}', util.json_encode_safe({ x = math.huge }))
    assert.equals('[1,"NaN","-Infinity"]',
      util.json_encode_safe({ 1, 0 / 0, -math.huge }))
  end)

  it("json_encode_safe encodes ordinary values unchanged", function()
    assert.equals('{"a":1}', util.json_encode_safe({ a = 1 }))
    assert.equals("null", util.json_encode_safe(nil))
  end)

  it("json_encode_safe answers nil for a cycle instead of overflowing", function()
    local t = {}
    t.self = t
    assert.is_nil(util.json_encode_safe(t))
  end)

  it("json_encode_safe allows a table referenced twice (a DAG, not a cycle)", function()
    local shared = { 1 }
    assert.same({ a = { 1 }, b = { 1 } },
      vim.json.decode(util.json_encode_safe({ a = shared, b = shared })))
  end)
end)

describe("util.exec_file_args", function()
  local state = require("poste-db.state")

  it("builds the shared exec-file argv with the env and defaults", function()
    local saved = state.current_env
    state.current_env = nil
    assert.same({
      "exec-file", "/tmp/q.sql", "--env", "dev", "--mode", "greedy",
      "--max-rows", "0", "--json",
    }, util.exec_file_args("/tmp/q.sql", {}))
    state.current_env = saved
  end)

  it("passes timeout and max_rows only when they are real values", function()
    local saved = state.current_env
    state.current_env = "prod"
    assert.same({
      "exec-file", "a.sql", "--env", "prod", "--mode", "transaction",
      "--timeout", "5", "--max-rows", "1000", "--json",
    }, util.exec_file_args("a.sql", { mode = "transaction", timeout = 5, max_rows = 1000 }))
    -- max_rows 0 is a value (unlimited), not "omit the flag"
    local zero = util.exec_file_args("a.sql", { max_rows = 0 })
    assert.equals("0", zero[#zero - 1])
    state.current_env = saved
  end)

  it("omits --connection/--database for a blank or null target", function()
    for _, v in ipairs({ nil, "", vim.NIL }) do
      local argv = table.concat(util.exec_file_args("a.sql", { conn_url = v, database = v }), " ")
      assert.is_nil(argv:find("--connection", 1, true))
      assert.is_nil(argv:find("--database", 1, true))
    end
    local argv = util.exec_file_args("a.sql", { conn_url = "pg://h", database = "db" })
    assert.equals("db", argv[#argv])
    assert.equals("--database", argv[#argv - 1])
    assert.equals("pg://h", argv[#argv - 2])
    assert.equals("--connection", argv[#argv - 3])
  end)
end)
