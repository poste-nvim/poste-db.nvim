-- Startup smoke: run the real entry points a user's Neovim takes — the
-- plugin/ file auto-setup AND a plugin-manager `config` calling setup() again
-- — then exit non-zero on any error.
--
-- The unit specs stub blink.cmp; this one plants a stub that enforces the same
-- duplicate-id contract as the real add_source_provider, so the double-setup
-- path that broke startup is exercised end to end without a full plugin tree.
-- Run via tests/startup_smoke.sh.

local errors = {}

local function fail(msg) errors[#errors + 1] = msg end

local providers = {}
local lib = { per_filetype_provider_ids = {} }
package.loaded["blink.cmp"] = {
  add_source_provider = function(name, spec)
    if providers[name] ~= nil then
      error("Provider with id " .. name .. " already exists")
    end
    providers[name] = spec
  end,
  add_filetype_source = function(ft, src)
    lib.per_filetype_provider_ids[ft] = lib.per_filetype_provider_ids[ft] or {}
    table.insert(lib.per_filetype_provider_ids[ft], src)
  end,
}
package.loaded["blink.cmp.config"] = { sources = { providers = providers } }
package.loaded["blink.cmp.sources.lib"] = lib

-- The plugin/ entry runs before the editor is usable, so a setup() failure
-- must be reported, not propagated. Prove it by planting an init module that
-- raises and checking the entry swallows it into vim.notify.
do
  local real_init = package.loaded["poste-db.init"]
  local real_notify = vim.notify
  local notified
  vim.notify = function(msg, level) notified = { msg = msg, level = level } end
  package.loaded["poste-db.init"] = { setup = function() error("boom") end }
  local isolated = pcall(dofile, "plugin/poste-db.lua")
  vim.notify = real_notify
  package.loaded["poste-db.init"] = real_init
  if not isolated then fail("plugin/poste-db.lua propagated a setup() error") end
  if not notified then fail("plugin/poste-db.lua did not report a setup() error") end
end

-- Entry point 1: the plugin/ file, exactly as Neovim sources it at startup.
local ok_plugin, err_plugin = pcall(dofile, "plugin/poste-db.lua")
if not ok_plugin then fail("plugin/poste-db.lua: " .. tostring(err_plugin)) end

-- Entry point 2: lazy.nvim's `config` calling setup() a second time.
local ok_cfg, err_cfg = pcall(function()
  require("poste-db.init").setup({})
end)
if not ok_cfg then fail("second setup(): " .. tostring(err_cfg)) end

if providers.poste_db == nil then fail("poste_db provider was not registered") end
local sql = lib.per_filetype_provider_ids.poste_sql or {}
local sqli = lib.per_filetype_provider_ids.poste_sqlite or {}
if #sql ~= 1 or sql[1] ~= "poste_db" then
  fail("poste_sql mapping = {" .. table.concat(sql, ",") .. "}, want {poste_db}")
end
if #sqli ~= 1 or sqli[1] ~= "poste_db" then
  fail("poste_sqlite mapping = {" .. table.concat(sqli, ",") .. "}, want {poste_db}")
end

if #errors > 0 then
  io.stderr:write("startup smoke failed:\n  " .. table.concat(errors, "\n  ") .. "\n")
  vim.cmd("cq")
end
io.stdout:write("startup smoke: ok\n")
vim.cmd("qa!")
