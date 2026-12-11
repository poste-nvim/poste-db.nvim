--- Item 22: the completion schema cache must actually be purgeable, and an
--- empty column list must not become authoritative.
local data = require("poste-db.completion.data")

local saved = {
  connections = package.loaded["poste-db.connections"],
  jobstart = vim.fn.jobstart,
  resolve_current_context = data.resolve_current_context,
}

local function cache() return data.get_cache() end

describe("completion schema cache", function()
  before_each(function()
    package.loaded["poste-db.connections"] = {
      resolve_connection_url = function() return "postgres://h:5432/blog" end,
      get_connection_config = function() return { dialect = "postgres" } end,
    }
    data.resolve_current_context = function()
      return { connection = "prod", database = "blog" }
    end
    cache()["prod/blog"] = { tables = { "orders" }, columns = { orders = { "id" } } }
    cache()["prod/blog/db:inventory"] = { tables = { "parts" }, columns = {} }
    cache()["prod/__databases__"] = { tables = { "blog", "inventory" } }
    cache()["dev/blog"] = { tables = { "keepme" }, columns = {} }
  end)

  after_each(function()
    for _, k in ipairs({ "prod/blog", "prod/blog/db:inventory", "prod/__databases__", "dev/blog" }) do
      cache()[k] = nil
    end
    package.loaded["poste-db.connections"] = saved.connections
    vim.fn.jobstart = saved.jobstart
    data.resolve_current_context = saved.resolve_current_context
  end)

  it("purges every entry of the current connection", function()
    data.clear_cache()
    assert.is_nil(cache()["prod/blog"])
    -- the per-database list is keyed `<conn>/<db>/db:<name>`; the old purge
    -- looked for keys starting with `db:` and matched none of them
    assert.is_nil(cache()["prod/blog/db:inventory"])
    assert.is_nil(cache()["prod/__databases__"])
    assert.truthy(cache()["dev/blog"])
  end)

  it("is a no-op without a connection context", function()
    data.resolve_current_context = function() return {} end
    data.clear_cache()
    assert.truthy(cache()["prod/blog"])
  end)

  local function fetch_columns(items)
    vim.fn.jobstart = function(_, opts)
      if opts.on_stdout then
        opts.on_stdout(1, { vim.json.encode({ items = items }) }, "")
      end
      if opts.on_exit then opts.on_exit(1, 0) end
      return 1
    end
    local finished = false
    data.ensure_columns("metrics", function() finished = true end)
    vim.wait(500, function() return finished end)
    return finished
  end

  it("does not cache an empty column list as authoritative", function()
    assert.is_true(fetch_columns({}))
    assert.is_nil(cache()["prod/blog"].columns["metrics"])
  end)

  it("caches a non-empty column list", function()
    assert.is_true(fetch_columns({ { name = "id" }, { name = "value" } }))
    assert.same({ "id", "value" }, cache()["prod/blog"].columns["metrics"])
  end)

  it("does not cache a scalar or null payload as an authoritative empty listing", function()
    -- `{"items": null}` decoded to the truthy vim.NIL, which ensure_tables
    -- stored as tables={} + tables_fetched=true: the table list then stayed
    -- empty until restart.
    cache()["prod/blog"] = nil
    local started = 0
    local function run_with_stdout(line)
      vim.fn.jobstart = function(_, opts)
        started = started + 1
        if opts.on_stdout then opts.on_stdout(1, { line }, "") end
        if opts.on_exit then opts.on_exit(1, 0) end
        return 1
      end
      local done = false
      data.ensure_tables(function() done = true end)
      assert.is_true(vim.wait(500, function() return done end))
    end

    run_with_stdout('{"items":null}')
    assert.is_nil(cache()["prod/blog"] and cache()["prod/blog"].tables_fetched,
      "a null listing must not be cached as fetched")
    run_with_stdout('42')
    assert.is_nil(cache()["prod/blog"] and cache()["prod/blog"].tables_fetched,
      "a scalar payload must not be cached as fetched")
    assert.equals(2, started)
  end)

  it("memoizes a successful empty table listing instead of refetching", function()
    -- A database that really has no tables answered `[]`; the old
    -- `#tables > 0` guard treated that as "not fetched yet" and re-spawned
    -- `poste introspect` on every completion request.
    local started = 0
    vim.fn.jobstart = function(_, opts)
      started = started + 1
      if opts.on_stdout then
        opts.on_stdout(1, { vim.json.encode({ items = {} }) }, "")
      end
      if opts.on_exit then opts.on_exit(1, 0) end
      return 1
    end
    cache()["prod/blog"] = nil
    local first = false
    data.ensure_tables(function() first = true end)
    assert.is_true(vim.wait(500, function() return first end))
    assert.equals(1, started)
    assert.same({}, cache()["prod/blog"].tables)

    local second = false
    data.ensure_tables(function() second = true end)
    assert.is_true(vim.wait(500, function() return second end))
    assert.equals(1, started, "an empty listing is a cached answer, not a miss")
  end)

  it("survives null and scalar items without stranding the waiters", function()
    -- `i.name` on a `[null]`/`[42]` entry raised inside on_stdout, so
    -- flush() never ran and every completion waiting on this key hung.
    local items = { vim.NIL, 42, { name = vim.NIL }, { name = "id" }, { name = "value" } }
    vim.fn.jobstart = function(_, opts)
      if opts.on_stdout then
        opts.on_stdout(1, { vim.json.encode({ items = items }) }, "")
      end
      if opts.on_exit then opts.on_exit(1, 0) end
      return 1
    end
    local finished = false
    data.ensure_columns("metrics", function() finished = true end)
    assert.is_true(vim.wait(500, function() return finished end),
      "the fetch must flush after a hostile listing")
    assert.same({ "id", "value" }, cache()["prod/blog"].columns["metrics"])
  end)

  it("flushes the waiters when jobstart raises E475 on a vanished binary", function()
    -- find_binary answered a moment before; the path is gone now. jobstart
    -- raises Vim:E475 instead of returning an error code — unwrapped, the
    -- raise escaped into whatever triggered the fetch and the queued
    -- callbacks hung forever.
    vim.fn.jobstart = function()
      error("Vim:E475: /nonexistent/poste-vanished is not executable")
    end
    local finished = false
    local ok, err = pcall(data.ensure_columns, "metrics", function() finished = true end)
    assert.is_true(ok, "the raise must not escape the fetch: " .. tostring(err))
    vim.wait(500, function() return finished end)
    assert.is_true(finished, "a raise must flush the queued callbacks with the exit default")
  end)

  it("aborts an in-flight fetch on clear_cache so its waiters are not stranded", function()
    -- A fetch that is still running when DDL invalidates the cache can never
    -- deliver: clear_cache bumps the epoch, so the job's stdout is dropped and
    -- it never flushes. Every callback queued behind it hung, and because
    -- `fetching[fkey]` stayed true nothing ever re-fetched that key — the
    -- first completion after a CREATE/ALTER returned an empty list for the
    -- rest of the session.
    local started = 0
    vim.fn.jobstart = function()
      started = started + 1
      return 1  -- job accepted, but stdout/exit never arrive
    end
    local finished = false
    data.ensure_columns("metrics", function() finished = true end)
    assert.equals(1, started)
    assert.is_false(finished)

    data.clear_cache()
    assert.is_true(finished, "clear_cache must flush the waiters of the fetch it aborts")

    -- ...and the key must be fetchable again instead of queueing on the dead job.
    data.ensure_columns("metrics", function() end)
    assert.equals(2, started, "a fetch after clear_cache must start a new job")

    -- Leave no in-flight key behind for the next test.
    data.clear_cache()
  end)

  it("keeps a stale job's exit from flushing a newer fetch of the same key", function()
    -- The watchdog/on_exit of an aborted job used to look only at
    -- `fetching[key]`, so it flushed whichever callbacks held the key *now* —
    -- a healthy slow second fetch was killed by the first job's leftovers.
    -- Distinct job ids per start: clear_cache stops `inflight[key]`, and a
    -- constant id would make the second job look like the first one's owner.
    local exits = {}
    local next_id = 0
    vim.fn.jobstart = function(_, opts)
      next_id = next_id + 1
      exits[next_id] = opts.on_exit
      return next_id
    end
    local first_done, second_done = false, false
    data.ensure_columns("metrics", function() first_done = true end)
    data.clear_cache()
    assert.is_true(first_done)

    data.ensure_columns("metrics", function() second_done = true end)
    -- The first job's exit arrives late; it must not touch the second fetch.
    exits[1](1, 0)
    assert.is_false(second_done, "a stale job must not flush the current fetch's waiters")

    exits[2](2, 0)
    vim.wait(500, function() return second_done end)
    assert.is_true(second_done)

    -- Leave no in-flight key behind for the next test.
    data.clear_cache()
  end)
end)

