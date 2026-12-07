--- vendored from poste.nvim@5b3759e lua/poste/layout.lua (family dissolution).
local M = {}

--- No real terminal draws more than this in one line; a width beyond it is
--- a corrupt value (1e999 decodes to math.huge), not a request to allocate.
local MAX_RENDER_WIDTH = 10000
local MAX_COUNT = 9007199254740991

--- A caller-supplied width: finite, non-negative, clamped. `string.rep` with
--- math.huge died with "not enough memory".
local function sane_width(n, default)
  n = tonumber(n) or default
  if n ~= n or n < 0 then return default end
  return math.min(math.floor(n), MAX_RENDER_WIDTH)
end

--- A progress counter: finite, integral, and bounded so `%d` cannot clamp a
--- corrupt value to int64 max.
local function sane_count(n)
  n = tonumber(n)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return 0 end
  return math.max(-MAX_COUNT, math.min(math.floor(n), MAX_COUNT))
end

--- Display text of a field that may be a decoded null or scalar.
local function display_text(v)
  if v == nil or v == vim.NIL then return "" end
  if type(v) == "string" then return v end
  return tostring(v)
end

--- A display-text option with a default. Only absent values take the default,
--- so an intentional empty string (no ellipsis, no separator) still wins.
local function text_or(v, default)
  if v == nil or v == vim.NIL or v == false then return default end
  return display_text(v)
end

--- A highlight group name with a default. A decoded null is truthy userdata
--- and reached nvim_buf_set_extmark as an invalid group.
local function hl_or(v, default)
  if type(v) ~= "string" or v == "" then return default end
  return v
end

local function opts_table(opts)
  return type(opts) == "table" and opts or {}
end

local function has_title(col)
  if type(col) ~= "table" then return false end
  return col.title ~= nil and col.title ~= vim.NIL and col.title ~= false
end

local state = nil
local function get_state()
  if not state then state = require("poste-db.state") end
  return state
end

local function setup_hl()
  vim.api.nvim_set_hl(0, "PosteCoreLayoutSectionTitle", { fg = 0x7dcfff, bold = true })
  vim.api.nvim_set_hl(0, "PosteCoreLayoutParagraph",   { fg = 0x565f89 })
  vim.api.nvim_set_hl(0, "PosteCoreLayoutKey",          { fg = 0x98c379, bold = true })
  vim.api.nvim_set_hl(0, "PosteCoreLayoutValue",        { fg = 0xa9b1d6 })
  get_state().apply_highlight_overrides({
    "PosteCoreLayoutSectionTitle", "PosteCoreLayoutParagraph",
    "PosteCoreLayoutKey", "PosteCoreLayoutValue",
  })
