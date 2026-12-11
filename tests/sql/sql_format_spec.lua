--- Tests for format.lua helpers not covered elsewhere: timezone-aware
--- datetime rendering and the translated-SQL footnote.
---
--- Regression for the footnote: the raw original_sql was concatenated into a
--- buffer line, so a multi-line statement produced lines with embedded
--- newlines — nvim_buf_set_lines rejects those and the whole response render
--- aborted with "SQL execution error".

local sql_format = require("poste-db.format")
local width = require("poste-db.width")

--- Local UTC offset (seconds east of UTC), derived independently of the
--- module under test by comparing local and UTC renderings of one instant.
local function utc_offset()
  local now = os.time()
  return os.time(os.date("*t", now)) - os.time(os.date("!*t", now))
end

describe("format format_datetime_local", function()
  local dt = sql_format._test.format_datetime_local

  it("leaves strings without a timezone indicator unchanged", function()
    assert.equals("2026-01-01 12:00:00", dt("2026-01-01 12:00:00"))
    assert.equals("2026-01-01T12:00:00.123456", dt("2026-01-01T12:00:00.123456"))
    assert.equals("", dt(""))
    assert.equals("not a date", dt("not a date"))
  end)

  it("converts a Z (UTC) timestamp to the local wall clock", function()
    -- Regression: the old implementation dropped the offset entirely, so a
    -- `Z` timestamp rendered its UTC fields verbatim regardless of timezone.
    local fields = { year = 2026, month = 1, day = 1, hour = 12, min = 0, sec = 0 }
    local epoch_utc = os.time(fields) + utc_offset()
    local expected = os.date("%Y-%m-%d %H:%M:%S", epoch_utc)
    assert.equals(expected, dt("2026-01-01T12:00:00Z"))
  end)

  it("honors a +hh:mm offset", function()
    local fields = { year = 2026, month = 6, day = 15, hour = 12, min = 0, sec = 0 }
    -- `+05:30` means the fields are 5h30m ahead of UTC.
    local epoch_utc = os.time(fields) + utc_offset() - (5 * 3600 + 30 * 60)
    local expected = os.date("%Y-%m-%d %H:%M:%S", epoch_utc)
    assert.equals(expected, dt("2026-06-15T12:00:00+05:30"))
  end)

  it("honors a -hh:mm offset", function()
    local fields = { year = 2026, month = 6, day = 15, hour = 8, min = 30, sec = 0 }
    local epoch_utc = os.time(fields) + utc_offset() + (4 * 3600 + 30 * 60)
    local expected = os.date("%Y-%m-%d %H:%M:%S", epoch_utc)
    assert.equals(expected, dt("2026-06-15 08:30:00-04:30"))
  end)

  it("carries a fractional-seconds suffix through the conversion", function()
    -- The sub-second part used to be swallowed by the timestamp scan, so a
    -- timestamp(6) cell rendered without the fraction its value carries.
    local fields = { year = 2026, month = 1, day = 1, hour = 12, min = 0, sec = 0 }
    local epoch_utc = os.time(fields) + utc_offset()
    local expected = os.date("%Y-%m-%d %H:%M:%S", epoch_utc) .. ".123456"
    assert.equals(expected, dt("2026-01-01T12:00:00.123456Z"))
  end)

  it("carries the fraction through an offset conversion too", function()
    local fields = { year = 2026, month = 6, day = 15, hour = 12, min = 0, sec = 0 }
    local epoch_utc = os.time(fields) + utc_offset() - (5 * 3600 + 30 * 60)
    local expected = os.date("%Y-%m-%d %H:%M:%S", epoch_utc) .. ".5"
    assert.equals(expected, dt("2026-06-15T12:00:00.5+05:30"))
  end)

  it("keeps a pre-1900 timestamp as written when os.time cannot represent it", function()
    -- macOS/LuaJIT os.time answers -1 (not a raise) for fields it cannot
    -- represent; the offset arithmetic then rendered year 1900 as 1829.
    -- The direct call can succeed while the UTC read-back inside
    -- local_utc_offset still fails, so the pinned invariant is: the answer
    -- is either the untouched string or the CORRECT local conversion —
    -- never a garbage date.
    local wall = os.time({ year = 1900, month = 1, day = 1, hour = 0, min = 0, sec = 0 })
    local out = dt("1900-01-01T00:00:00Z")
    assert.is_true(out == "1900-01-01T00:00:00Z"
      or (wall ~= -1 and out == os.date("%Y-%m-%d %H:%M:%S", wall + utc_offset())), out)
  end)

  it("leaves impossible calendar fields as written instead of normalizing them", function()
    -- os.time normalizes overflow: Feb 30 rendered as March 2 and month 13
    -- became the next January, so the panel showed an instant the value never
    -- named. Returning the original text keeps the value honest.
    assert.equals("2026-02-30T12:00:00Z", dt("2026-02-30T12:00:00Z"))
    assert.equals("2026-13-01T12:00:00Z", dt("2026-13-01T12:00:00Z"))
    assert.equals("2026-02-29T00:00:00Z", dt("2026-02-29T00:00:00Z"))
    assert.equals("2026-01-01T12:00:00+99:99", dt("2026-01-01T12:00:00+99:99"))
  end)

  it("still converts a real leap day", function()
    local fields = { year = 2024, month = 2, day = 29, hour = 0, min = 0, sec = 0 }
    local epoch_utc = os.time(fields) + utc_offset()
    assert.equals(os.date("%Y-%m-%d %H:%M:%S", epoch_utc), dt("2024-02-29T00:00:00Z"))
  end)

  it("never renders a converted timestamp with a five-digit year", function()
    local out = dt("9999-12-31T23:59:59-14:00")
    assert.equals("9999-12-31T23:59:59-14:00", out)
  end)
end)

