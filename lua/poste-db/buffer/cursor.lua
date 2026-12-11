--- Dataset cursor placement. A leaf module: search and navigation both need
--- to place the cursor without requiring each other.
local D = require("poste-db.dataset")
local sql_highlights = require("poste-db.highlights")

local M = {}

--- Place the dataset window cursor on (row, col) and return the rendered line.
--- Keeps the cell visible horizontally and left-aligns the first column.
--- @param row number visible row (1-based)
--- @param col number visible column (1-based)
--- @param trace_mark fun(label: string)|nil optional detailed trace hook
--- @return string rendered line ("" when no dataset window is open)
function M.position_cursor(row, col, trace_mark)
  local function mark(label)
    if trace_mark then trace_mark(label) end
  end
  local tab = D.T()
  if not tab or not tab.meta or not D.dataset_window then return "" end
  if not vim.api.nvim_win_is_valid(D.dataset_window) then return "" end

  local line_idx = (tab.meta.data_start_line or 1) + row - 1
  local buf = vim.api.nvim_win_get_buf(D.dataset_window)
  local last_col = tab.meta.col_count or 0

  -- Use pre-computed column byte/display offsets when available (O(1), no │ scan)
  local col_starts = tab.buffer_col_starts and tab.buffer_col_starts[line_idx]
  local target_col, target_disp, line, ranges
  if col_starts and col_starts[col + 1] then
    local tc = col_starts[col + 1]
    target_col = tc.ext_start
    target_disp = tc.disp_start
    mark("  pos:col_starts_lookup")
  else
    -- No mapped cell at this position (empty resultsets, short rows) —
    -- fall back to scanning the rendered line so target_disp stays a number.
    mark("  pos:get_line_fallback")
    line = vim.api.nvim_buf_get_lines(buf, line_idx - 1, line_idx, false)[1] or ""
    mark("  pos:find_cell_ranges")
    ranges = sql_highlights.find_cell_ranges(line, col + 1, last_col + 1)
    target_col = ranges and ranges.target.cursor_col or 0
    target_disp = vim.fn.strdisplaywidth(line:sub(1, target_col))
    mark("  pos:strdisp_fallback")
  end

  mark("  pos:winsaveview")
  local saved = vim.fn.winsaveview()
  local saved_leftcol = saved.leftcol
  local win_width = vim.api.nvim_win_get_width(D.dataset_window)

  local left_margin = 2
  local right_margin = 3
  local target_on_screen = target_disp >= math.max(0, saved_leftcol - left_margin)
    and target_disp < saved_leftcol + win_width - right_margin

  mark("  pos:cursor_set")
  if target_on_screen then
    local saved_sso = vim.api.nvim_get_option_value("sidescrolloff", { win = D.dataset_window })
    if saved_sso and saved_sso > 0 then
      vim.api.nvim_set_option_value("sidescrolloff", 0, { win = D.dataset_window })
    end
    pcall(vim.api.nvim_win_set_cursor, D.dataset_window, { line_idx, target_col })
    if saved_sso and saved_sso > 0 then
      vim.api.nvim_set_option_value("sidescrolloff", saved_sso, { win = D.dataset_window })
    end
  else
    pcall(vim.api.nvim_win_set_cursor, D.dataset_window, { line_idx, target_col })
  end

  -- Left-align to the buffer start when at the first data column so the
  -- row-number column (left padding + `#` cell) scrolls back into view.
  if col == 1 then
    local v = vim.fn.winsaveview()
    if v.leftcol ~= 0 then
      v.leftcol = 0
      vim.fn.winrestview(v)
    end
  end

  -- Right-align the last column when:
  -- 1. Cursor is on the last column (prevents sidescrolloff from pushing it left)
  -- 2. Moving right off-screen and remaining columns (target..last) fit in the window
  if last_col > 0 then
    local last_right
    if col_starts then
      local lc = col_starts[last_col + 1]
      if lc then
        last_right = lc.disp_end + 1
      end
    elseif ranges and ranges.last then
      last_right = vim.fn.strdisplaywidth(line:sub(1, ranges.last.ext_end + 3))
    end
    if last_right then
      local remaining_width = last_right - target_disp
      local should_right_align = col == last_col
        or (not target_on_screen and target_disp >= saved_leftcol and remaining_width <= win_width)
      if should_right_align then
        local v = vim.fn.winsaveview()
        local new_leftcol = math.max(0, last_right - win_width)
        if new_leftcol ~= v.leftcol then
          v.leftcol = new_leftcol
          vim.fn.winrestview(v)
        end
      end
    end
  end

  mark("  pos:done")
  return line or ""
end

return M
