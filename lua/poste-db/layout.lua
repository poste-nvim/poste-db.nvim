--- vendored from poste.nvim@5b3759e lua/poste/layout.lua (family dissolution).
local M = {}

--- No real terminal draws more than this in one line; a width beyond it is
--- a corrupt value (1e999 decodes to math.huge), not a request to allocate.
local MAX_RENDER_WIDTH = 10000

--- A caller-supplied width: finite, non-negative, clamped. `string.rep` with
--- math.huge died with "not enough memory".
local function sane_width(n, default)
  n = tonumber(n) or default
  if n ~= n or n < 0 then return default end
  return math.min(math.floor(n), MAX_RENDER_WIDTH)
end

--- Display text of a field that may be a decoded null or scalar.
local function display_text(v)
  if v == nil or v == vim.NIL then return "" end
  if type(v) == "string" then return v end
  return tostring(v)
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
  return pad(display_text(text), sane_width(width, 0))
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
  local text = display_text(opts.text)
  local cw = sane_width(opts.container_width, 60)
  local pad_left = sane_width(opts.padding and opts.padding.left, 0)
  local pad_right = sane_width(opts.padding and opts.padding.right, 0)
  local ellipsis = opts.ellipsis or "..."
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
  opts = opts or {}
  local width = sane_width(opts.width, 60)
  local left_dw = vim.fn.strdisplaywidth(display_text(left))
  local right_dw = vim.fn.strdisplaywidth(display_text(right))
  local gap = math.max(0, width - left_dw - right_dw)
  return { display_text(left) .. string.rep(" ", gap) .. display_text(right) }
end

--- Multi-column layout. Each column has a title and items.
--- Columns are equally sized; the last column absorbs rounding.
---@param cols table[] { title: string, items: string[] }[]
---@param opts? { width?: number, title_hl?: string }
---@return { lines: string[], highlights: table[] }
function M.columns(cols, opts)
  opts = opts or {}
  local width = opts.width or 60
  local n = #cols
  if n == 0 then return { lines = {}, highlights = {} } end

  local col_width = math.floor(width / n)
  local last_col_width = width - col_width * (n - 1)

  local max_rows = 0
  for _, col in ipairs(cols) do
    local nrows = #(col.items or {})
    if col.title then nrows = nrows + 1 end
    max_rows = math.max(max_rows, nrows)
  end

  local lines = {}
  local highlights = {}
  local title_hl = opts.title_hl or "Title"

  for i = 1, max_rows do
    local parts = {}
    for j, col in ipairs(cols) do
      local cw = j == n and last_col_width or col_width
      local item
      local is_title = false
      if i == 1 and col.title then
        item = col.title
        is_title = true
      elseif col.title then
        item = (col.items or {})[i - 1] or ""
      else
        item = (col.items or {})[i] or ""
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
  opts = opts or {}
  -- `bar_width` comes from callers that may pass a decoded number (a hand-
  -- built tab or a corrupt config): 1e999 makes string.rep allocate until
  -- "table overflow". A width is at most the screen, so clamp the same way
  -- the fill math already clamps the percentage.
  local bar_width = tonumber(opts.bar_width) or 20
  if bar_width ~= bar_width or bar_width < 0 then bar_width = 20 end
  bar_width = math.min(bar_width, 1000)
  current = tonumber(current) or 0
  total = tonumber(total) or 0
  if current ~= current then current = 0 end
  if total ~= total then total = 0 end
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
  opts = opts or {}
  local width = opts.width or 60
  local char = opts.char or "─"
  return { string.rep(char, width) }
end

--- Section title with highlight.
---@param opts table
---  - text: string
---  - indent: number? (default 2)
---  - hl: string? (default "PosteCoreLayoutSectionTitle", highlight group name)
---@return { lines: string[], highlights: table[] }
function M.section_title(opts)
  opts = opts or {}
  local text = opts.text or ""
  local indent = opts.indent or 2
  local hl = opts.hl or "PosteCoreLayoutSectionTitle"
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
  opts = opts or {}
  local text = opts.text or ""
  local max_width = opts.max_width or 60
  local indent = opts.indent or 4
  local auto_wrap = opts.auto_wrap ~= false
  local hl = opts.hl or "PosteCoreLayoutParagraph"
  local prefix = string.rep(" ", indent)
  local max_line = max_width - indent

  local lines = {}
  local highlights = {}
  local texts = type(text) == "table" and text or { text }

  for _, t in ipairs(texts) do
    local raw = tostring(t)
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
  opts = opts or {}
  local mapping = opts.mapping or {}
  local key_hl = opts.key_hl or "PosteCoreLayoutKey"
  local value_hl = opts.value_hl or "PosteCoreLayoutValue"
  local indent = opts.indent or 4
  local sep = opts.sep or "  "
  local prefix = string.rep(" ", indent)

  local parts = { prefix }
  local highlights = {}
  local byte_pos = #prefix

  for _, entry in ipairs(mapping) do
    local key = entry.key or ""
    local label = entry.label or ""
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
