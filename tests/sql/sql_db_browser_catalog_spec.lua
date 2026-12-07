--- db_browser catalog spec — the pure SQL builders + row parsers
--- (no live connection; catalog.lua exports them for exactly this).
local catalog = require("poste-db.db_browser.catalog")

describe("db_browser catalog", function()
  describe("view_body_from_ddl", function()
    it("strips an UPPERCASE MySQL DDL header (options + backticks)", function()
      local body = catalog.view_body_from_ddl(
        "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`localhost` SQL SECURITY DEFINER "
        .. "VIEW `v1` AS select 1 as a")
      assert.equals("select 1 as a", body)
    end)

    it("strips a lowercase sqlite_master DDL header (stored as written)", function()
      -- regression: the old scan was case-sensitive, so the whole
      -- "create view …" text passed through and the paste engine composed
      -- "CREATE VIEW x AS create view v as …" — invalid SQL on the target
      local body = catalog.view_body_from_ddl(
        "create view v1 as select 1 as a")
      assert.equals("select 1 as a", body)
    end)

    it("strips a mixed-case DDL header", function()
      local body = catalog.view_body_from_ddl(
        "Create View `v1` As select * from t")
      assert.equals("select * from t", body)
    end)

    it("passes a bare pg_get_viewdef body through untouched", function()
      local body = catalog.view_body_from_ddl(
        "SELECT t.a, t.b FROM public.t t")
      assert.equals("SELECT t.a, t.b FROM public.t t", body)
    end)

    it("passes a body that merely contains ' view … as ' through", function()
      -- only a leading CREATE marks DDL: a PG body with the words inside a
      -- literal must not be split
      local body = catalog.view_body_from_ddl(
        "SELECT note FROM t WHERE note = 'a view as such'")
      assert.equals("SELECT note FROM t WHERE note = 'a view as such'", body)
    end)

    it("returns the text unchanged when no AS separator exists", function()
      local text = "CREATE VIEW v1"
      assert.equals(text, catalog.view_body_from_ddl(text))
    end)

    it("does not split inside a quoted view name that contains ' as '", function()
      -- regression: the plain `%sas%s` scan matched inside a quoted name
      -- (`CREATE VIEW "my as view" AS …` is legal), cut the header in half
      -- and handed the paste engine `view" AS SELECT 1` as the body.
      assert.equals("SELECT 1",
        catalog.view_body_from_ddl('CREATE VIEW "my as view" AS SELECT 1'))
      assert.equals("select 1",
        catalog.view_body_from_ddl("create view `as if` as select 1"))
    end)

    it("still splits when the quoted segment holds no ' as '", function()
      assert.equals("select 1 as a",
        catalog.view_body_from_ddl('CREATE VIEW "my view" AS select 1 as a'))
      -- a literal in the body containing ' as ' comes after the header AS and
      -- must not matter either way
      assert.equals("select 'a as b'",
        catalog.view_body_from_ddl("CREATE VIEW v1 AS select 'a as b'"))
    end)

    it("find_as_outside_quotes honors doubled quotes and reports nil bare", function()
      local f = catalog._test.find_as_outside_quotes
      -- a doubled quote stays inside: '' and `` are the escape for themselves
      assert.equals(11, f("abc 'a''b' as x", 1))
      assert.is_nil(f("abc 'unterminated", 1))
      assert.equals(5, f("x    as y", 1))
    end)
  end)

  describe("compose_trigger_sql", function()
    it("composes a MySQL trigger from parsed parts", function()
      local sql = catalog.compose_trigger_sql("mysql", {
        name = "tg", timing = "AFTER", event_type = "INSERT",
        table_name = "t1", stmt = "SET @x = 1",
      })
      assert.equals(
        "CREATE TRIGGER `tg` AFTER INSERT ON `t1` FOR EACH ROW SET @x = 1", sql)
    end)

    it("doubles a backtick inside the trigger or table name", function()
      -- regression: bare interpolation emitted `a`b` — a syntax error; the
      -- name arrived from the source catalog already doubled (`a``b`), and
      -- the round trip must double it again, not unwrap it.
      local sql = catalog.compose_trigger_sql("mysql", {
        name = "a`b", timing = "AFTER", event_type = "UPDATE",
        table_name = "t`1", stmt = "SET @x = 1",
      })
      assert.equals(
        "CREATE TRIGGER `a``b` AFTER UPDATE ON `t``1` FOR EACH ROW SET @x = 1", sql)
    end)

    it("passes a pg/sqlite trigger definition through", function()
      local sql = catalog.compose_trigger_sql("postgres", {
        name = "tg", def = "CREATE TRIGGER tg BEFORE DELETE ON t FOR EACH ROW EXECUTE FUNCTION f()",
      })
      assert.equals(
        "CREATE TRIGGER tg BEFORE DELETE ON t FOR EACH ROW EXECUTE FUNCTION f()", sql)
    end)

    it("answers nil + a reason for a mysql row missing a part or carrying null", function()
      -- The catalog row is decoded wire data; the concat used to raise inside
      -- the paste job, where the progress queue had no pcall.
      local sql, err = catalog.compose_trigger_sql("mysql", { name = "tg" })
      assert.is_nil(sql)
      assert.truthy(err)

      sql, err = catalog.compose_trigger_sql("mysql", {
        name = "tg", timing = vim.NIL, event_type = "INSERT",
        table_name = "t1", stmt = "SET @x = 1",
      })
      assert.is_nil(sql)
      assert.truthy(err)
    end)

    it("answers nil + a reason for a pg/sqlite row with no definition", function()
      local sql, err = catalog.compose_trigger_sql("postgres", { name = "tg" })
      assert.is_nil(sql)
      assert.truthy(err)
    end)
  end)

  describe("list_objects_sql / trigger_defs_sql / routine_names_sql", function()
    it("cover mysql, postgres and sqlite; nil elsewhere", function()
      for _, d in ipairs({ "mysql", "mariadb", "postgres", "sqlite" }) do
        assert.truthy(catalog.list_objects_sql(d), d .. " list_objects")
        assert.truthy(catalog.trigger_defs_sql(d), d .. " trigger_defs")
      end
      assert.is_nil(catalog.list_objects_sql("mssql"))
      assert.is_nil(catalog.routine_names_sql("sqlite"))
      -- every postgres listing must exclude the system namespaces
      assert.truthy(catalog.list_objects_sql("postgres"):find("pg_catalog", 1, true))
    end)
  end)

  describe("definition SQL quoting goes through ident", function()
    it("doubles a single quote in a sqlite literal lookup", function()
      -- the local esc_quote only doubled single quotes; the shared
      -- quote_literal knows the dialect's escape rules
      assert.equals("SELECT sql AS body FROM sqlite_master WHERE type='view' AND name = 'a''b'",
        catalog.view_definition_sql("sqlite", "a'b"))
    end)

    it("keeps a dotted object name one identifier", function()
      -- ident.quote, not quote_ref: `my.view` is ONE mysql view name,
      -- splitting it into `my`.`view` points at a different object
      assert.equals("SHOW CREATE VIEW `my.view`",
        catalog.view_definition_sql("mysql", "my.view"))
    end)
  end)

  describe("result_to_maps", function()
    it("zips columns onto row values by position", function()
      local maps = catalog.result_to_maps({
        columns = { { name = "name" }, { name = "bytes" } },
        rows = { { "t1", 10 }, { "t2", 20 } },
      })
      assert.equals(2, #maps)
      assert.equals("t1", maps[1].name)
      assert.equals(20, maps[2].bytes)
    end)

    it("tolerates a missing/empty result", function()
      assert.equals(0, #catalog.result_to_maps(nil))
      assert.equals(0, #catalog.result_to_maps({}))
    end)

    it("tolerates null columns/rows and a null row element", function()
      assert.equals(0, #catalog.result_to_maps({ columns = vim.NIL, rows = { { 1 } } }))
      assert.equals(0, #catalog.result_to_maps({ columns = { { name = "a" } }, rows = vim.NIL }))
      local maps = catalog.result_to_maps({ columns = { { name = "a" } }, rows = { vim.NIL, { 1 } } })
      assert.equals(2, #maps)
      assert.equals(1, maps[2].a)
    end)

    it("keys a null/empty column name by position instead of vim.NIL", function()
      -- A null column name used to become the map key (userdata), so callers
      -- reading `.name` saw nothing; an empty name made the key `""`.
      local maps = catalog.result_to_maps({
        columns = { { name = vim.NIL }, { name = "" }, { name = 7 } },
        rows = { { "a", "b", "c" } },
      })
      assert.equals("a", maps[1]["1"])
      assert.equals("b", maps[1]["2"])
      assert.equals("c", maps[1]["3"])
      assert.is_nil(maps[1].name)
    end)
  end)
end)
