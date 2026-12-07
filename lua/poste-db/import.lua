local sql_state = require("poste-db.state")

local async = require("poste-db.db_browser.async")

local fmt = require("poste-db.import.format")
local mapping = require("poste-db.import.mapping")
local preview = require("poste-db.import.preview")
local execute = require("poste-db.import.execute")
local notify = require("poste-db.notify")

local M = {}

-- One walk over an expanded table node's column children; the browser's own
-- callers read the same shape through ops_sql.
local get_columns_from_node = require("poste-db.db_browser.ops_sql").get_columns_from_node

--- The directory the connection's env.json / .env are searched from: the
--- source buffer's own directory when there is one, cwd otherwise.
local function get_search_dir(context)
  if context.source_buf and vim.api.nvim_buf_is_valid(context.source_buf) then
    local buf_name = vim.api.nvim_buf_get_name(context.source_buf)
    if buf_name ~= "" then return vim.fn.fnamemodify(buf_name, ":p:h") end
  end
  return vim.fn.getcwd()
end

local function fetch_columns_async(node, context, callback)
  local conn = node.meta and node.meta.connection or sql_state.db_browser.connection
  local dir = get_search_dir(context)

  notify.info("Loading column info for " .. node.name .. "...")

  async.run_introspect(conn, "columns", node.meta and node.meta.schema, node.name,
    node.meta and node.meta.database, function(result)
    -- A null list, a scalar element or a nameless row is not a column: the
    -- readers below index `.name`/`.type` and an unguarded entry raised
    -- mid-import, leaving the browser's import flow without a callback.
    local util = require("poste-db.util")
    local records = util.records(result and result.items)
    local cols = {}
    for _, item in ipairs(records) do
      local name = util.named(item.name)
      if name then
        table.insert(cols, {
          name = name,
          col_type = item.type or "TEXT",
          is_pk = item.pk or false,
          nullable = item.nullable ~= false,
          default = item.default,
          extra = item.extra or "",
        })
      end
    end
    if #cols == 0 then
      notify.error("Failed to load column info for " .. node.name)
      callback(nil)
      return
    end
    callback(cols)
  end, dir)
end

local function get_or_fetch_columns(node, context, callback)
  local cols = get_columns_from_node(node)
  if cols then
    callback(cols)
    return
  end
  fetch_columns_async(node, context, callback)
end

local function build_table_info(node, context)
  local dialect = "postgres"
  if node.meta and node.meta.dialect then
    dialect = node.meta.dialect
  else
    local conn_name = node.meta and node.meta.connection
    for _, root in ipairs(context.root_nodes) do
      if root.name == conn_name then dialect = root.meta and root.meta.dialect or "postgres"; break end
    end
  end
  return {
    name = node.name,
    schema = node.meta and node.meta.schema,
    database = node.meta and node.meta.database,
    connection = node.meta and node.meta.connection,
    dialect = dialect,
  }
end

local function pick_source(callback)
  vim.ui.select({
    "From File...",
    "From Clipboard",
  }, {
    prompt = "Import source:",
  }, function(choice)
    if not choice then
      callback(nil)
      return
    end
    if choice == "From Clipboard" then
      callback("clipboard", nil)
    else
      callback("file", nil)
    end
  end)
end

local function read_source(source_type, path)
  if source_type == "clipboard" then
    local content = vim.fn.getreg("+")
    if not content or content == "" then
      return nil, "Clipboard is empty"
    end
    -- Strip the clipboard's trailing newline, CRLF included: a lone "\r"
    -- left behind reached the delimiter sniffer as content on a line of its
    -- own (and JSON/CSV parsers saw a stray carriage return).
    content = content:gsub("\r\n$", ""):gsub("\n$", "")
    return content, nil
  end

  if not path then
    return nil, "No file selected"
  end

  local f, err = io.open(path, "r")
  if not f then
    return nil, "Cannot open file: " .. tostring(err)
  end
  local content = f:read("*a")
  f:close()

  if not content or content == "" then
    return nil, "File is empty"
  end

  return content, nil
end

