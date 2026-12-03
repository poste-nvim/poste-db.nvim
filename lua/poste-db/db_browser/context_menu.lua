--- Context menu for DB Browser nodes.
--- Single trigger (x) → floating menu with letter-shortcut actions.
--- Dispatches to operations module.
local operations = require("poste-db.db_browser.operations")
local notify = require("poste-db.db_browser.notify")
local float_window = require("poste-db.float_window")

local M = {}

-- Menu items per node type.
-- Each: { letter, label, action, group }
-- group: "query" | "generate" | "modify" | "danger"
local MENU_DEFS = {
  connection = {
    { letter = "r", label = "Refresh All",         action = "refresh",    group = "query" },
    { letter = "e", label = "Edit Connection",     action = "edit_conn",  group = "modify" },
    { letter = "N", label = "Create Database",     action = "create_database", group = "modify" },
  },
  database = {
    { letter = "q", label = "New Query",           action = "new_query",   group = "query" },
    { letter = "r", label = "Refresh",             action = "refresh",     group = "query" },
    { letter = "f", label = "Execute SQL File...", action = "exec_file",   group = "query" },
    { letter = "N", label = "Create Schema",       action = "create_schema", group = "modify" },
    { letter = "t", label = "New Table",           action = "new_table",   group = "modify" },
    { letter = "T", label = "Create Table Template", action = "create_table_template", group = "generate" },
  },
  schema = {
    { letter = "s", label = "Set as Default",      action = "set_default", group = "query" },
    { letter = "r", label = "Refresh",             action = "refresh",     group = "query" },
    { letter = "c", label = "Copy Name",           action = "copy_name",   group = "query" },
    { letter = "t", label = "New Table",           action = "new_table",   group = "modify" },
    { letter = "T", label = "Create Table Template", action = "create_table_template", group = "generate" },
  },
  table = {
    { letter = "s", label = "SELECT * LIMIT 100",  action = "select_star",      group = "query" },
    { letter = "b", label = "Show DDL",            action = "show_ddl",         group = "query" },
    { letter = "i", label = "INSERT template",     action = "insert_template",  group = "generate" },
    { letter = "u", label = "UPDATE template",     action = "update_template",  group = "generate" },
    { letter = "I", label = "Import Data",         action = "import_data",      group = "modify" },
    { letter = "n", label = "New Column",          action = "new_column",       group = "modify" },
    { letter = "r", label = "Rename Table",        action = "rename",           group = "modify" },
    { letter = "d", label = "Drop Table",           action = "drop_table",       group = "danger" },
  },
  view = {
    { letter = "s", label = "SELECT *",            action = "select_star", group = "query" },
    { letter = "D", label = "Show DDL",            action = "show_ddl",    group = "query" },
    { letter = "c", label = "Copy Name",           action = "copy_name",   group = "query" },
  },
  column = {
    { letter = "y", label = "Yank Name",           action = "copy_name",  group = "query" },
    { letter = "r", label = "Rename Column",       action = "rename",     group = "modify" },
    { letter = "m", label = "Modify Column",       action = "modify_col", group = "modify" },
  },
  key_item = {
    { letter = "y", label = "Yank Name",           action = "copy_name",  group = "query" },
  },
  fk_item = {
    { letter = "y", label = "Yank Name",           action = "copy_name",  group = "query" },
  },
  index = {
    { letter = "D", label = "Show DDL",            action = "show_ddl",   group = "query" },
  },
  index_item = {
    { letter = "y", label = "Yank Name",           action = "copy_name",  group = "query" },
  },
}

local GROUP_NAMES = {
  query = "Query",
  generate = "Generate",
  modify = "Modify",
  danger = "Danger",
}

local DANGER_GROUPS = { danger = true }

local ns_floating = vim.api.nvim_create_namespace("poste_db_context_menu")
local ns_menu_hl = vim.api.nvim_create_namespace("poste_db_context_menu_hl")