--- Item 22 follow-up: the connection-name cache had the same authority
--- problem one level up — it cached "we have looked at connections.toml"
--- forever, so a connection added mid-session never reached `USE <tab>`.
describe("completion connection names", function()
  local tmpdir
  local saved_conn_mod, saved_toml_mod, saved_search_dir
  local parse_calls

  local function write_config(text, mtime)
    local path = tmpdir .. "/connections.toml"
    vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
    -- getftime has one-second granularity: pin explicit values so the second
    -- write cannot look like "unchanged" just because both landed now
    vim.loop.fs_utime(path, mtime, mtime)
    return path
  end

  local function collect()
    local names
    data.ensure_conn_names(function(n) names = n end)
    vim.wait(1000, function() return names ~= nil end)
    return names or {}
  end

  before_each(function()
    tmpdir = vim.fn.tempname()
    vim.fn.mkdir(tmpdir, "p")
    parse_calls = 0
    saved_conn_mod = package.loaded["poste-db.connections"]
    saved_toml_mod = package.loaded["poste-db.toml"]
    saved_search_dir = data.search_dir
    package.loaded["poste-db.connections"] = {
      find_connections_toml = function(dir)
        local p = dir .. "/connections.toml"
        return vim.fn.filereadable(p) == 1 and p or nil
      end,
      get_env_vars = function() return {} end,
      apply_env = function(conn) return conn end,
    }
    package.loaded["poste-db.toml"] = {
      parse_file = function(path)
        parse_calls = parse_calls + 1
        local out = {}
        for _, line in ipairs(vim.fn.readfile(path)) do
          local name = line:match("^%[([%w%-_]+)%]$")
          if name then out[name] = { dialect = "postgres" } end
        end
        return out
      end,
    }
    data.search_dir = function() return tmpdir end
  end)

  after_each(function()
    package.loaded["poste-db.connections"] = saved_conn_mod
    package.loaded["poste-db.toml"] = saved_toml_mod
    data.search_dir = saved_search_dir
    pcall(vim.fn.delete, tmpdir, "rf")
  end)

  it("re-reads when connections.toml changes", function()
    write_config("[alpha]\ndialect = \"postgres\"\n", 1700000000)
    assert.same({ "alpha" }, collect())
    assert.equals(1, parse_calls)
    write_config("[alpha]\ndialect = \"postgres\"\n[beta]\ndialect = \"mysql\"\n", 1700000600)
    assert.same({ "alpha", "beta" }, collect())
    assert.equals(2, parse_calls, "a touched file must not serve the old names")
  end)

  it("serves the cache while the file is untouched", function()
    write_config("[alpha]\ndialect = \"postgres\"\n", 1700000000)
    assert.same({ "alpha" }, collect())
    assert.same({ "alpha" }, collect())
    assert.equals(1, parse_calls, "the same path + mtime is a cache hit")
  end)

  it("offers only SQL connection sections", function()
    write_config("[alpha]\ndialect = \"postgres\"\n", 1700000000)
    package.loaded["poste-db.toml"].parse_file = function()
      return {
        version = 2,
        alpha = { dialect = "postgres" },
        cache = { dialect = "redis" },
      }
    end
    assert.same({ "alpha" }, collect())
  end)
end)
