--- Dataset column sort --- sort state tracking and sort payload builder.
local M = {}

function M.next_sort_state(tab, col)
  if not tab.sort or tab.sort.col ~= col then
    return { col = col, ascending = true }, false
  elseif tab.sort.ascending then
    return { col = col, ascending = false }, false
  else
    return nil, true
  end
end

function M.build_sort_render_payload(tab, active_idx)
  -- The row window is the page renderer's decision, not a second copy of it:
  -- with pagination off it renders the WHOLE view (page_size = total), so
  -- passing tab.page_size here showed 10 of 40 rows after a sort.
  tab.is_sorting = true
  local lines, meta = require("poste-db.buffer.page").render_current_view(tab)
  tab.is_sorting = false
  return lines, meta, {
    keep_tabs = true,
    keep_view = true,
    tab_index = active_idx,
    layout = tab.layout,
    rows_source = tab.rows_source,
    view_indices = tab.view_indices,
  }
end

function M.prepare_current_col_sort(tab, data, active_idx, col)
  if not tab or not data or not data.results or #data.results == 0 then return nil end

  local res = data.results[1]
  if not res.rows or #res.rows == 0 then return nil end

  local next_sort, is_reset = M.next_sort_state(tab, col)
  if is_reset then
    tab.sort = nil
  else
    tab.sort = next_sort
  end

  tab.rows_source = tab.rows_source or res.rows
  require("poste-db.dataset").compute_view_indices(tab)
  return M.build_sort_render_payload(tab, active_idx)
end

return M