describe("format translated-SQL footnote", function()
  it("flattens multi-line original_sql so no rendered line contains a newline", function()
    local data = {
      type = "resultset",
      connection = "mysql://dev",
      database = "db",
      dialect = "mysql",
      total_rows = 1,
      results = { {
        columns = { { name = "id", type = "INT" } },
        rows = { { 1 } },
        row_count = 1,
        original_sql = "SELECT id\nFROM t\nWHERE id > 0",
        translated_sql = "SELECT id FROM t WHERE id > 0",
      } },
    }
    local lines, meta = sql_format.format_dataset({ body = vim.json.encode(data) })
    assert.equals("resultset", meta.type)
    assert.is_true(#lines > 1)
    for i, l in ipairs(lines) do
      assert.truthy(type(l) == "string" and not l:find("\n", 1, true),
        "line " .. i .. " contains a newline")
    end
    assert.truthy(vim.tbl_contains(lines, function(l)
      return l:find("SELECT id FROM t WHERE id > 0", 1, true) ~= nil
    end, { predicate = true }))
  end)

  it("keeps every wrapped footnote row inside the panel width", function()
    local save = vim.o.columns
    vim.o.columns = 80
    local parts = {}
    for i = 1, 40 do parts[i] = "column_" .. i end
    local sql = "SELECT " .. table.concat(parts, ", ")
    local lines = sql_format.format_dataset({ body = vim.json.encode({
      type = "resultset", connection = "mysql://dev", database = "db",
      dialect = "mysql", total_rows = 1,
      results = { {
        columns = { { name = "id", type = "INT" } },
        rows = { { 1 } }, row_count = 1,
        original_sql = sql, translated_sql = sql,
      } },
    }) })
    vim.o.columns = save
    local marker
    for i, l in ipairs(lines) do
      if l:find("⚡", 1, true) then marker = i end
    end
    assert.is_truthy(marker, "no ⚡ footnote row rendered")
    local rows = 0
    for i = marker, #lines do
      -- the marker row, then each continuation carries the 5-cell pad
      if i > marker and lines[i]:sub(1, 5) ~= "     " then break end
      rows = rows + 1
      assert.is_true(width.display_width(lines[i]) <= 76,
        ("footnote row %d is %d cells wide: %s"):format(i,
          width.display_width(lines[i]), lines[i]))
    end
    assert.is_true(rows > 1, "expected the footnote to wrap into several rows")
  end)
end)

describe("format wrap_text (error box)", function()
  it("wraps ASCII at the width boundary", function()
    local wrapped = sql_format._test.wrap_text(string.rep("a", 200), 78)
    assert.equals(3, #wrapped)
    assert.equals(78, #wrapped[1])
    assert.equals(78, #wrapped[2])
    assert.equals(string.rep("a", 44), wrapped[3])
  end)

  it("never splits a multibyte character (valid UTF-8 only)", function()
    -- CJK chars are 3 bytes / 2 display columns: a byte cut at width 78
    -- landed mid-character and put invalid UTF-8 into the buffer.
    local cjk = string.rep("数", 60) -- 120 display columns, 180 bytes
    local wrapped = sql_format._test.wrap_text(cjk, 78)
    assert.is_true(#wrapped >= 2)
    for _, l in ipairs(wrapped) do
      assert.equals(cjk:sub(1, 1), l:sub(1, #cjk:sub(1, 1)), "line kept its character")
      assert.equals(0, vim.fn.strchars(l) - vim.fn.strcharlen(l), "line is char-aligned")
    end
    local recombined = table.concat(wrapped)
    assert.equals(cjk, recombined)
  end)

  it("terminates on a budget narrower than one character", function()
    -- a 2-column glyph cannot fit in 1 cell: the cut must still take it whole
    -- rather than loop forever on an empty prefix
    local wrapped = sql_format._test.wrap_text(string.rep("数", 4), 1)
    assert.equals(4, #wrapped)
    assert.equals(string.rep("数", 4), table.concat(wrapped))
  end)

  it("wraps a mixed ASCII/CJK error message without corrupting it", function()
    local err = "relation 「ユーザーマスタ」 does not exist 数" .. string.rep("x", 100)
    local wrapped = sql_format._test.wrap_text(err, 78)
    assert.equals(err, table.concat(wrapped))
    for _, l in ipairs(wrapped) do
      assert.is_true(vim.fn.strdisplaywidth(l) <= 78)
    end
  end)
end)

describe("format dataset default page size", function()
  local dataset = require("poste-db.dataset")

  local function body(rows)
    return vim.json.encode({
      type = "resultset",
      total_rows = rows,
      results = { {
        columns = { { name = "id", type = "INT" } },
        rows = vim.tbl_map(function(i) return { i } end, vim.fn.range(rows)),
        row_count = rows,
      } },
      connection = "",
      database = "",
      dialect = "postgres",
    })
  end

  before_each(function()
    dataset.set_page_size(50)
  end)

  it("renders the configured default page size for the first page", function()
    dataset.set_page_size(4)
    local _, meta = sql_format.format_dataset({ body = body(10) })
    assert.equals("resultset", meta.type)
    assert.equals(4, meta.row_count)
  end)

  it("falls back to 50 when unconfigured", function()
    local _, meta = sql_format.format_dataset({ body = body(70) })
    assert.equals(50, meta.row_count)
  end)
end)

describe("format render_view empty view", function()
  local function layout()
    return sql_format.plan_resultset_layout({
      type = "resultset",
      total_rows = 3,
      results = { {
        columns = { { name = "id", type = "INT" }, { name = "name", type = "TEXT" } },
        rows = { { 1, "a" }, { 2, "b" }, { 3, "c" } },
        row_count = 3,
      } },
      connection = "", database = "", dialect = "postgres",
    })
  end

  it("says (empty) when the view has no rows at all", function()
    -- A filter or search that matched nothing rendered a bare table with two
    -- borders and no rows — indistinguishable from a rendering failure.
    local lines, meta = sql_format.render_view(layout(), {}, 1, 0)
    assert.equals(0, meta.row_count)
    local rendered = table.concat(lines, "\n")
    assert.truthy(rendered:find("(empty)", 1, true))
  end)

  it("keeps the borders and the header around the (empty) row", function()
    local lines = sql_format.render_view(layout(), {}, 1, 0)
    assert.equals(6, #lines)
    assert.truthy(lines[1]:find("┌", 1, true))
    assert.truthy(lines[2]:find("id", 1, true))
    assert.truthy(lines[3]:find("├", 1, true))
    assert.truthy(lines[4]:find("│", 1, true))   -- the blank cell row
    assert.equals("  (empty)", lines[5])
    assert.truthy(lines[6]:find("└", 1, true))
  end)

  it("does not divide by a zero page size (nan page arithmetic)", function()
    -- ceil(0/0) is nan: math.min(page, nan) hid it, but the page bounds were
    -- one refactor away from leaking it into start_pos.
    local _, meta = sql_format.render_view(layout(), {}, 1, 0)
    assert.equals(0, meta.row_count)
    assert.equals(0, meta.total_rows)
  end)

  it("reads a non-finite or null total_rows from the row list", function()
    -- `1e999` decodes to math.huge: the gutter width became inf and
    -- string.rep raised "not enough memory" while the panel rendered.
    for _, total in ipairs({ 1e999, vim.NIL, "x" }) do
      local data = {
        type = "resultset",
        total_rows = total,
        total_execution_time_ms = vim.NIL,
        results = { { columns = { { name = "id" } }, rows = { { 1 } } } },
      }
      local ok, planned = pcall(sql_format.plan_resultset_layout, data)
      assert.is_true(ok, "planning must not raise for total_rows=" .. tostring(total))
      assert.equals(1, planned.total_rows)
      assert.equals(0, planned.execution_time_ms)
      assert.is_true(pcall(sql_format.render_page, planned, 1, 10))
    end
  end)

  it("still renders a view that has rows", function()
    local lines, meta = sql_format.render_view(layout(), { 3, 1 }, 1, 50)
    assert.equals(2, meta.row_count)
    assert.is_nil(table.concat(lines, "\n"):find("(empty)", 1, true))
  end)
end)

describe("format bordered table width stability", function()
  local config = require("poste-db.config")
  before_each(function()
    -- The strictest invariant (rows exactly as wide as the border under the
    -- terminal oracle) is only guaranteed in "terminal" mode; pin it so the
    -- test does not float with the configured default.
    config.config.width_mode = "terminal"
  end)
  after_each(function()
    config.config.width_mode = nil
  end)

  -- Regression: rows containing Devanagari/Persian and CJK cells rendered
  -- past the border — strdisplaywidth() folds Indic Mc spacing marks (ि ा ी)
  -- to zero width while the terminal paints each into a real cell, so those
  -- rows were padded short and the trailing │ was overwritten. Line widths
  -- here are measured with width.display_width(), the terminal-consistent
  -- oracle (see lua/poste-db/width.lua and LEARNINGS #16).
  local function civilisations()
    return {
      type = "resultset",
      total_rows = 5,
      results = { {
        columns = {
          { name = "id" }, { name = "id2" }, { name = "id3" }, { name = "name" },
          { name = "native_name" }, { name = "chinese_name" }, { name = "start" },
          { name = "end" }, { name = "writing_system" }, { name = "capital" },
        },
        rows = {
          { 4, 4, 4, "Indus Valley civilization", "सिंधु घाटी", "印度河谷文明", -2600, -1900, "ideographic", "摩亨佐-达罗" },
          { 5, 5, 5, "Persian civilization", "تمدن ایران", "波斯文明", -550, 1979, "alphabet", "波斯波利斯" },
        },
      } },
    }
  end

  it("keeps every rendered line exactly as wide as the table border", function()
    local layout = sql_format.plan_resultset_layout(civilisations())
    local lines = sql_format.render_page(layout, 1, 50)
    -- Terminal-visible width (width.display_width), not strdisplaywidth:
    -- vim folds Indic spacing marks to 0 while the terminal paints them, so
    -- a row can be strdisplaywidth-equal to the border yet 3 cells over.
    local border_w = width.display_width(lines[1])
    for i, l in ipairs(lines) do
      assert.equals(border_w, width.display_width(l),
        "line " .. i .. " must be exactly the border width")
    end
  end)

  it("flattens newlines a header name or an __expr cell carries", function()
    -- nvim_buf_set_lines raises on a replacement string with newlines, and
    -- the raise drops the whole panel. cell_to_string flattens ordinary
    -- cells, but its __expr: branch returned early and header names never
    -- passed through it at all.
    local layout = sql_format.plan_resultset_layout({
      type = "resultset",
      total_rows = 1,
      results = { {
        columns = { { name = "a\nb" }, { name = "expr" } },
        rows = { { "x", "__expr:foo\nbar" } },
      } },
    })
    local lines = sql_format.render_page(layout, 1, 50)
    local buf = vim.api.nvim_create_buf(false, true)
    local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.is_true(ok, tostring(err))
    assert.truthy(table.concat(lines, "\n"):find("a⏎b", 1, true))
    assert.truthy(table.concat(lines, "\n"):find("foo⏎bar", 1, true))
  end)

  it("closes every data row with a right border beneath the border line", function()
    local layout = sql_format.plan_resultset_layout(civilisations())
    local lines, meta = sql_format.render_page(layout, 1, 50)
    local border_w = width.display_width(lines[1])
    assert.matches("┐$", lines[1])
    assert.matches("┘$", lines[#lines])
    for i = meta.data_start_line, meta.data_end_line do
      assert.equals(border_w, width.display_width(lines[i]),
        "data row " .. i .. " must match the border width")
      assert.matches("│$", lines[i], "data row " .. i .. " must end with the right border")
    end
  end)

  it("keeps last-column byte offsets consistent after rebalancing", function()
    local layout = sql_format.plan_resultset_layout(civilisations())
    local lines, meta = sql_format.render_page(layout, 1, 50)
    local last = #layout.col_widths
    for i, starts in ipairs(meta.col_starts) do
      local line = lines[meta.data_start_line + i - 1]
      -- The final separator is 3 bytes after the last cell's end.
      assert.equals(#line, starts[last].ext_end + 3,
        "last column byte end must sit right before the trailing │")
    end
  end)

  it("a wide table of long column names stays inside the width budget", function()
    -- The squeeze used to be undone by unconditional per-column header
    -- restores: 20 columns with 80-char names rendered ~1700 cells wide
    -- against the 200 budget. The floors now share a bounded slack pool.
    local columns, row = {}, {}
    for i = 1, 20 do
      columns[i] = { name = string.rep("n", 76) .. string.format("%04d", i) }
      row[i] = "x"
    end
    local layout = sql_format.plan_resultset_layout({
      type = "resultset", total_rows = 1,
      results = { { columns = columns, rows = { row } } },
    })
    local lines = sql_format.render_page(layout, 1, 1)
    assert.is_true(width.display_width(lines[1]) <= 320,
      "border width " .. width.display_width(lines[1]) .. " must stay near the budget")
  end)

  it("a lone timestamp column still fits its value after a squeeze", function()
    local columns, row = {}, {}
    for i = 1, 12 do
      columns[i] = { name = string.rep("c", 40) .. i }
      row[i] = "x"
    end
    columns[1] = { name = "created_at" }
    row[1] = "2026-12-06 12:34:56"
    local layout = sql_format.plan_resultset_layout({
      type = "resultset", total_rows = 1,
      results = { { columns = columns, rows = { row } } },
    })
    local lines = sql_format.render_page(layout, 1, 1)
    assert.is_true(lines[4]:find("2026-12-06 12:34:56", 1, true) ~= nil,
      "the timestamp value must render un-truncated: " .. lines[4])
  end)
end)

describe("format credential display", function()
  -- The binary echoes resolved connection URLs (never names), so every
  -- user-visible surface that prints them has to redact.
  it("redacts the DSN in the error panel's message and connection line", function()
    local lines = sql_format._test.format_error(
      "auth failed for postgres://u:pw@h:5432/db",
      "postgres://u:pa/ss@h:5432/db?password=hunter2")
    local text = table.concat(lines, "\n")
    assert.is_nil(text:find("hunter2", 1, true))
    assert.is_nil(text:find(":pw@", 1, true))
    assert.is_nil(text:find("pa/ss", 1, true))
    assert.truthy(text:find("Connection: postgres://u:***@h:5432/db?password=***", 1, true))
    assert.truthy(text:find("auth failed for postgres://u:***@h:5432/db", 1, true))
  end)

  it("redacts the DSN in a USE context-switch header", function()
    local lines = sql_format.format_dataset({
      body = vim.json.encode({
        type = "use", database_name = "blog", dialect = "postgres",
        connection = "postgres://u:pw@h:5432/db",
      }),
    })
    assert.equals("  Connection: postgres://u:***@h:5432/db", lines[4])
  end)
end)

describe("format_error non-string error shapes", function()
  -- The seam sits below verdict.error_text, whose structured-error branch
  -- (vim.inspect) guards one caller — but handle_error forwards its raw
  -- message here too, and a non-string there used to raise inside wrap_text
  -- (`#text` on a number, `text .. "\n"` on a table). Same family the
  -- db_browser summaries fixed: a non-string error must render, not raise.
  it("renders a table error as inspect text, not a crash", function()
    local lines = sql_format._test.format_error({ code = "42601" }, "conn")
    local text = table.concat(lines, "\n")
    assert.truthy(text:find("42601", 1, true))
    assert.truthy(text:find("SQL Error", 1, true))
  end)

  it("renders a number error without raising on the length probe", function()
    local lines = sql_format._test.format_error(42601, "conn")
    assert.truthy(table.concat(lines, "\n"):find("42601", 1, true))
  end)

  it("renders nil and vim.NIL as an empty message, not a crash", function()
    for _, shape in ipairs({ nil, vim.NIL }) do
      local lines = sql_format._test.format_error(shape, "conn")
      assert.truthy(table.concat(lines, "\n"):find("SQL Error", 1, true))
    end
  end)

  it("survives a non-string CONNECTION too", function()
    -- `connection or "unknown"` does not catch a decoded JSON null (vim.NIL is
    -- truthy) and concatenating it raised — the panel crashed instead of
    -- rendering the error it was about to show.
    for _, shape in ipairs({ vim.NIL, 42, true, { "conn" }, function() end }) do
      local lines = sql_format._test.format_error("boom", shape)
      local text = table.concat(lines, "\n")
      assert.truthy(text:find("SQL Error", 1, true), "renders for " .. vim.inspect(shape))
      assert.truthy(text:find("Connection: ", 1, true))
    end
  end)

  it("calls an empty connection unknown", function()
    -- the response envelope normalises an unknown connection to ""
    local text = table.concat(sql_format._test.format_error("boom", ""), "\n")
    assert.truthy(text:find("Connection: unknown", 1, true))
    assert.is_nil(text:find("Connection: \n", 1, true))
  end)

  it("still redacts the DSN inside a structured error's inspect text", function()
    local lines = sql_format._test.format_error(
      { detail = "postgres://u:pw@h:5432/db" }, "conn")
    assert.is_nil(table.concat(lines, "\n"):find(":pw@", 1, true))
  end)
end)

describe("format_dataset on a response that is not shaped like one", function()
  -- format_dataset is called unpcall'd from four seams (sql_runner, edit
  -- commit, browser, AI), so a raise here drops the whole response: the user
  -- sees nothing at all for a query the server answered.
  local function rs(overrides)
    return vim.json.encode(vim.tbl_extend("force", {
      type = "resultset",
      results = { { columns = { { name = "a" } }, rows = { { 1 } }, row_count = 1 } },
      connection = "", database = "", dialect = "postgres",
    }, overrides or {}))
  end

  it("renders a column whose name is absent", function()
    -- a decoded JSON null is the truthy vim.NIL: it measures fine and then
    -- raises on `..` inside the row builder
    local lines = sql_format.format_dataset({ body = rs({ results = { {
      columns = { { name = vim.NIL }, { name = "b" } }, rows = { { 1, 2 } },
    } } }) })
    assert.truthy(#lines >= 4)
    assert.truthy(table.concat(lines, "\n"):find("b", 1, true))
  end)

  it("renders a column whose name is not a string", function()
    local lines = sql_format.format_dataset({ body = rs({ results = { {
      columns = { { name = 7 } }, rows = { { 1 } },
    } } }) })
    assert.truthy(table.concat(lines, "\n"):find("7", 1, true))
  end)

  it("skips a row that is not a sequence of cells instead of raising", function()
    local lines = sql_format.format_dataset({ body = rs({ results = { {
      columns = { { name = "a" } }, rows = { "nope", { 1 } },
    } } }) })
    assert.truthy(table.concat(lines, "\n"):find("│", 1, true))
  end)

  it("renders a short row as empty cells, not a crash", function()
    -- ragged rows: fewer cells than columns
    local lines, meta = sql_format.format_dataset({ body = rs({ results = { {
      columns = { { name = "a" }, { name = "b" } }, rows = { { 1 } },
    } } }) })
    assert.equals("resultset", meta.type)
    assert.truthy(table.concat(lines, "\n"):find("│", 1, true))
  end)

  it("renders a false cell as false, not as NULL", function()
    -- `row and row[i] or nil` folded false into nil, so every boolean
    -- column displayed `<null>`.
    local lines = sql_format.format_dataset({ body = rs({ results = { {
      columns = { { name = "flag", type = "BOOLEAN" } },
      rows = { { false }, { true } }, row_count = 2,
    } } }) })
    local text = table.concat(lines, "\n")
    assert.truthy(text:find("│ false", 1, true), "false cell rendered: " .. text)
    assert.is_nil(text:find("<null>", 1, true))
  end)

  it("names nothing as unknown in a USE panel whose fields are JSON null", function()
    -- `x or ""` does not catch vim.NIL; concatenating it raised
    local lines = sql_format.format_dataset({ body = vim.json.encode({
      type = "use", database_name = vim.NIL, connection = vim.NIL, dialect = vim.NIL,
    }) })
    local text = table.concat(lines, "\n")
    assert.truthy(text:find("Context switched to: ???", 1, true))
    assert.truthy(text:find("Connection: unknown", 1, true))
  end)

  it("does not raise when a results element is null or a scalar", function()
    -- `"results": [null]` decodes to {vim.NIL} and `indexing res.columns`
    -- raised on the userdata; `[42]` raised on the number.
    for _, res in ipairs({ vim.NIL, 42 }) do
      local lines = sql_format.format_dataset({ body = rs({ results = { res } }) })
      assert.truthy(table.concat(lines, "\n"):find("no results", 1, true))
      local affected = sql_format.format_dataset({ body = vim.json.encode({
        type = "affected", results = { res },
      }) })
      assert.truthy(table.concat(affected, "\n"):find("Query OK", 1, true))
    end
  end)

  it("does not raise on a non-string column name or type", function()
    -- A malformed envelope (or a hand-built fixture) can carry a number or
    -- table where a name/type belongs; `:lower()` and `displaywidth` assumed
    -- a string and dropped the whole response.
    for _, bad in ipairs({ 42, { nested = true }, vim.NIL, false }) do
      local lines = sql_format.format_dataset({ body = rs({ results = { {
        columns = { { name = bad, type = bad }, { name = "date_at", type = bad } },
        rows = { { 1, 2 } },
      } } }) })
      assert.truthy(#lines >= 4)
    end
  end)

  it("treats a scalar results field as an empty list", function()
    -- The null-only guard let `"results": 42` through and ipairs raised.
    local lines = sql_format.format_dataset({ body = vim.json.encode({
      type = "affected", results = 42,
    }) })
    assert.truthy(table.concat(lines, "\n"):find("Query OK") == nil)
  end)

  it("renders a missing or null body as empty instead of raising", function()
    assert.same({ "(empty)" }, sql_format.format_dataset(nil))
    assert.same({ "(empty)" }, sql_format.format_dataset({ body = vim.NIL }))
  end)

  it("does not copy a null table name into the metadata", function()
    local _, meta = sql_format.format_dataset({ body = rs({ table_name = vim.NIL }) })
    assert.is_nil(meta.table_name)
  end)

  it("renders a tab as one painted cell so the borders stay aligned", function()
    -- display_width charges TAB 8 cells, but the buffer paints a tab stop:
    -- the row measured 19 while it rendered 13, breaking every border.
    local lines = sql_format.format_dataset({ body = rs({ results = { {
      columns = { { name = "a" } }, rows = { { "x\ty" } },
    } } }) })
    for _, line in ipairs(lines) do
      assert.equals(width.display_width(lines[1]), width.display_width(line), line)
      assert.is_nil(line:find("\t", 1, true), "a raw tab must not reach the buffer")
    end
  end)

  it("does not derive a huge gutter from an absurd total_rows", function()
    -- 1e300 is finite, so finite_number kept it; log10 then asked for a
    -- 301-digit row number and the border grew to 900+ bytes.
    local layout = sql_format.plan_resultset_layout({
      total_rows = 1e300,
      results = { { columns = { { name = "a" } }, rows = { { 1 } } } },
    })
    assert.is_true(layout.row_num_width <= 20, "gutter width " .. layout.row_num_width)
  end)

  it("keeps the gutter wide enough for every row actually rendered", function()
    -- a stale or short total_rows must not truncate row 10 to "…"
    local rows = {}
    for i = 1, 10 do rows[i] = { i } end
    local layout = sql_format.plan_resultset_layout({
      type = "resultset", total_rows = 0,
      results = { { columns = { { name = "n", type = "int" } }, rows = rows } },
    })
    local lines = sql_format.render_page(layout, 1, 50)
    local last_row
    for _, line in ipairs(lines) do
      if line:find("│ 10 │", 1, true) then last_row = line end
    end
    assert.is_not_nil(last_row, "row 10 must render with its real number:\n" .. table.concat(lines, "\n"))
  end)
end)

describe("format wrap_line (translated-SQL footnote rows)", function()
  it("keeps the leading indent so the ⚡ row aligns with its continuations", function()
    -- gmatch("%S+") dropped the indent, so the marker row lost the two
    -- columns the caller pads every continuation with
    local rows = sql_format._test.wrap_line("  ⚡ SELECT a b c", 12)
    assert.equals("  ⚡ SELECT", rows[1])
    assert.equals("  a b c", rows[2])
    -- the caller pads continuations with "     " (5 cells): the marker
    -- prefix has to occupy exactly those 5 cells for the rows to line up
    assert.equals(5, width.display_width("  ⚡ "))
  end)

  it("returns a line that already fits untouched", function()
    local rows = sql_format._test.wrap_line("  ⚡ SELECT 1", 40)
    assert.equals(1, #rows)
    assert.equals("  ⚡ SELECT 1", rows[1])
  end)

  it("gives an over-long word its own row instead of an empty one", function()
    -- a single token wider than the width used to emit "" first, which the
    -- footnote renders as a blank row above the marker
    local long = string.rep("x", 30)
    local rows = sql_format._test.wrap_line("  ⚡" .. long, 12)
    assert.equals(1, #rows)
    assert.equals("  ⚡" .. long, rows[1])
  end)
end)

describe("format_dataset affected responses", function()
  local verdict = require("poste-db.verdict")

  local function affected_resp(results, extra)
    return { body = vim.json.encode(vim.tbl_extend("force",
      { type = "affected", results = results }, extra or {})) }
  end

  it("renders a rejected statement as ERROR even when it said nothing", function()
    -- The verdict is the `failed` flag, not the presence of a message: this shape
    -- printed "Query OK" for an INSERT the server turned down.
    local lines, meta = sql_format.format_dataset(affected_resp({
      { failed = true, affected_rows = 0, execution_time_ms = 3 },
    }))
    assert.equals("error", meta.type)
    local text = table.concat(lines, "\n")
    assert.is_nil(text:find("Query OK", 1, true))
    assert.truthy(text:find("ERROR", 1, true))
    assert.truthy(text:find(verdict.UNEXPLAINED_FAILURE, 1, true))
  end)

  it("names the server's message when there is one", function()
    local lines, meta = sql_format.format_dataset(affected_resp({
      { error = "unique constraint failed", affected_rows = 0, execution_time_ms = 1 },
    }))
    assert.equals("error", meta.type)
    assert.truthy(table.concat(lines, "\n"):find("unique constraint failed", 1, true))
  end)

  it("numbers per-statement rows and keeps a success beside a failure", function()
    local lines, meta = sql_format.format_dataset(affected_resp({
      { affected_rows = 2, execution_time_ms = 1 },
      { failed = true, execution_time_ms = 4 },
    }))
    assert.equals("error", meta.type)
    local text = table.concat(lines, "\n")
    assert.truthy(text:find("Statement 1: 2 row(s) affected", 1, true))
    assert.truthy(text:find("Statement 2: ERROR", 1, true))
  end)

  it("reports a plain DML as affected rows", function()
    local lines, meta = sql_format.format_dataset(affected_resp({
      { affected_rows = 1, execution_time_ms = 2 },
    }))
    assert.equals("affected", meta.type)
    assert.truthy(table.concat(lines, "\n"):find("1 row(s) affected", 1, true))
  end)
end)

describe("format_dataset on explicitly-null envelope fields", function()
  local fmt = require("poste-db.format")

  it("a column whose type is JSON null renders instead of raising", function()
    -- regression: vim.NIL is truthy, so `if raw then` passed the guard and
    -- `raw:lower()` raised inside normalize_type — format_dataset is called
    -- unpcall'd from five seams, so the whole response was dropped. The
    -- producer is real: ClickHouse builds `"type": m["type"]` straight off
    -- the describe row, and a row missing the key carries explicit null
    -- (poste.nvim crates/poste-exec/src/sql_executor/clickhouse.rs).
    local body = vim.json.encode({
      type = "resultset",
      results = { { columns = { { name = "a", type = vim.NIL } },
        rows = { { vim.NIL } }, row_count = 1 } },
      total_rows = 1, connection = "c", dialect = "sqlite",
    })
    local ok, lines = pcall(fmt.format_dataset, { body = body })
    assert.is_true(ok)
    assert.truthy(table.concat(lines, "\n"):find("a", 1, true))
  end)

  it("null results / columns / rows render as no-results, not `#userdata`", function()
    -- `data.results or {}` does not catch a decoded null (truthy userdata),
    -- and `#results` raised on it. Same armor the connection/database/dialect
    -- fields already wear in plan_resultset_layout.
    local ok = pcall(fmt.format_dataset, { body = vim.json.encode({
      type = "resultset", results = vim.NIL, total_rows = 0 }) })
    assert.is_true(ok)

    local ok2, lines2 = pcall(fmt.format_dataset, { body = vim.json.encode({
      type = "resultset", results = { { columns = vim.NIL, rows = vim.NIL } } }) })
    assert.is_true(ok2)
    assert.truthy(table.concat(lines2, "\n"):find("no results", 1, true))
  end)

  it("cell_to_string tolerates a null column type for any cell kind", function()
    -- The same null type that normalize_type guards reached cell_to_string's
    -- own `col.type:lower()`/`:upper()` and raised on string and boolean cells.
    for _, cell in ipairs({ "x", true, false, 1, { a = 1 } }) do
      local ok, out = pcall(fmt.cell_to_string, cell, { type = vim.NIL })
      assert.is_true(ok)
      assert.is_string(out)
    end
  end)

  it("renders a null translated/original SQL instead of raising", function()
    -- Both fields arrive from the binary and may be explicit JSON null; the
    -- footnote's gsub/concat then took the whole response down.
    local ok, lines = pcall(fmt.format_dataset, { body = vim.json.encode({
      type = "resultset",
      results = { { columns = { { name = "a", type = "TEXT" } }, rows = { { "x" } },
        row_count = 1, translated_sql = vim.NIL, original_sql = vim.NIL } },
      total_rows = 1, connection = "c", dialect = "sqlite",
    }) })
    assert.is_true(ok)
    assert.truthy(table.concat(lines, "\n"):find("a", 1, true))
  end)
end)

describe("format_dataset column defaults", function()
  it("renders a NULL cell as <null> when the default is JSON null", function()
    local body = vim.json.encode({
      type = "resultset",
      results = { {
        columns = { { name = "id", type = "INT", default = vim.NIL } },
        rows = { { vim.NIL } },
        row_count = 1,
      } },
    })
    local lines = require("poste-db.format").format_dataset({ body = body })
    assert.truthy(vim.tbl_contains(lines, function(l) return l:find("<null>", 1, true) ~= nil end,
      { predicate = true }))
    assert.falsy(vim.tbl_contains(lines, function(l) return l:find("<default>", 1, true) ~= nil end,
      { predicate = true }))
  end)
end)

-- `"columns": [null]` / `[42]` is a length-1 column list whose element is
-- not a table: the width, numeric and header passes each indexed it and the
-- whole result panel was dropped.
describe("format non-table column elements", function()
  it("plans and renders a null/scalar column entry", function()
    for _, col in ipairs({ vim.NIL, 42, true }) do
      local layout = sql_format.plan_resultset_layout({
        type = "resultset",
        total_rows = 1,
        results = { { columns = { col }, rows = { { "v" } } } },
        connection = "", database = "", dialect = "postgres",
      })
      assert.is_not_nil(layout, tostring(col))
      local lines = sql_format.render_page(layout, 1, 10)
      assert.is_true(#lines > 0, tostring(col))
    end
  end)
end)

-- The null guard covered `"rows": null`, but a driver replying `"rows": 42`
-- still reached `#rows` in the planner and dropped every tab of the batch.
describe("format non-table row lists", function()
  it("plans a result whose rows field is a scalar", function()
    for _, rows in ipairs({ 42, "x", true, vim.NIL }) do
      local layout = sql_format.plan_resultset_layout({
        type = "resultset",
        results = { { columns = { { name = "a" } }, rows = rows } },
      })
      assert.is_not_nil(layout, tostring(rows))
      assert.are.equal(0, layout.original_row_count)
      assert.is_true(#sql_format.render_page(layout, 1, 10) > 0)
    end
  end)
end)
