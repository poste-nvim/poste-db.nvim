describe("poste-db.ai.mentions", function()
  local connections = require("poste-db.connections")
  local mentions = require("poste-db.ai.mentions")

  local real_list, real_get_config

  before_each(function()
    real_list = connections.list_connections
    real_get_config = connections.get_connection_config
    mentions.invalidate()
  end)

  after_each(function()
    connections.list_connections = real_list
    connections.get_connection_config = real_get_config
  end)

  describe("candidates", function()
    it("labels connections with their default database", function()
      local got = mentions._candidates({
        { name = "my-blog", dialect = "mysql", host = "h1", database = "blog" },
        { name = "no-db", dialect = "sqlite" },
      })
      assert.are.equal(2, #got)
      assert.are.equal("my-blog/blog", got[1].label)
      assert.truthy(got[1].description:find("mysql"))
      assert.are.equal("no-db/db", got[2].label)
    end)

    it("skips a connection whose name or database is not a string", function()
      local got = mentions._candidates({
        { name = vim.NIL, database = "blog" },
        { name = "ok", database = vim.NIL },
        { name = 42, database = "x" },
        nil,
      })
      assert.are.equal(1, #got)
      assert.are.equal("ok/db", got[1].label)
    end)
  end)

  describe("complete", function()
    it("fetches once and re-uses the cached list", function()
      local calls = 0
      connections.list_connections = function(cb)
        calls = calls + 1
        cb({ { name = "c1", dialect = "postgres", database = "d1" } })
      end

      local first, second
      mentions.complete("", function(items) first = items end)
      mentions.complete("", function(items) second = items end)

      assert.are.equal(1, calls)
      assert.are.equal("c1/d1", first[1].label)
      assert.are.equal("c1/d1", second[1].label)
    end)

    it("filters candidates by the typed prefix", function()
      connections.list_connections = function(cb)
        cb({
          { name = "prod", dialect = "postgres", database = "db" },
          { name = "staging", dialect = "postgres", database = "db" },
        })
      end
      mentions.invalidate()

      local items
      mentions.complete("pro", function(list) items = list end)
      assert.are.equal(1, #items)
      assert.are.equal("prod/db", items[1].label)
    end)

    it("refetches after invalidate()", function()
      local calls = 0
      connections.list_connections = function(cb)
        calls = calls + 1
        cb({ { name = "c" .. calls, dialect = "postgres" } })
      end

      local got
      mentions.complete("", function(items) got = items end)
      assert.are.equal("c1/db", got[1].label)

      mentions.invalidate()
      mentions.complete("", function(items) got = items end)
      assert.are.equal("c2/db", got[1].label)
      assert.are.equal(2, calls)
    end)
  end)

  describe("match", function()
    before_each(function()
      connections.get_connection_config = function(name)
        if name == "my-blog" then return { dialect = "mysql" } end
        return nil
      end
    end)

    it("classifies connection/database tokens", function()
      assert.same({ connection = "my-blog", database = "blog" }, mentions.match("my-blog/blog"))
    end)

    it("classifies connection/database/table tokens", function()
      assert.same(
        { connection = "my-blog", database = "blog", table = "users" },
        mentions.match("my-blog/blog/users")
      )
    end)

    it("rejects unknown connections and non-mention tokens", function()
      assert.is_nil(mentions.match("unknown/blog"))
      assert.is_nil(mentions.match("just-a-word"))
      assert.is_nil(mentions.match("src/app.lua"))
      assert.is_nil(mentions.match("test.sql"))
    end)

    it("answers nil (not a crash) on a non-string token", function()
      -- a nil/garbage token must fall back to file mentions, not break the
      -- completion that asked
      assert.is_nil(mentions.match(nil))
      assert.is_nil(mentions.match(42))
      assert.is_nil(mentions.match({}))
    end)
  end)

  describe("table_line", function()
    it("skips a column whose name or type is not a string", function()
      -- introspection JSON can carry a null/number where a name belongs;
      -- concatenating it used to take the whole schema summary down
      local line = mentions.table_line("users", nil, {
        { name = "id", type = "int" },
        { name = vim.NIL, type = "text" },
        { name = "ok", type = vim.NIL },
        { name = 42, type = "x" },
      })
      assert.equals("- users: id: int, ok", line)
    end)

    it("names a table whose name is not a string as a placeholder", function()
      assert.equals("- ?", mentions.table_line(vim.NIL, nil, nil))
    end)

    it("renders bare tables without columns", function()
      assert.equals("- users", mentions.table_line("users", nil, nil))
    end)
  end)

  describe("resolve", function()
    local async = require("poste-db.db_browser.async")
    local real_introspect

    before_each(function()
      real_introspect = async.run_introspect
    end)

    after_each(function()
      async.run_introspect = real_introspect
    end)

    it("rejects null connection/database fields instead of formatting them", function()
      for _, ref in ipairs({
        { connection = vim.NIL, database = "d" },
        { connection = "c", database = vim.NIL },
        { connection = "", database = "d" },
      }) do
        local md, err = "unset", "unset"
        assert.has_no.errors(function()
          mentions.resolve(ref, function(m, e) md, err = m, e end)
        end)
        assert.is_nil(md)
        assert.truthy(err:find("malformed", 1, true))
      end
    end)

    it("treats a null table field as a plain connection/database mention", function()
      local async_columns = {}
      async.run_introspect = function(conn, kind, _s, table_name, db, cb)
        async_columns[#async_columns + 1] = { kind = kind, table = table_name }
        if kind == "tables" then
          cb({ items = { { name = "users" } } })
        else
          cb({ items = { { name = "id", type = "int" } } })
        end
      end
      local md, err
      mentions.resolve({ connection = "c", database = "d", table = vim.NIL },
        function(m, e) md, err = m, e end)
      assert.is_nil(err)
      assert.truthy(md:find("Tables (1)", 1, true), md)
      assert.are.equal("tables", async_columns[1].kind)
    end)

    it("skips a nameless table row in a long listing", function()
      async.run_introspect = function(_conn, kind, _s, _t, _d, cb)
        assert.equals("tables", kind)
        local items = { { name = vim.NIL }, { name = 42 } }
        for i = 1, 25 do items[#items + 1] = { name = "t" .. i } end
        cb({ items = items })
      end
      local md, err
      assert.has_no.errors(function()
        mentions.resolve({ connection = "c", database = "d" }, function(m, e) md, err = m, e end)
      end)
      assert.is_nil(err)
      assert.truthy(md:find("Tables (27)", 1, true), md)
      assert.falsy(md:find("vim%.NIL"))
    end)
  end)
end)