end
setup_hl()
-- Grouped + clear so a module reload cannot stack duplicate handlers: a bare
-- `nvim_create_autocmd` here registered one more callback per re-require (the
-- spec harness resets package.loaded), and every :colorscheme then re-ran the
-- highlight setup once per stale registration (LEARNINGS #20 class).
local hl_group = vim.api.nvim_create_augroup("PosteDbLayoutHL", { clear = true })
vim.api.nvim_create_autocmd("ColorScheme", { group = hl_group, callback = setup_hl })

--- Word-wrap text at spaces, falling back to a hard break. Widths are
--- DISPLAY widths (CJK chars count 2 columns) and every cut lands on a
--- character boundary (strcharpart), so multi-byte text is never split
--- into invalid UTF-8 — the byte-based version emitted half-characters
--- for any width not divisible by the character width.
local function word_wrap(text, max_width)
  text = display_text(text)
  max_width = sane_width(max_width, 60)
  if max_width <= 0 then return { text } end
  if vim.fn.strdisplaywidth(text) <= max_width then return { text } end
  local lines = {}
  local nchars = vim.fn.strchars(text)
  local start = 0
  while start < nchars do
    local remaining = vim.fn.strcharpart(text, start)
    if vim.fn.strdisplaywidth(remaining) <= max_width then
      table.insert(lines, remaining)
      break
    end
    -- largest character prefix of `remaining` that fits max_width columns
    local fit, width = 0, 0
    for i = 0, nchars - start - 1 do
      local cw = vim.fn.strdisplaywidth(vim.fn.strcharpart(remaining, i, 1))
      if width + cw > max_width then break end
      width = width + cw
      fit = fit + 1
    end
    if fit == 0 then fit = 1 end -- a single char wider than the line: emit it anyway
    local slice = vim.fn.strcharpart(remaining, 0, fit)
    -- prefer a break at the last whitespace inside the fitted slice
    local space_pos = slice:match("^.*()%s")
    if space_pos and space_pos > 1 then
      table.insert(lines, slice:sub(1, space_pos - 1))
      local rest = remaining:sub(space_pos):match("^%s*(.*)")
      if rest == "" then break end
      start = nchars - vim.fn.strchars(rest)
    else
      table.insert(lines, slice)
      start = start + fit
    end
  end
  return lines
end

--- Word-wrap text at spaces, falling back to hard break.
---@param text string
---@param max_width number
---@return string[]
function M.word_wrap(text, max_width)
  return word_wrap(text, max_width)
end

--- Longest character prefix of `s` whose DISPLAY width fits `max_width`
--- (CJK chars count 2). The truncate paths must budget in display columns:
--- a char-counted cut overflowed the container for any text wider than
--- char-per-column.
local function dw_prefix(s, max_width)
  local nchars = vim.fn.strchars(s)
  local width = 0
  for i = 0, nchars - 1 do
    local cw = vim.fn.strdisplaywidth(vim.fn.strcharpart(s, i, 1))
    if width + cw > max_width then
      return vim.fn.strcharpart(s, 0, i)
    end
    width = width + cw
  end
  return s
end

--- Longest character suffix of `s` whose DISPLAY width fits `max_width`.
local function dw_suffix(s, max_width)
  local nchars = vim.fn.strchars(s)
  local width = 0
  local start = nchars
  for i = nchars - 1, 0, -1 do
    local cw = vim.fn.strdisplaywidth(vim.fn.strcharpart(s, i, 1))
    if width + cw > max_width then break end
    width = width + cw
    start = i
  end
  return vim.fn.strcharpart(s, start)
end

--- Pad text to a given display width (handles CJK via strdisplaywidth).
---@param text string
---@param width number Target display width
---@return string
local function pad(text, width)
  text = display_text(text)
  width = sane_width(width, 0)
  local dw = vim.fn.strdisplaywidth(text)
  local padding = math.max(0, width - dw)
  return text .. string.rep(" ", padding)
end
M.pad = pad

--- Left-aligned cell with fixed width. Pads with spaces if text is shorter, no truncation.
---@param text string
---@param width number
---@return string
function M.cell(text, width)
  return pad(text, width)
end

--- Dynamic line that fills a container width. Truncates with ellipsis if text exceeds.
---@param opts table
---  - text: string (required)
---  - container_width: number (required)
---  - padding: { left?: number, right?: number } (optional)
---  - ellipsis: string (optional, default "...")
---  - truncate_at: "left"|"mid"|"right" (optional, default "right")
---@return string
function M.dynamic_line(opts)
  opts = opts_table(opts)
  local padding = opts_table(opts.padding)
  local text = display_text(opts.text)
  local cw = sane_width(opts.container_width, 60)
  local pad_left = sane_width(padding.left, 0)
  local pad_right = sane_width(padding.right, 0)
  local ellipsis = text_or(opts.ellipsis, "...")
  local truncate_at = opts.truncate_at or "right"
  local content_width = cw - pad_left - pad_right
  if content_width <= 0 then return string.rep(" ", cw) end

  local s = tostring(text)
  local dw = vim.fn.strdisplaywidth(s)
  if dw > content_width then
    local el_dw = vim.fn.strdisplaywidth(ellipsis)
    -- truncation budgets are DISPLAY widths (dw_prefix/dw_suffix), so a
    -- CJK-heavy string can no longer overflow the container
    local avail = math.max(0, content_width - el_dw)
    if truncate_at == "left" then
      local keep = dw_suffix(s, avail)
      return string.rep(" ", pad_left) .. ellipsis .. keep .. string.rep(" ", pad_right)
    elseif truncate_at == "mid" then
      local left_budget = math.floor(avail / 2)
      local left_part = dw_prefix(s, left_budget)
      local right_part = dw_suffix(s, avail - left_budget)
      return string.rep(" ", pad_left) .. left_part .. ellipsis .. right_part .. string.rep(" ", pad_right)
    else
      local truncated = dw_prefix(s, avail)
      return string.rep(" ", pad_left) .. truncated .. ellipsis .. string.rep(" ", pad_right)
    end
  end
  return string.rep(" ", pad_left) .. s .. string.rep(" ", content_width - dw) .. string.rep(" ", pad_right)
end

--- Left/right alignment on the same line.
---@param left string Left-aligned text
---@param right string Right-aligned text
---@param opts? { width?: number }
---@return string[]
function M.space_between(left, right, opts)
  opts = opts_table(opts)
  local width = sane_width(opts.width, 60)
  left = display_text(left)
  right = display_text(right)
  local left_dw = vim.fn.strdisplaywidth(left)
  local right_dw = vim.fn.strdisplaywidth(right)
  local gap = math.max(0, width - left_dw - right_dw)
  return { left .. string.rep(" ", gap) .. right }
end

--- Multi-column layout. Each column has a title and items.
--- Columns are equally sized; the last column absorbs rounding.
---@param cols table[] { title: string, items: string[] }[]
---@param opts? { width?: number, title_hl?: string }
---@return { lines: string[], highlights: table[] }
function M.columns(cols, opts)
  opts = opts_table(opts)
  local width = sane_width(opts.width, 60)
  if type(cols) ~= "table" then cols = {} end
  local n = #cols
  if n == 0 then return { lines = {}, highlights = {} } end

  local col_width = math.floor(width / n)
  local last_col_width = width - col_width * (n - 1)

  local max_rows = 0
  for _, col in ipairs(cols) do
    local items = type(col) == "table" and type(col.items) == "table" and col.items or {}
    local nrows = #items
    if has_title(col) then nrows = nrows + 1 end
    max_rows = math.max(max_rows, nrows)
  end

  local lines = {}
  local highlights = {}
  local title_hl = hl_or(opts.title_hl, "Title")

  for i = 1, max_rows do
    local parts = {}
    for j, col in ipairs(cols) do
      local cw = j == n and last_col_width or col_width
      local item
      local is_title = false
      local items = type(col) == "table" and type(col.items) == "table" and col.items or {}
      if i == 1 and has_title(col) then
        item = display_text(col.title)
        is_title = true
      elseif has_title(col) then
        item = items[i - 1] or ""
      else
        item = items[i] or ""
      end
      local padded = M.cell(item, cw)
      table.insert(parts, padded)
      if is_title then
        local offset = 0
        for k = 1, j - 1 do
          local kw = k == n and last_col_width or col_width
          offset = offset + kw + 1
        end
        local dw = vim.fn.strdisplaywidth(item)
        table.insert(highlights, {
          line = i - 1,
          col_start = offset,
          col_end = offset + dw,
          hl_group = title_hl,
        })
      end
    end
    table.insert(lines, table.concat(parts, " "))
  end

  return { lines = lines, highlights = highlights }
end

--- Render a progress bar. Returns bar + label without padding to total_width.
---@param current number
---@param total number
---@param opts? { bar_width?: number }
---@return string[]
function M.progress(current, total, opts)
  opts = opts_table(opts)
  -- `bar_width` comes from callers that may pass a decoded number (a hand-
  -- built tab or a corrupt config): 1e999 makes string.rep allocate until
  -- "table overflow". A width is at most the screen, so clamp the same way
  -- the fill math already clamps the percentage.
  local bar_width = sane_width(opts.bar_width, 20)
  if bar_width > 1000 then bar_width = 1000 end
  current = sane_count(current)
  total = sane_count(total)
  local pct = total > 0 and (current / total) or 0
  -- Clamp to [0, 1]: a caller that reports more processed than total (a
  -- summary event whose succeeded+failed exceeds the progress event's total,
  -- or a hand-built tab) used to draw more █ cells than the bar's width and a
  -- "150%" label — the fill overflowed and the empty-pad math went negative.
  if pct < 0 then pct = 0 elseif pct > 1 then pct = 1 end
  local filled = math.floor(pct * bar_width)
  local frac = math.floor((pct * bar_width - filled) * 8)

  local bar_parts = {}
  for _ = 1, filled do
    table.insert(bar_parts, "█")
  end
  if frac > 0 and filled < bar_width then
    local bar_chars = { " ", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█" }
    table.insert(bar_parts, bar_chars[frac + 1])
  end
  local bar = table.concat(bar_parts) .. string.rep("░", bar_width - filled - (frac > 0 and 1 or 0))

  local label = string.format("%d/%d %d%%", current, total, math.floor(pct * 100))
  return { bar .. " " .. label }
end

--- Separator line.
---@param opts? { width?: number, char?: string }
---@return string[]
function M.separator(opts)
  opts = opts_table(opts)
  local width = sane_width(opts.width, 60)
  local char = text_or(opts.char, "─")
  return { string.rep(char, width) }
end

--- Section title with highlight.
---@param opts table
---  - text: string
---  - indent: number? (default 2)
---  - hl: string? (default "PosteCoreLayoutSectionTitle", highlight group name)
---@return { lines: string[], highlights: table[] }
function M.section_title(opts)
  opts = opts_table(opts)
  local text = display_text(opts.text)
  local indent = sane_width(opts.indent, 2)
  local hl = hl_or(opts.hl, "PosteCoreLayoutSectionTitle")
  local prefix = string.rep(" ", indent)
  local line = prefix .. text
  local dw = vim.fn.strdisplaywidth(text)
  return {
    lines = { line },
    highlights = { { line = 0, col_start = indent, col_end = indent + dw, hl_group = hl } },
  }
end

--- Paragraph with optional word-wrap.
---@param opts table
---  - text: string|string[] (single string or array of lines)
---  - max_width: number (container width)
---  - indent: number? (default 4)
---  - auto_wrap: boolean? (default true)
---  - hl: string? (default "PosteCoreLayoutParagraph", highlight group name)
---@return { lines: string[], highlights: table[] }
function M.paragraph(opts)
  opts = opts_table(opts)
  local text = opts.text
  if text == nil or text == vim.NIL then text = "" end
  local max_width = sane_width(opts.max_width, 60)
  local indent = sane_width(opts.indent, 4)
  local auto_wrap = opts.auto_wrap ~= false
  local hl = hl_or(opts.hl, "PosteCoreLayoutParagraph")
  local prefix = string.rep(" ", indent)
  local max_line = max_width - indent

  local lines = {}
  local highlights = {}
  local texts = type(text) == "table" and text or { text }

  for _, t in ipairs(texts) do
    local raw = display_text(t)
    if auto_wrap then
      local wrapped = word_wrap(raw, max_line)
      for _, wl in ipairs(wrapped) do
        local li = #lines
        table.insert(lines, prefix .. wl)
        table.insert(highlights, { line = li, col_start = 0, col_end = #lines[li + 1], hl_group = hl })
      end
    else
      local li = #lines
      table.insert(lines, prefix .. raw)
      table.insert(highlights, { line = li, col_start = 0, col_end = #lines[li + 1], hl_group = hl })
    end
  end

  return { lines = lines, highlights = highlights }
end

--- Keymap hint bar. Each entry is rendered as `[key label]`.
---@param opts table
---  - mapping: { key: string, label: string }[] (ordered list of key-label pairs)
---  - key_hl: string? (default "PosteCoreLayoutKey", highlight group for key)
---  - value_hl: string? (default "PosteCoreLayoutValue", highlight group for label)
---  - indent: number? (default 4)
---  - sep: string? (default "  ", separator between entries)
---@return { lines: string[], highlights: table[] }
function M.keymaps(opts)
  opts = opts_table(opts)
  local mapping = type(opts.mapping) == "table" and opts.mapping or {}
  local key_hl = hl_or(opts.key_hl, "PosteCoreLayoutKey")
  local value_hl = hl_or(opts.value_hl, "PosteCoreLayoutValue")
  local indent = sane_width(opts.indent, 4)
  local sep = text_or(opts.sep, "  ")
  local prefix = string.rep(" ", indent)

  local parts = { prefix }
  local highlights = {}
  local byte_pos = #prefix

  for _, entry in ipairs(mapping) do
    entry = opts_table(entry)
    local key = display_text(entry.key)
    local label = display_text(entry.label)
    local segment = "[" .. key .. " " .. label .. "]"
    table.insert(parts, segment)
    local key_start = byte_pos + 1
    local key_end = key_start + #key
    table.insert(highlights, { line = 0, col_start = key_start, col_end = key_end, hl_group = key_hl })
    table.insert(highlights, { line = 0, col_start = key_end + 1, col_end = key_end + 1 + #label, hl_group = value_hl })
    byte_pos = byte_pos + #segment
    table.insert(parts, sep)
    byte_pos = byte_pos + #sep
  end

  local line = table.concat(parts)
  -- strip the trailing separator (only when entries were appended — with an
  -- empty mapping the concat is just the prefix and must not be trimmed)
  if #mapping > 0 then
    line = line:sub(1, -#sep - 1)
  end

  return { lines = { line }, highlights = highlights }
end

return M
