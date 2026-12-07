--- Dataset navigation state --- tab/window guards, dirty detection, resultset access.
local D = require("poste-db.dataset")
local C = require("poste-db.constants")
local notify = require("poste-db.notify")

local M = {}

function M.get_tab()
  return D.T()
end

function M.get_resultset_tab()
  local tab = D.T()
  if not tab or not tab.meta or tab.meta.type ~= "resultset" then
    return nil
  end
  return tab
end

function M.get_resultset_data_tab()
  local tab = M.get_resultset_tab()
  if not M.has_data(tab) then
    return nil
  end
  return tab
end


function M.is_dirty(tab)
  return tab and tab.edit_state and tab.edit_state.dirty or false
end

--- Whether `tab` (default: the active tab) holds uncommitted cell edits, and
--- if so warn. Every action that would replace the rendered view — sort,
--- filter, page change, tab/history switch, re-run, browser <CR> — refuses
--- while edits are pending, because re-rendering from the unedited layout
--- discards the queued INSERTs/UPDATEs/DELETEs without a word. That check was
--- spelled out (`if x.edit_state and x.edit_state.dirty then notify; return`)
--- at six call sites; this is the one copy.
--- @param tab table|nil
--- @return boolean blocked true when the caller should return now
function M.block_if_dirty(tab)
  if not M.is_dirty(tab) then return false end
  notify.warn(C.EDIT_CONFLICT_MSG)
  return true
end

function M.has_layout(tab)
  return tab and tab.layout ~= nil
end

function M.has_data(tab)
  return tab and tab.data ~= nil
end

return M
