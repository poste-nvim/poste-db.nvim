local notify = require("poste-db.notify")
local const = require("poste-db.constants")

describe("notify", function()
  local saved, calls

  before_each(function()
    saved = vim.notify
    calls = {}
    vim.notify = function(msg, level, opts)
      calls[#calls + 1] = { msg = msg, level = level, opts = opts }
    end
  end)

  after_each(function()
    vim.notify = saved
  end)

  it("stamps the plugin title and the matching level", function()
    notify.info("i")
    notify.warn("w")
    notify.error("e")

    assert.equals(3, #calls)
    assert.same({ msg = "i", level = vim.log.levels.INFO, opts = { title = const.PLUGIN_TITLE } }, calls[1])
    assert.same({ msg = "w", level = vim.log.levels.WARN, opts = { title = const.PLUGIN_TITLE } }, calls[2])
    assert.same({ msg = "e", level = vim.log.levels.ERROR, opts = { title = const.PLUGIN_TITLE } }, calls[3])
  end)

  it("resolves vim.notify per call so a stub installed later is honored", function()
    local inner = {}
    vim.notify = function(msg) inner[#inner + 1] = msg end

    notify.info("after")

    assert.equals(0, #calls)
    assert.same({ "after" }, inner)
  end)

  it("keeps caller opts and lets an explicit title win", function()
    notify.info("a", { timeout = 50 })
    notify.warn("b", { title = "Custom" })
    notify.error("c", { title = false })

    assert.same({ timeout = 50, title = const.PLUGIN_TITLE }, calls[1].opts)
    assert.same({ title = "Custom" }, calls[2].opts)
    assert.equals(false, calls[3].opts.title)
  end)

  it("passes a computed level through M.notify", function()
    notify.notify("x", vim.log.levels.TRACE)

    assert.equals(vim.log.levels.TRACE, calls[1].level)
    assert.equals(const.PLUGIN_TITLE, calls[1].opts.title)
  end)

  it("does not mutate the caller's opts table", function()
    local opts = { timeout = 10 }

    notify.info("x", opts)

    assert.same({ timeout = 10 }, opts)
  end)
end)
