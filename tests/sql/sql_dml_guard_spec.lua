-- Tests for lua/poste-db/dml_guard.lua
-- The classifier is a pure function over { type, children } tables (no
-- tree-sitter needed), so the unit tests are deterministic. scan_text prefers
-- tree-sitter and falls back to regex_scan; the integration cases below were
-- chosen so both engines agree, keeping them environment-independent.

local guard = require("poste-db.dml_guard")

local function stmt(children)
  return { type = "statement", children = children }
end

local function node(type, children)
  local n = { type = type }
  if children then n.children = children end
  return n
end

describe("dml_guard missing_where (plain-table classifier)", function()
  it("flags DELETE without a WHERE clause", function()
    assert.equals("delete", guard.missing_where(stmt({
      node("delete", { node("keyword_delete") }),
      node("from", { node("keyword_from"), node("object_reference") }),
    })))
  end)

  it("passes DELETE with a WHERE clause inside the from clause", function()
    assert.is_nil(guard.missing_where(stmt({
      node("delete", { node("keyword_delete") }),
      node("from", { node("keyword_from"), node("object_reference"), node("where") }),
    })))
  end)

  it("flags UPDATE without a WHERE clause", function()
    assert.equals("update", guard.missing_where(stmt({
      node("update", { node("keyword_update"), node("relation"), node("keyword_set") }),
    })))
  end)

  it("passes UPDATE with a WHERE clause on the update node", function()
    assert.is_nil(guard.missing_where(stmt({
      node("update", { node("keyword_update"), node("relation"), node("keyword_set"), node("where") }),
    })))
  end)

  it("treats a subquery WHERE as NOT filtering the target rows", function()
    assert.equals("update", guard.missing_where(stmt({
      node("update", { node("keyword_set"), node("subquery", { node("where") }) }),
    })))
  end)

  it("ignores non-DML statements", function()
    assert.is_nil(guard.missing_where(stmt({ node("select"), node("from") })))
    assert.is_nil(guard.missing_where(nil))
    assert.is_nil(guard.missing_where({ type = "insert" }))
  end)
end)

