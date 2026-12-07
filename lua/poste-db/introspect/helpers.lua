--- Introspection --- shared helpers for DDL/column display formatting.
local util = require("poste-db.util")

local M = {}

local LABEL_WIDTH = 10

function M.build_connection_lines(config)
  local lines = {}
  local fields = {
    { "Dialect", config.dialect },
    { "Host", config.host },
    { "Port", config.port },
    { "Database", config.database },
    { "User", config.user },
    { "Socket", config.path },
  }
  for _, field in ipairs(fields) do
    local label, value = field[1], field[2]
    if value and value ~= "" then
      -- A config value is user data too (a nested table, a number): `%s`
      -- would print a table as `table: 0x…`, and util.one_line also keeps a
      -- newline from splitting the line in two.
      lines[#lines + 1] = string.format("  %s%s  %s",
        string.rep(" ", LABEL_WIDTH - #label), label, util.one_line(value))
    end
  end
  return lines
end

function M.build_database_info_lines(item)
  -- `"items": [null]` reaches here as vim.NIL; indexing it raises.
  if type(item) ~= "table" then return {} end
  local lines = {}
  --- A displayable field: nulls and blanks are absent, everything else is
  --- text. A driver may spell a count or a size as a string, and one may
  --- arrive as a table — neither may reach `%.2f` or a raw `%s`.
  local function shown(val)
    if val == nil or val == vim.NIL then return nil end
    if val == "" then return nil end
    return util.one_line(val)
  end
  local size_mb = util.finite_number(item.size_mb)
  local fields = {
    { "Name", shown(item.name) },
    { "Table Count", shown(item.table_count) },
    { "Total Size", shown(item.total_size)
        or (size_mb and string.format("%.2f MB", size_mb) or nil) },
    { "Encoding", shown(item.encoding) },
    { "Charset", shown(item.charset) },
    { "Collation", shown(item.collation) },
    { "File", shown(item.file) },
  }
  for _, field in ipairs(fields) do
    local label, value = field[1], field[2]
    if value ~= nil and value ~= "" and value ~= vim.NIL then
      lines[#lines + 1] = string.format("  %-12s  %s  ", label, value)
    end
  end
  return lines
end

function M.build_table_lines(items)
  local lines = {}
  for _, item in ipairs(util.list(items)) do
    if type(item) ~= "table" then goto continue end
    -- Entries come straight from the binary's JSON; a null type (some
    -- backends emit one for views) or name must not reach the `..`
    -- operator. Type is checked as a string so vim.NIL fails the guard too.
    local name = type(item.name) == "string" and item.name ~= "" and item.name or "?"
    local suffix = ""
    if type(item.type) == "string" and item.type ~= "" and item.type ~= "BASE TABLE" then
      suffix = "  (" .. item.type .. ")"
    end
    lines[#lines + 1] = "  " .. name .. suffix
    ::continue::
  end
  return lines
end

function M.build_column_info_lines(table_name, col)
  if type(col) ~= "table" then col = {} end
  -- Same convention as `build_table_lines`: a decoded value that is not a
  -- string must not reach `..` (a table/boolean raises, a null userdata
  -- renders as "vim.NIL").
  local table_label = type(table_name) == "string" and table_name ~= "" and table_name or "?"
  local default = "(null)"
  if col.default ~= nil and col.default ~= vim.NIL then
    default = tostring(col.default)
  end
  local lines = {
    "  Table:    " .. table_label,
    -- `col.type or ""` kept a decoded JSON null (vim.NIL is truthy) and the
    -- line rendered "Type: vim.NIL". Guard the one shape that reaches here
    -- from the binary; any other scalar still stringifies as before.
    "  Type:     " .. (util.is_null(col.type) and "" or tostring(col.type)),
    "  Nullable: " .. tostring(col.nullable == true and "YES" or (col.nullable == false and "NO" or "?")),
    "  Default:  " .. default,
  }
  if col.extra and col.extra ~= "" and col.extra ~= vim.NIL then
    lines[#lines + 1] = "  Extra:    " .. tostring(col.extra)
  end
  -- `max_length` is the one field here without a vim.NIL guard, and a JSON
  -- null decodes to vim.NIL (truthy) — the line rendered "Max Len:  vim.NIL"
  if col.max_length and col.max_length ~= vim.NIL then
    lines[#lines + 1] = "  Max Len:  " .. tostring(col.max_length)
  end
  if col.comment and col.comment ~= vim.NIL then
    lines[#lines + 1] = "  Comment:  '" .. tostring(col.comment) .. "'"
  end
  return lines
end

return M