-- Context menu highlight groups — applied at load and on ColorScheme change
require("poste-db.db_browser.theme").register({
  PosteDbMenuBorder = { fg = 0x7aa2f7, bold = true },
  PosteDbMenuTitle = { fg = 0xe0af68, bold = true },
  PosteDbMenuShortcut = { fg = 0x98c379, bold = true },
})

--- Build display lines for a menu.
--- Returns { lines, item_map } where item_map[i] = { letter, action, node, context }
local function build_menu_lines(node, context)
  local defs = MENU_DEFS[node.node_type]
  if not defs or #defs == 0 then return nil end

  -- display widths throughout: CJK table names are wider than their #len,
  -- and the pad below must cancel the title's DISPLAY width or the top
  -- border draws shorter than the bottom one
  local dw = vim.fn.strdisplaywidth
  local max_label = 0
  for _, item in ipairs(defs) do
    max_label = math.max(max_label, #item.label)
  end
  -- One-line title/label: a name with CR/LF raises inside nvim_buf_set_lines
  -- in float_window.open, taking the whole menu down.
  local node_label = require("poste-db.db_browser.tree").display_name(node.name)
  local width = math.max(dw("  [x] " .. node_label) + 8, dw("  [x] " .. string.rep("X", max_label)) + 4)
  local title = node.node_type:sub(1, 1):upper() .. node.node_type:sub(2) .. ": " .. node_label
  width = math.max(width, dw(title) + 4)
  local title_pad = width - dw(title) - 2

  local lines = {}
  local item_map = {}

  table.insert(lines, "┌ " .. title .. " " .. string.rep("─", title_pad) .. "┐")
  table.insert(lines, "")

  local last_group = nil
  for _, item in ipairs(defs) do
    if item.group ~= last_group then
      if last_group then table.insert(lines, "") end
      local gname = GROUP_NAMES[item.group] or item.group
      table.insert(lines, "  " .. gname)
      last_group = item.group
    end
    local display = "  [" .. item.letter .. "] " .. item.label
    table.insert(lines, display)
    item_map[#lines] = { letter = item.letter, action = item.action, node = node, context = context }
  end

  table.insert(lines, "")
  table.insert(lines, "└" .. string.rep("─", width) .. "┘")

  return lines, item_map, title
end

--- Find item_map entry by letter (exact case).
local function find_by_letter(item_map, letter)
    for _, entry in pairs(item_map) do
        if entry.letter == letter then return entry end
    end
    return nil
end

--- Shortcut keys for a menu's items: each item's own letter, plus a
--- lowercase alias for an uppercase letter — unless that lowercase key is
--- already another item's letter (the table menu has both "i" and "I", and
--- the alias must not clobber "i"'s own binding).
--- @param defs table MENU_DEFS entry (list of { letter, ... })
--- @return table[] list of { key, letter } — key to bind, item letter it runs
local function shortcut_keys(defs)
  local taken = {}
  for _, item in ipairs(defs) do
    taken[item.letter] = true
  end
  local keys = {}
  for _, item in ipairs(defs) do
    keys[#keys + 1] = { key = item.letter, letter = item.letter }
    local lower = item.letter:lower()
    if item.letter ~= lower and not taken[lower] then
      keys[#keys + 1] = { key = lower, letter = item.letter }
    end
  end
  return keys
end

--- Open the context menu for a node.
--- @param node table The node from tree.get_node_at_line
--- @param context table The browser context from make_context()
function M.open(node, context)
  if not node then return end

  local lines, item_map, menu_title = build_menu_lines(node, context)
  if not lines then return end

  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = math.max(width, 24)
  local height = #lines

  local row = vim.fn.winline() - 1
  local col = vim.fn.wincol() + 2
  if row + height > vim.o.lines then
    row = math.max(0, vim.o.lines - height - 2)
  end
  if col + width > vim.o.columns then
    col = math.max(0, vim.o.columns - width - 2)
  end

  local close  -- forward declaration: the WinLeave guard may fire before assignment

  local menu_buf, menu_win = float_window.open({
    relative = "win",
    row = row,
    col = col,
    width = width,
    height = height,
    border = "none",
    lines = lines,
    winhl = "Normal:NormalFloat",
    win_options = { cursorline = true },
    on_winleave = function() close() end,
  })
  if not menu_win then return end

  -- Highlight border lines (top + bottom)
  vim.api.nvim_buf_add_highlight(menu_buf, ns_menu_hl, "PosteDbMenuBorder", 0, 0, -1)
  vim.api.nvim_buf_add_highlight(menu_buf, ns_menu_hl, "PosteDbMenuBorder", #lines - 1, 0, -1)
  -- Highlight title in top border
  local title_start = #("┌ ")  -- byte offset of title after box + space
  vim.api.nvim_buf_add_highlight(menu_buf, ns_menu_hl, "PosteDbMenuTitle", 0, title_start, title_start + #menu_title)

  -- Highlight group labels
  for i, line in ipairs(lines) do
    for gname, label in pairs(GROUP_NAMES) do
      if line == "  " .. label then
        vim.api.nvim_buf_add_highlight(menu_buf, ns_floating,
          DANGER_GROUPS[gname] and "DiagnosticError" or "Comment", i - 1, 0, -1)
        break
      end
    end
  end

  -- Highlight shortcut letters in each menu item
  for i = 1, #lines do
    if item_map[i] then
      local letter = item_map[i].letter
      local byte_offset = vim.fn.strdisplaywidth("  ")  -- 2 spaces = 2 display width, 2 bytes
      local bracket_len = vim.fn.strdisplaywidth("[" .. letter .. "]")
      vim.api.nvim_buf_add_highlight(menu_buf, ns_menu_hl, "PosteDbMenuShortcut", i - 1, byte_offset, byte_offset + bracket_len)
    end
  end

  -- Position cursor on first actionable item
  for i = 1, #lines do
    if item_map[i] then
      vim.api.nvim_win_set_cursor(menu_win, { i, 0 })
      break
    end
  end

  local closed = false

  close = function()
    if closed then return end
    closed = true
    if menu_win and vim.api.nvim_win_is_valid(menu_win) then
      vim.api.nvim_win_close(menu_win, true)
    end
  end

  local function execute_item(map_entry)
    if not map_entry then return end
    local op = operations[map_entry.action]
    if not op then
      notify.warn("Unknown action: " .. tostring(map_entry.action))
      return
    end
    close()
    vim.schedule(function() op(map_entry.node, map_entry.context) end)
  end

  local km_opts = { buffer = menu_buf, noremap = true, silent = true, nowait = true }

  vim.keymap.set("n", "j", function()
    local cursor = vim.api.nvim_win_get_cursor(menu_win)
    local next_line = cursor[1] + 1
    while next_line <= #lines do
      if item_map[next_line] then
        vim.api.nvim_win_set_cursor(menu_win, { next_line, 0 })
        return
      end
      next_line = next_line + 1
    end
  end, km_opts)

  vim.keymap.set("n", "k", function()
    local cursor = vim.api.nvim_win_get_cursor(menu_win)
    local prev_line = cursor[1] - 1
    while prev_line >= 1 do
      if item_map[prev_line] then
        vim.api.nvim_win_set_cursor(menu_win, { prev_line, 0 })
        return
      end
      prev_line = prev_line - 1
    end
  end, km_opts)

  vim.keymap.set("n", "<CR>", function()
    local cursor = vim.api.nvim_win_get_cursor(menu_win)
    execute_item(item_map[cursor[1]])
  end, km_opts)

  vim.keymap.set("n", "q", close, km_opts)
  vim.keymap.set("n", "<Esc>", close, km_opts)

  -- Letter shortcuts: one key per menu item (uppercase letters also answer
  -- their lowercase key where that key is free — the old alias bound the key
  -- but looked the lowercase letter up, which no item ever has)
  for _, s in ipairs(shortcut_keys(MENU_DEFS[node.node_type] or {})) do
    vim.keymap.set("n", s.key, function()
      execute_item(find_by_letter(item_map, s.letter))
    end, km_opts)
  end
end

M._test = { shortcut_keys = shortcut_keys }

return M