describe("dml_guard regex_scan", function()
  it("flags DELETE/UPDATE without WHERE", function()
    assert.equals(1, #guard.regex_scan("DELETE FROM users"))
    assert.equals(1, #guard.regex_scan("UPDATE users SET name = 'x'"))
  end)

  it("passes statements with a WHERE clause", function()
    assert.equals(0, #guard.regex_scan("DELETE FROM users WHERE id = 1"))
    assert.equals(0, #guard.regex_scan("UPDATE users SET name = 'x' WHERE id = 1"))
  end)

  it("counts multiple statements and skips safe ones", function()
    local hits = guard.regex_scan("update t set a=1; DELETE FROM x WHERE y=2; DELETE FROM z")
    assert.equals(2, #hits)
  end)

  it("ignores WHERE inside string literals and comments", function()
    assert.equals(0, #guard.regex_scan("SELECT * FROM t WHERE name = 'DELETE FROM fake'"))
    assert.equals(1, #guard.regex_scan("UPDATE users SET name = 'x' -- WHERE id = 1"))
  end)

  it("does not treat MySQL's `--2` as a comment that hides a DELETE", function()
    -- MySQL (non-empty sql_mode) needs whitespace after `--`; reading `1--2`
    -- as a comment blanked the rest of the line, including the DELETE
    local hits = guard.regex_scan("SELECT 1--2; DELETE FROM users")
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
    -- the standard reading still sees the real comment
    assert.equals(0, #guard.regex_scan("SELECT 1 -- 2; DELETE FROM users WHERE id = 1"))
  end)

  it("ignores subquery WHERE as the statement filter", function()
    assert.equals(1, #guard.regex_scan("UPDATE t SET x=(SELECT y FROM z WHERE a=1)"))
    assert.equals(0, #guard.regex_scan("DELETE FROM a WHERE b IN (SELECT c FROM d)"))
  end)

  it("returns {} for empty input", function()
    assert.same({}, guard.regex_scan(""))
    assert.same({}, guard.regex_scan(nil))
  end)

  -- regex_scan is the only engine that runs when tree-sitter is unavailable,
  -- so every case below is a statement the confirm gate would silently skip.

  it("flags a CTE delete, not just one that opens with the verb", function()
    local hits = guard.regex_scan("WITH x AS (SELECT id FROM old) DELETE FROM users")
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
    hits = guard.regex_scan("WITH x AS (SELECT 1) UPDATE users SET a = 1")
    assert.equals(1, #hits)
    assert.equals("update", hits[1].kind)
  end)

  it("does not read a `--` inside a literal as a comment", function()
    -- comment-first stripping let the in-string `--` erase the rest of the
    -- batch, hiding the destructive statement behind it
    local hits = guard.regex_scan("SELECT * FROM t WHERE a='-- x'; DELETE FROM secrets")
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
  end)

  it("does not let a lone apostrophe in a comment swallow real code", function()
    -- literal-first stripping paired `can't` with `won't` across three lines,
    -- blanking the DELETE between them
    local sql = "-- can't believe this\nDELETE FROM users\n-- won't last"
    local hits = guard.regex_scan(sql)
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
  end)

  it("honours backslash escapes inside literals", function()
    -- `'it\'s WHERE b=1'` is one value, not a WHERE clause
    local hits = guard.regex_scan([[UPDATE t SET a='it\'s WHERE b=1']])
    assert.equals(1, #hits)
    assert.equals("update", hits[1].kind)
    assert.equals(0, #guard.regex_scan([[UPDATE t SET a='it\'s WHERE b=1' WHERE id = 2]]))
  end)

  it("flags the unfiltered DELETE a MySQL-legal escape hides under the standard reading", function()
    -- Under the no-backslash reading `'it\'` closes early, the bare `s`
    -- re-opens a phantom literal and the following DELETE disappears into it.
    -- MySQL (backslash escapes) executes that DELETE — the union reading of
    -- regex_scan is what keeps the gate loud here.
    local hits = guard.regex_scan([[SELECT 'it\'s'; DELETE FROM users]])
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
  end)

  it("flags the unfiltered DELETE a postgres-legal literal hides under the backslash reading", function()
    -- Postgres (standard_conforming_strings) closes `'a\'` at the second
    -- quote: `; DELETE FROM users` is live code on the server. The backslash
    -- reading alone swallows it as one unterminated literal — the other
    -- direction of the same disagreement.
    local hits = guard.regex_scan([[SELECT 'a\'; DELETE FROM users]])
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
  end)

  it("asks once when both readings flag the same statement", function()
    -- Deduped on kind+snippet: the union must not turn one risky statement
    -- into a double confirmation.
    local hits = guard.regex_scan("DELETE FROM users")
    assert.equals(1, #hits)
  end)

  it("keeps semicolons inside literals out of the statement split", function()
    assert.equals(0, #guard.regex_scan("DELETE FROM t WHERE name = 'a;b'"))
  end)

  it("does not mistake a clause keyword for the statement verb", function()
    assert.equals(0, #guard.regex_scan(
      "ALTER TABLE t ADD COLUMN ts TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CASCADE"))
    assert.equals(0, #guard.regex_scan("CREATE TRIGGER tr AFTER DELETE ON t FOR EACH ROW BEGIN END"))
    assert.equals(0, #guard.regex_scan("SELECT * FROM updates"))
  end)
end)

describe("dml_guard strip_non_code", function()
  local strip = guard._test.strip_non_code

  it("blanks a quoted literal and keeps line structure", function()
    assert.equals("SELECT   \nFROM t\n", strip("SELECT 'x'\nFROM t\n"))
  end)

  it("erases comment text but never a newline", function()
    local out = strip("SELECT 1\n-- go\n/* two\nlines */\nSELECT 2\n")
    assert.is_nil(out:find("go", 1, true))
    assert.is_nil(out:find("two", 1, true))
    assert.is_nil(out:find("lines", 1, true))
    assert.truthy(out:find("SELECT 1", 1, true))
    assert.truthy(out:find("SELECT 2", 1, true))
    assert.equals(5, select(2, out:gsub("\n", "")))
  end)

  it("leaves code untouched when there is nothing to strip", function()
    assert.equals("DELETE FROM t WHERE id = 1", strip("DELETE FROM t WHERE id = 1"))
  end)

  -- A PL/pgSQL body is not code the outer statement runs: before this, its
  -- keywords stayed visible (so a DELETE inside one tripped the gate) and its
  -- internal `;` split the batch.
  it("blanks a dollar-quoted body including its tags", function()
    local out = strip("CREATE FUNCTION f() AS $$ DELETE FROM t $$ LANGUAGE plpgsql")
    assert.is_nil(out:find("DELETE", 1, true))
    assert.is_nil(out:find("$$", 1, true))
    assert.truthy(out:find("CREATE FUNCTION f() AS", 1, true))
    assert.truthy(out:find("LANGUAGE plpgsql", 1, true))
  end)

  it("keeps a tagged body and its newlines", function()
    local out = strip("CREATE OR REPLACE FUNCTION f() AS $body$\n  DELETE FROM t;\n$body$ LANGUAGE sql")
    assert.is_nil(out:find("DELETE", 1, true))
    assert.equals(2, select(2, out:gsub("\n", "")))
  end)

  it("treats $n placeholders as code", function()
    assert.equals("SELECT $1, $2", strip("SELECT $1, $2"))
  end)

  it("runs an unterminated dollar quote to end of input", function()
    local out = strip("SELECT $$ a\nb")
    assert.is_nil(out:find("a", 1, true))
    assert.is_nil(out:find("b", 1, true))
    assert.truthy(out:find("\n", 1, true))
  end)

  it("regex_scan ignores DML written inside a dollar-quoted body", function()
    local hits = guard._test.regex_scan(
      "CREATE FUNCTION f() AS $$ DELETE FROM t $$ LANGUAGE plpgsql")
    assert.equals(0, #hits)
    -- the same verb outside a body is still reported
    hits = guard._test.regex_scan("CREATE FUNCTION f() AS $$ SELECT 1 $$ LANGUAGE plpgsql; DELETE FROM t")
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
  end)
end)

describe("dml_guard split_readings", function()
  it("returns one chunk list per escape/comment reading, all agreeing on plain SQL", function()
    local readings = guard.split_readings("SELECT 1; SELECT 2")
    -- two quote readings × two dash-comment readings
    assert.equals(4, #readings)
    for _, chunks in ipairs(readings) do
      local nonempty = {}
      for _, chunk in ipairs(chunks) do
        if chunk:match("%S") then nonempty[#nonempty + 1] = chunk end
      end
      assert.same({ "SELECT 1", " SELECT 2" }, nonempty)
    end
  end)

  it("lets each reading expose the statement the other parks in a literal", function()
    -- standard reading: `'a\'` closes at the final quote, DELETE is a chunk;
    -- backslash reading: the quote is escaped and the DELETE stays literal.
    local readings = guard.split_readings("SELECT 'a\\'; DELETE FROM t")
    assert.truthy(table.concat(readings[1], "\0"):find("DELETE", 1, true))
    assert.is_nil(table.concat(readings[2], "\0"):find("DELETE", 1, true))
  end)
end)

describe("dml_guard scan_text", function()
  it("detects an unfiltered DELETE/UPDATE", function()
    assert.equals(1, #guard.scan_text("DELETE FROM users;"))
    assert.equals(1, #guard.scan_text("UPDATE users SET name = 'x';"))
  end)

  it("passes filtered statements", function()
    assert.equals(0, #guard.scan_text("DELETE FROM users WHERE id = 1;"))
    assert.equals(0, #guard.scan_text("UPDATE users SET name = 'x' WHERE id = 1;"))
    assert.equals(0, #guard.scan_text("SELECT * FROM users; INSERT INTO t VALUES (1);"))
  end)

  it("handles multi-statement text and CTE deletes", function()
    assert.equals(2, #guard.scan_text("update t set a=1; delete from x where y=2; DELETE FROM z;"))
    assert.equals(1, #guard.scan_text("WITH x AS (SELECT id FROM old) DELETE FROM users;"))
  end)

  it("flags an unfiltered data-modifying CTE exactly once", function()
    -- the outer SELECT said nothing about the DELETE inside the CTE body;
    -- the wipe ran unconfirmed on postgres
    local hits = guard.scan_text("WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d;")
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
    assert.matches("DELETE FROM t", hits[1].snippet)
    assert.equals(1, #guard.scan_text("WITH x AS (UPDATE t SET a=1 RETURNING *) SELECT * FROM x;"))
    -- a filtered CTE body stays quiet
    assert.equals(0, #guard.scan_text("WITH d AS (DELETE FROM t WHERE id=1 RETURNING *) SELECT * FROM d;"))
  end)

  it("unions the regex readings into TS hits, not only when TS found nothing", function()
    -- the TS parse reads one quote-escape dialect: the mysql-escaped literal
    -- parks the DELETE in a phantom literal, and the old zero-hits-only
    -- fallback asked about the UPDATE while the wipe rode along
    local hits = guard.scan_text("UPDATE u SET a=1; SELECT 'it\\'s'; DELETE FROM t;")
    local kinds = {}
    for _, h in ipairs(hits) do kinds[h.kind] = true end
    assert.is_true(kinds.update)
    assert.is_true(kinds.delete)
  end)

  it("returns {} for empty input", function()
    assert.same({}, guard.scan_text(""))
    assert.same({}, guard.scan_text(nil))
  end)
end)

describe("dml_guard confirm_message", function()
  it("answers an empty list with a sentence, not a nonsense question", function()
    -- the production caller gates on #risky > 0, but the API must not produce
    -- "contains 0 statement(s)" if a future caller forgets the gate
    assert.equals("No unfiltered DELETE/UPDATE statements found.",
      guard.confirm_message({}))
  end)

  it("quotes a single risky statement with its snippet", function()
    local msg = guard.confirm_message({ { kind = "delete", snippet = "DELETE FROM users" } })
    assert.matches("DELETE statement", msg)
    assert.matches("DELETE FROM users", msg)
    assert.matches("execute anyway", msg)
  end)

  it("summarizes multiple kinds", function()
    local msg = guard.confirm_message({
      { kind = "delete", snippet = "DELETE FROM a" },
      { kind = "delete", snippet = "DELETE FROM b" },
      { kind = "update", snippet = "UPDATE c SET d=1" },
    })
    assert.matches("3 statement", msg)
    assert.matches("DELETE statement", msg)
    assert.matches("UPDATE statement", msg)
  end)

  it("survives a malformed kindless entry instead of raising", function()
    -- `seen[r.kind] = true` with a nil kind raises "table index is nil";
    -- an exported API must not crash on a malformed entry
    local msg = guard.confirm_message({ { snippet = "no kind here" } })
    assert.matches("without a WHERE clause", msg)
    local mixed = guard.confirm_message({ { snippet = "x" }, { kind = "update", snippet = "UPDATE t" } })
    assert.matches("UPDATE statement", mixed)
  end)
end)

describe("dml_guard snippet", function()
  it("collapses whitespace and truncates", function()
    assert.equals("DELETE FROM users", guard.snippet("DELETE FROM     users"))
    local long = guard.snippet("UPDATE very_long_table_name SET a=1,b=2,c=3,d=4,e=5,f=6,g=7,h=8,i=9,j=10,k=11 WHERE id = 999999")
    assert.is_true(#long <= 64)
    assert.matches("%.%.%.$", long)
  end)
end)

describe("dml_guard compute without a parser", function()
  local saved = package.loaded["poste-db.ts_stmt"]

  after_each(function()
    package.loaded["poste-db.ts_stmt"] = saved
  end)

  it("falls back to the regex scan instead of reporting nothing", function()
    -- a missing parser used to silence the buffer lint entirely
    package.loaded["poste-db.ts_stmt"] = { root = function() return nil end }
    package.loaded["poste-db.dml_guard"] = nil
    local g = require("poste-db.dml_guard")
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "SELECT 1;", "DELETE FROM users;" })
    local hits = g.compute(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.equals(1, #hits)
    assert.equals("delete", hits[1].kind)
    assert.equals(1, hits[1].lnum)
  end)
end)

return {}
