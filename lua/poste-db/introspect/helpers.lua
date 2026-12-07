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
      lines[#lines + 1] = string.format("  %s%s  %s", string.rep(" ", LABEL_WIDTH - #label), label, value)
    end
  end
  return lines
end

function M.build_database_info_lines(item)
  -- `"items": [null]` reaches here as vim.NIL; indexing it raises.
  if type(item) ~= "table" then return {} end
  local lines = {}
  local function v(val)
    if val == vim.NIL then return nil end
    return val
  end
  local fields = {
    { "Name", v(item.name) },
    { "Table Count", v(item.table_count) },
    { "Total Size", v(item.total_size) or (v(item.size_mb) and string.format("%.2f MB", v(item.size_mb)) or nil) },
    { "Encoding", v(item.encoding) },
    { "Charset", v(item.charset) },
    { "Collation", v(item.collation) },
    { "File", v(item.file) },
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
