--- Dataset cell navigation --- cursor movement, header float, raw mode, sort, yank.
local D = require("poste-db.dataset")
local sql_state = require("poste-db.state")

local sql_highlights = require("poste-db.highlights")
local nav_state = require("poste-db.buffer.nav_state")
local header = require("poste-db.buffer.header")
local cell = require("poste-db.buffer.nav_cell")
local preview = require("poste-db.buffer.nav_preview")
local raw_mode = require("poste-db.buffer.nav_raw")
local sort_helper = require("poste-db.buffer.nav_sort")
local notify = require("poste-db.notify")
local cursor = require("poste-db.buffer.cursor")
local M = {}

local preview_win = nil

-- Helper: get pre-computed column positions for a data row
local function get_col_starts(tab, row)
  if not tab or not tab.buffer_col_starts or not tab.meta then return nil end
  local line_idx = (tab.meta.data_start_line or 1) + row - 1
  return tab.buffer_col_starts[line_idx]
end

------------------------------------------------------------------------------
-- Trace helpers (opt-in via sql_state._trace)
------------------------------------------------------------------------------
local T_items = {}
local function T_clear() T_items = {} end
local function T_mark(label)
  if not sql_state._trace then return end
  T_items[#T_items + 1] = { label = label, t = vim.fn.reltime() }
end
local function T_report()
  if not sql_state._trace or #T_items == 0 then return end
  local t0 = T_items[1].t
  local total = vim.fn.reltimefloat(vim.fn.reltime(t0)) * 1000
  local lines = {}
  for i, ti in ipairs(T_items) do
    local step = i == 1 and 0 or vim.fn.reltimefloat(vim.fn.reltime(T_items[i - 1].t, ti.t)) * 1000
    local cum  = vim.fn.reltimefloat(vim.fn.reltime(t0, ti.t)) * 1000
    lines[#lines + 1] = string.format("  %s: %7.3fms (+%.3f)", ti.label, cum, step)
  end
  lines[#lines + 1] = string.format("  total: %7.3fms", total)
  local msg = table.concat(lines, "\n")
  T_clear()
  sql_state.log("TRACE", "move_cell trace:\n" .. msg)
end

local function focus_cell(tab, row, col, update_header)
  T_mark("position_cursor")
  sql_state.cell.row = row
  sql_state.cell.col = col
  local line = M.position_cursor(row, col)
  T_mark("highlight_cell")
  sql_highlights.highlight_cell(D.dataset_buffer, row, col, tab.meta, line, get_col_starts(tab, row))
  if update_header then
    T_mark("header_update")
    header.update()
  end
end

function M.move_cell(drow, dcol)
  local tab = D.T()
  if not tab or not tab.meta or tab.meta.type ~= "resultset" then return end
  -- No cells to focus in an empty resultset (matches the render-side
  -- row_count > 0 guards); focusing would crash the cursor placement.
  if (tab.meta.row_count or 0) == 0 or (tab.meta.col_count or 0) == 0 then return end

  if sql_state._trace then T_clear() end
  T_mark("move_cell")

  local row = sql_state.cell.row + drow
  local col = sql_state.cell.col + dcol

  row = math.max(1, math.min(row, tab.meta.row_count or 0))
  col = math.max(1, math.min(col, tab.meta.col_count or 0))

  focus_cell(tab, row, col, false)
  T_mark("header_update")
  if dcol ~= 0 then
    header.update()
  end
  T_mark("done")
  T_report()
end

function M.goto_first_col()
  local tab = D.T()
  if not tab or not tab.meta then return end
  focus_cell(tab, sql_state.cell.row, 1, true)
end

function M.goto_last_col()
  local tab = D.T()
  if not tab or not tab.meta then return end
  local last = tab.meta.col_count or 1
  focus_cell(tab, sql_state.cell.row, last, true)
end

function M.goto_first_row()
  local tab = D.T()
  if not tab or not tab.meta then return end
  -- Same empty-resultset guard as move_cell/goto_last_row: gg on a 0-row
  -- result used to focus the placeholder line, because there is no cell row 1
  -- but focus_cell still computed a line index for it.
  if (tab.meta.row_count or 0) == 0 or (tab.meta.col_count or 0) == 0 then return end
  focus_cell(tab, 1, sql_state.cell.col, false)
end

function M.goto_last_row()
  local tab = D.T()
  if not tab or not tab.meta then return end
  -- Same guard move_cell applies: an empty resultset has no rows to focus,
  -- and `row_count or 1` let a 0 fall through to a border-row line index.
  if (tab.meta.row_count or 0) == 0 then return end
  focus_cell(tab, tab.meta.row_count, sql_state.cell.col, false)
end

function M.position_cursor(row, col)
  return cursor.position_cursor(row, col, T_mark)
end

function M.preview_cell()
  if preview_win and vim.api.nvim_win_is_valid(preview_win) then
    vim.api.nvim_set_current_win(preview_win)
    return
  end

  local tab = nav_state.get_resultset_data_tab()
  if not tab then return end
  local row = sql_state.cell.row
  local col = sql_state.cell.col

  local res, raw_val = cell.get_resultset_cell(tab, row, col)
  if not res then return end
  local text, ft = cell.pretty_print(raw_val)

  local col_name = M._column_name(res, col) -- guarded: rows without columns exist

  local float_buf, win = preview.open_preview_float(col_name, text, ft)
  if not float_buf then return end

  preview_win = win

  local close_fn = function()
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    preview_win = nil
  end
  preview.set_preview_keymaps(float_buf, close_fn)
end

function M.yank_cell()
  local tab = nav_state.get_resultset_data_tab()
  if not tab then return end
  local row = sql_state.cell.row
  local col = sql_state.cell.col
  local text, preview_text = cell.build_cell_yank_text(tab, row, col)
  vim.fn.setreg('"', text)
  vim.fn.setreg('+', text)
  notify.info(string.format('Yanked to clipboard: %s', preview_text))
end

function M.yank_column()
  local tab = nav_state.get_resultset_data_tab()
  local col = sql_state.cell.col
  local result, count, col_name = cell.build_column_yank_text(tab, col)
  if not result then return end
  vim.fn.setreg('"', result)
  vim.fn.setreg('+', result)
  notify.info(string.format('Yanked %d values from "%s"', count, col_name))
end

function M.sort_by_current_col()
  local tab = nav_state.get_resultset_data_tab()
  if not tab then return end
  if nav_state.block_if_dirty(tab) then return end
  local data = tab.data
  if not data or not data.results or #data.results == 0 then return end

  local col = sql_state.cell.col
  local lines, meta, render_opts = sort_helper.prepare_current_col_sort(tab, data, D.active_tab_idx, col)
  if not lines then return end

  tab.is_sorting = true
  local buffer = require("poste-db.buffer")
  buffer.render_dataset(lines, meta, render_opts)
  tab.is_sorting = false
  require("poste-db.buffer.search").recompute_after_view_change()
  M.move_cell(0, 0)
end

--- Delegates to buffer_nav_ui.build_status_winbar with current dataset context.
function M.build_status_winbar(meta)
  return require("poste-db.buffer.nav_ui").build_status_winbar(meta, D.T(), #D.tabs, D.active_tab_idx)
end

M.toggle_raw_mode = raw_mode.toggle

--- Close the cell-preview float, if any. The float is anchored to the cursor
--- (`relative="cursor"`), so header.close_anchored_windows — which sweeps only
--- windows anchored to the dataset window — never saw it: closing the dataset
--- panel left it behind as an orphan.
function M.close_preview()
  if preview_win and vim.api.nvim_win_is_valid(preview_win) then
    vim.api.nvim_win_close(preview_win, true)
  end
  preview_win = nil
end

--- Column name for a preview title. A hand-made or truncated response can
--- carry `rows` without `columns`; indexing nil there raised inside the K
--- keymap callback, which has no pcall.
function M._column_name(res, col)
  local meta = res and res.columns and res.columns[col]
  return meta and meta.name or "?"
end

M._test = {
  build_header_index = header.build_header_index,
  slice_header_to_win = header.slice_header_to_win,
  column_name = M._column_name,
}

return M