local function process_import(content, filepath, table_info, table_cols)
  local format = fmt.detect_format(content, filepath)
  if not format then
    notify.error("Could not detect data format (supported: CSV, TSV, JSON)")
    return
  end

  local source_label = filepath or "clipboard"

  local parsed, err
  if format == "csv" then
    parsed, err = fmt.parse_csv(content)
  elseif format == "tsv" then
    parsed, err = fmt.parse_tsv(content)
  elseif format == "json" then
    parsed, err = fmt.parse_json(content)
  end

  if not parsed then
    notify.error(string.format("Parse error (%s): %s", source_label, err or "unknown"))
    return
  end

  if #parsed.rows == 0 then
    notify.warn("No data rows found in " .. source_label)
    return
  end

  local col_map, unmatched_import, unmatched_table = mapping.build_column_map(parsed.columns, table_cols)

  if #col_map == 0 then
    notify.error("No columns matched between import data and table " .. table_info.name
      .. " (import columns: " .. table.concat(parsed.columns, ", ") .. ")")
    return
  end

  if #unmatched_import > 0 then
    -- The message prints `unmatched_import` as the problem, then used to print
    -- `parsed.columns` under "matched:" — the whole file header again, i.e. the
    -- union of both sets, which reads as "these matched" while the import was
    -- being blocked for exactly those columns.
    local matched = {}
    for _, mc in ipairs(col_map) do
      table.insert(matched, mc.import_name)
    end
    notify.error("Import blocked: file has columns not in table " .. table_info.name
      .. ": " .. table.concat(unmatched_import, ", ")
      .. " (matched: " .. table.concat(matched, ", ") .. ")")
    return
  end

  local valid_rows, bad_rows = mapping.validate_and_type(parsed.rows, col_map)

  preview.show_preview(table_info, #parsed.rows, #valid_rows, bad_rows,
    col_map, unmatched_import, unmatched_table, parsed.columns, parsed.rows, function(action)
    if not action then
      notify.info("Import cancelled")
      return
    end

    local rows_to_import = valid_rows
    if action == "skip" and #bad_rows > 0 then
      -- 'skip' and 'proceed' import the same rows (valid_rows never
      -- contained the rejected ones); 'skip' just confirms it out loud.
      notify.warn(string.format("Skipping %d row(s) with validation errors", #bad_rows))
    end

    -- no callback: execute_import reports success/errors itself
    execute.execute_import(table_info, rows_to_import, col_map, table_cols)
  end)
end

function M.run(table_node, context)
  if table_node.meta and table_node.meta.table_type == "VIEW" then
    notify.warn("Cannot import data into a view")
    return
  end

  local table_info = build_table_info(table_node, context)

  get_or_fetch_columns(table_node, context, function(table_cols)
    if not table_cols or #table_cols == 0 then
      notify.error("Could not determine table columns for " .. table_node.name)
      return
    end

    pick_source(function(source_type, _)
      if not source_type then return end

      if source_type == "file" then
        local ok, finder = pcall(require, "finder")
        if not ok then
          notify.error("beyondlex/finder plugin required for file selection")
          return
        end
        finder.open({
          mode = "both",
          initial_path = (vim.fn.has("mac") == 1 and vim.fn.expand("~/Downloads"))
            or (vim.fn.has("unix") == 1 and vim.fn.expand("~"))
            or vim.fn.expand("~/Desktop"),
          extensions = { "csv", "tsv", "json" },
          on_confirm = function(path)
            if not path then return end
            local content, err = read_source("file", path)
            if not content then
              notify.error("Import error: " .. tostring(err))
              return
            end
            process_import(content, path, table_info, table_cols)
          end,
          on_cancel = function() end,
        })
      else
        local content, err = read_source("clipboard")
        if not content then
          notify.error("Import error: " .. tostring(err))
          return
        end
        process_import(content, nil, table_info, table_cols)
      end
    end)
  end)
end

if _G._TEST then
  M._parse_csv_for_test = fmt.parse_csv
  M._parse_tsv_for_test = fmt.parse_tsv
  M._parse_json_for_test = fmt.parse_json
  M._detect_format_for_test = fmt.detect_format
  M._build_column_map_for_test = mapping.build_column_map
  M._coerce_value_for_test = mapping.coerce_value
  M._validate_and_type_for_test = mapping.validate_and_type
end

return M
