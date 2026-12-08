--- completion.adapter — the blink.cmp seam. The adapter lazy-loads
--- blink.cmp, so specs plant a fake module in package.loaded (require
--- returns it before any real searcher runs) and drive the pass-through
--- behavior without a real blink install.
local function plant_blink(name, module)
  package.loaded[name] = module
end

describe("completion adapter", function()
  after_each(function()
    package.loaded["blink.cmp"] = nil
    package.loaded["blink.cmp.config"] = nil
    package.loaded["blink.cmp.sources.lib"] = nil
    package.loaded["blink.cmp.completion.trigger"] = nil
    package.loaded["poste-db.completion.adapter"] = nil
  end)

  local function fresh_adapter()
    package.loaded["poste-db.completion.adapter"] = nil
    return require("poste-db.completion.adapter")
  end

  it("show() forwards opts to blink.cmp's top-level show", function()
    local seen = {}
    -- adapter calls the planted module with a DOT call (b.show(opts)):
    -- no self, opts is the first and only argument.
    plant_blink("blink.cmp", { show = function(opts) seen[#seen + 1] = opts end })
    local adapter = fresh_adapter()
    adapter.show({ force = true, trigger_kind = "manual" })
    adapter.show()
    assert.same({ { force = true, trigger_kind = "manual" }, nil }, seen)
  end)

  it("show() falls back to completion.trigger when blink has no show", function()
    local seen
    plant_blink("blink.cmp", {})
    plant_blink("blink.cmp.completion.trigger", { show = function(opts) seen = opts end })
    local adapter = fresh_adapter()
    adapter.show() -- no opts: the fallback supplies its force-show default
    assert.same({ force = true }, seen)
  end)

  it("is_available / has_provider reflect the stubbed blink", function()
    plant_blink("blink.cmp", {})
    local adapter = fresh_adapter()
    assert.is_true(adapter.is_available())
    assert.is_false(adapter.has_provider("poste_db"))
    package.loaded["blink.cmp"] = nil
    adapter = fresh_adapter()
    assert.is_false(adapter.is_available())
  end)

  it("register_source / register_filetype are no-ops without blink", function()
    local adapter = fresh_adapter()
    assert.has_no_error(function()
      adapter.register_source({ name = "poste_db", module = "poste-db.completion" })
      adapter.register_filetype("poste_sql", "poste_db")
    end)
  end)
end)

--- register.register() is the single definition of the poste_db provider.
--- :PosteDbCmpReload used to inline the whole spec, so two places had to be
--- kept in step for every field; it had already dropped `async = true` (latent,
--- since the adapter defaults it to true).
describe("completion register", function()
  after_each(function()
    package.loaded["blink.cmp"] = nil
    package.loaded["poste-db.completion.adapter"] = nil
    package.loaded["poste-db.completion.register"] = nil
  end)

  local function fresh_register()
    package.loaded["poste-db.completion.adapter"] = nil
    package.loaded["poste-db.completion.register"] = nil
    return require("poste-db.completion.register")
  end

  it("reports false when blink.cmp is absent", function()
    -- setup() keys its InsertEnter retry off this: register() raises nothing
    -- when blink is missing, so a pcall around it was always true and the
    -- retry was unreachable dead code.
    assert.is_false(fresh_register().register())
  end)

  it("registers the async provider and both filetypes", function()
    local sources, filetypes = {}, {}
    plant_blink("blink.cmp", {
      add_source_provider = function(name, spec) sources[#sources + 1] = { name = name, spec = spec } end,
      add_filetype_source = function(ft, src) filetypes[#filetypes + 1] = { ft = ft, src = src } end,
    })
    assert.is_true(fresh_register().register())

    assert.equals(1, #sources)
    assert.equals("poste_db", sources[1].name)
    assert.equals("poste-db.completion", sources[1].spec.module)
    -- The inlined copy in :PosteDbCmpReload omitted `async`, which the adapter
    -- defaults to true anyway — so that particular drift was latent, not a
    -- live bug. Asserting it here keeps a future `async = false` in this one
    -- place from being silently undone by a second copy.
    assert.is_true(sources[1].spec.async)
    assert.same(
      { { ft = "poste_sql", src = "poste_db" }, { ft = "poste_sqlite", src = "poste_db" } },
      filetypes
    )
  end)

  it("is idempotent because setup() runs twice (plugin file + user config)", function()
    -- plugin/poste-db.lua calls setup() at load and the user's lazy spec calls
    -- it again. blink's add_source_provider asserts on a duplicate id, which
    -- pcall used to swallow before init.lua stopped wrapping register().
    local providers = {}
    local lib = { per_filetype_provider_ids = {} }
    plant_blink("blink.cmp", {
      add_source_provider = function(name, spec)
        assert(providers[name] == nil, "Provider with id " .. name .. " already exists")
        providers[name] = spec
      end,
      add_filetype_source = function(ft, src)
        lib.per_filetype_provider_ids[ft] = lib.per_filetype_provider_ids[ft] or {}
        table.insert(lib.per_filetype_provider_ids[ft], src)
      end,
    })
    plant_blink("blink.cmp.config", { sources = { providers = providers } })
    plant_blink("blink.cmp.sources.lib", lib)

    local register = fresh_register()
    assert.is_true(register.register())
    assert.has_no_error(function() assert.is_true(register.register()) end)

    assert.is_not_nil(providers.poste_db)
    assert.same({ "poste_db" }, lib.per_filetype_provider_ids.poste_sql)
    assert.same({ "poste_db" }, lib.per_filetype_provider_ids.poste_sqlite)
  end)
end)
