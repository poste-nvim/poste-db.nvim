-- poste-db.nvim — SQL execution plugin for Poste.
-- Self-contained since the poste.nvim family dissolution: shared infra is
-- vendored under lua/poste-db/. The family poste binary (built/released by
-- poste.nvim) is ensured by setup().
--
-- This runs on Neovim's startup path, where an error blocks the editor from
-- opening. A plugin-manager `config` also calls setup() (lazy.nvim does), and
-- third-party APIs like blink.cmp's add_source_provider assert on duplicate
-- state — so keep the auto-setup guarded: report a broken plugin, never take
-- the whole session down with it. setup() itself is idempotent.
local ok, err = pcall(function()
  require("poste-db.init").setup(require("poste-db.compat").opt("config") or {})
end)
if not ok then
  vim.notify(
    "poste-db: setup() failed, the plugin is disabled for this session: " .. tostring(err),
    vim.log.levels.ERROR,
    { title = "poste-db.nvim" }
  )
end
