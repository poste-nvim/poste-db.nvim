local M = {}

--- Register (or re-register) the poste_db provider and its filetype mappings.
--- The single definition of what the provider IS: every caller — setup(), the
--- InsertEnter retry, and :PosteDbCmpReload — must go through here, or the
--- copies drift (the reload command had already lost `async = true`).
--- @return boolean registered false when blink.cmp is not loadable
function M.register()
  local adapter = require("poste-db.completion.adapter")
  if not adapter.is_available() then return false end

  adapter.register_source({
    name = "poste_db",
    module = "poste-db.completion",
    label = "PosteDb",
    async = true,
    score_offset = 1000,
    min_keyword_length = 0,
    should_show_items = true,
  })
  adapter.register_filetype("poste_sql", "poste_db")
  adapter.register_filetype("poste_sqlite", "poste_db")
  return true
end

return M
