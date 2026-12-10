--- SQL Dataset Export — CSV, TSV, JSON, Markdown, SQL INSERT.
--- Two-step interactive: format → destination (file or clipboard).
--- File exports copy the absolute path to system clipboard.
--- Path memory persisted in stdpath("cache")/poste_export_config.

local D = require("poste-db.dataset")
local config = require("poste-db.config")
local sql_format = require("poste-db.format")
local ident = require("poste-db.ident")
local util = require("poste-db.util")
local notify = require("poste-db.notify")

local M = {}

local FORMATS = {
  { value = "csv",  label = "CSV",           ext = ".csv",  desc = "Comma-separated values" },
  { value = "tsv",  label = "TSV",           ext = ".tsv",  desc = "Tab-separated values" },
  { value = "json", label = "JSON",          ext = ".json", desc = "Array of objects (pretty-printed)" },
  { value = "md",   label = "Markdown",      ext = ".md",   desc = "Pipe table" },
  { value = "sql",  label = "SQL INSERT",    ext = ".sql",  desc = "INSERT statements" },
}

-------------------------------------------------------------------------------
-- Path persistence
-------------------------------------------------------------------------------

local function get_cache_file()
  return vim.fn.stdpath("cache") .. "/poste_export_config"
end

local function load_export_config()
  local f = io.open(get_cache_file(), "r")
  if f then
    local content = f:read("*a")
    f:close()
    local ok, cfg = pcall(vim.json.decode, content)
    if ok and type(cfg) == "table" then
      return cfg
    end
  end
  return { last_dir = nil }
end

local function save_export_config(cfg)
  local f = io.open(get_cache_file(), "w")
  if f then
    f:write(vim.json.encode(cfg))
    f:close()
  end
end

-------------------------------------------------------------------------------
-- Default path resolution
-------------------------------------------------------------------------------

local function get_default_dir()
  if config.config.export_path then
    return config.config.export_path
  end
  local cfg = load_export_config()
  if cfg.last_dir then
    return cfg.last_dir
  end
  if vim.fn.has("mac") == 1 then
    return vim.fn.expand("~/Downloads")
  elseif vim.fn.has("unix") == 1 then
    return vim.fn.expand("~")
  else
    return vim.fn.expand("~/Desktop")
  end
end

local function generate_filename(info, ext)
  -- Same gate as get_current_data: a non-string table_name (hand-built info,
  -- a future caller) falls back to `export` instead of reaching `:gsub` on a
  -- number or a table.
  local raw = (type(info) == "table") and info.table_name or nil
  local base = (type(raw) == "string" and raw ~= "") and raw or "export"
  -- A layout.table_name can be schema-qualified ("main.users"); the raw dot
  -- is fine in a filename but a path separator would silently relocate the
  -- export into a subdirectory.
  base = base:gsub("[/\\:%s]", "_")
  if base == "" then base = "export" end
  local ts = os.date("%Y%m%d_%H%M%S")
  return base .. "_" .. ts .. ext
end

-------------------------------------------------------------------------------
-- Dataset access
-------------------------------------------------------------------------------

--- Normalize a field that may arrive as JSON null (`vim.NIL`). Strings pass;
--- other scalars render as text; anything else (a hand-built tab's table-typed
--- meta, the tests' future callers) counts as absent so the `or` fallback chain
--- gets its turn — `generate_filename` runs `:gsub` on `table_name`, and a
--- number must degrade the export's naming, not kill it.
local function str(v)
  if v == nil or v == vim.NIL then return nil end
  if type(v) == "string" then return v end
  if type(v) == "number" or type(v) == "boolean" then return tostring(v) end
  return nil
end

--- A cell for the text formats (csv/tsv/md). A JSON/JSONB cell arrives as a
--- Lua table, and `tostring` on it is a garbage address — the same class the
--- renderer (cell_to_string) and the cell yank (nav_cell.clipboard_text)
--- already handle by compact-encoding. Export follows them so a pasted or
--- re-imported column is the JSON the column holds.
local function export_val(v)
  if v == nil or v == vim.NIL then return "" end
  if type(v) == "table" then
    return sql_format.encode_cell_table(v)
  end
  -- Integral doubles in full decimal form, not tostring's %.14g: the CSV/TSV
  -- cell for an id 123456789012345 used to re-import as 123456789012340.
  -- %.0f is exact for EVERY integral double (2^53 exported as
  -- 9.007199254741e+15 = …000, off by 8, under the old <2^53 cap) — the same
  -- rule ident.quote_literal follows.
  local exact = util.exact_integer_text(v)
  if exact then return exact end
  if type(v) == "number" and math.abs(v) > util.MAX_SAFE_INTEGER then
    return string.format("%.6g", v)
  end
  return tostring(v)
end

--- Normalize a decoded column list: a null/non-array list reads as empty and
--- each entry as a table (a `"columns": [null]` element used to be indexed
--- for `.name` and killed the export).
local function normalize_columns(columns)
  local out = {}
  for _, c in ipairs(util.list(columns)) do
    out[#out + 1] = util.result_entry(c)
  end
  return out
end

--- Normalize a decoded row list: a non-table row (`[null]`, `[42]`) reads as
--- no cells rather than being indexed.
local function normalize_rows(rows)
  local out = {}
  for _, r in ipairs(util.list(rows)) do
    out[#out + 1] = util.result_entry(r)
  end
  return out
end

--- The result set to export plus the identity the formatters need.
---
--- `info` cannot be read off `results[1]`: the runner puts `table_name` and
--- `dialect` on the response body (sql_runner/response.lua) and the table name
--- again on the tab meta, while `results[1]` is the bare column/row payload.
--- Reading it off the result left every SQL export writing
--- `INSERT INTO "export"` with postgres quoting, whatever the source table or
--- dialect was.
--- @return table|nil result  results[1] (columns + rows)
--- @return table|nil info    { table_name, schema, dialect }
local function get_current_data()
  local tab = D.T()
  if not tab or not tab.data then
    notify.warn("No dataset to export")
    return nil
  end
  local body = tab.data
  if body.type ~= "resultset" then
    notify.warn("Only resultset data can be exported")
    return nil
  end
  local results = util.list(body.results)
  if #results == 0 then
    notify.warn("No result rows to export")
    return nil
  end
  local layout = tab.layout or {}
  local meta = tab.meta or {}
  return results[1], {
    table_name = str(body.table_name) or str(meta.table_name) or str(layout.table_name),
    schema = str(layout.schema),
    dialect = str(body.dialect) or str(layout.dialect) or "postgres",
  }
end

-------------------------------------------------------------------------------
-- Formatters
-------------------------------------------------------------------------------

--- Per-format cell escapers. Every formatter pushes BOTH its header names and
--- its values through `export_val` + one of these, so a name and a value that
--- break the same format get the same treatment — the markdown table used to
--- escape `|` in values but not in the header, while `a|b` is a perfectly
--- legal column name and silently added a column to every row below it.
local function csv_cell(s)
  -- \r must quote too: a bare CR inside a field breaks the record
  -- structure just like a bare \n does.
  if s:find('["\r\n,]') then
    return '"' .. s:gsub('"', '""') .. '"'
  end
  return s
end

--- Flatten the bytes that end a TSV record into spaces: TSV has no quoting
--- escape, so a value that carries one is data loss either way and a space
--- at least keeps the row rectangular.
local function tsv_cell(s)
  return (s:gsub("[\t\r\n]", " "))
end

--- A pipe-table cell: a raw newline splits the row (and every row below it
--- stops being a row), and an unescaped `|` adds a column. GitHub-flavoured
--- markdown renders <br>, which keeps one row per line while keeping the
--- content readable.
local function md_cell(s)
  -- Backslashes first: GFM reads `\\` as a literal backslash, so a value
  -- ending in `\` before a pipe (`a\|b`) left the pipe UNESCAPED after the
  -- pipe-only escape and split the cell. Doubling is render-neutral for
  -- every other backslash run.
  return (s:gsub("[\r\n]+", "<br>"):gsub("\\", "\\\\"):gsub("|", "\\|"))
end

--- The header-plus-rows shape CSV and TSV share. Each formatter keeps its own
--- cell escaping; only the walk is common, so a row width or header change
--- cannot drift between the two.
local function render_delimited(data_result, cell, sep)
  local cols = normalize_columns(data_result.columns)
  local rows = normalize_rows(data_result.rows)
  local lines = {}
  local header = {}
  for _, col in ipairs(cols) do
    table.insert(header, cell(export_val(col.name)))
  end
  table.insert(lines, table.concat(header, sep))
  for _, row in ipairs(rows) do
    local vals = {}
    for i = 1, #cols do
      table.insert(vals, cell(export_val(row[i])))
    end
    table.insert(lines, table.concat(vals, sep))
  end
  return table.concat(lines, "\n")
end

local function format_csv(data_result)
  return render_delimited(data_result, csv_cell, ",")
end

local function format_tsv(data_result)
  return render_delimited(data_result, tsv_cell, "\t")
end

local function format_json(data_result)
  local cols = normalize_columns(data_result.columns)
  local rows = normalize_rows(data_result.rows)
  -- Duplicate result columns (`SELECT a.id, b.id FROM a JOIN b`) cannot be
  -- separate JSON object keys. The old last-write-wins silently dropped every
  -- earlier twin's values; suffixing keeps them (`id`, `id_2`). A result that
  -- already carries an explicit `id_2` can still collide with the synthesized
  -- name — accepted, the same trade most exporters make.
  local seen, keys = {}, {}
  for _, col in ipairs(cols) do
    -- A JSON null column name decodes to the truthy vim.NIL userdata, and a
    -- bare tostring would name the key "vim.NIL" (and collide two such
    -- columns into one). The real binary never sends null names; the empty
    -- string keeps a hand-built response exportable.
    local key = (col.name == nil or col.name == vim.NIL) and "" or tostring(col.name)
    if seen[key] then
      seen[key] = seen[key] + 1
      key = key .. "_" .. seen[key]
    else
      seen[key] = 1
    end
    keys[#keys + 1] = key
  end
  local objects = {}
  for _, row in ipairs(rows) do
    local obj = {}
    for i, key in ipairs(keys) do
      -- A short row is a real shape (`"rows": [[1]]` under two columns): the
      -- missing cell is absent, not "this object has no such key". CSV/TSV
      -- and INSERT keep the cell slot, so JSON emits an explicit null instead
      -- of silently dropping the field from every later consumer.
      local cell = row[i]
      if cell == nil then cell = vim.NIL end
      obj[key] = cell
    end
    table.insert(objects, obj)
  end
  return util.json_encode_safe(objects) or "[]"
end

local function format_markdown(data_result)
  local cols = normalize_columns(data_result.columns)
  local rows = normalize_rows(data_result.rows)
  local lines = {}
  local header_parts = {}
  local sep_parts = {}
  for _, col in ipairs(cols) do
    table.insert(header_parts, md_cell(export_val(col.name)))
    table.insert(sep_parts, "---")
  end
  local function md_line(cells)
    return "| " .. table.concat(cells, " | ") .. " |"
  end
  table.insert(lines, md_line(header_parts))
  table.insert(lines, md_line(sep_parts))
  for _, row in ipairs(rows) do
    local vals = {}
    for i = 1, #cols do
      table.insert(vals, md_cell(export_val(row[i])))
    end
    table.insert(lines, md_line(vals))
  end
  return table.concat(lines, "\n")
end

local function sql_escape_val(v, dialect)
  -- JSON/JSONB cell: the INSERT must carry the JSON the column holds, not
  -- `tostring`'s table address. Everything else — NULL, booleans, exact
  -- integral doubles, quote doubling, the per-dialect backslash rule, the
  -- postgres E'' control-byte form — is ident.quote_literal's one rule,
  -- shared with DML generation (this function used to be a drifting fork).
  if type(v) == "table" then v = sql_format.encode_cell_table(v) end
  return ident.quote_literal(v, dialect)
end

local function format_sql_insert(data_result, info)
  local cols = normalize_columns(data_result.columns)
  local rows = normalize_rows(data_result.rows)
  -- `str`, not `or`: a JSON-null field is truthy and used to survive as the
  -- table/schema/dialect, so the statement read `INSERT INTO  (...)` — a
  -- silent no-op export. `get_current_data` normalizes already; this keeps a
  -- direct formatter call (tests, future callers) on the same rule.
  local table_name = str(info and info.table_name) or "export"
  local schema = str(info and info.schema) or ""
  local dialect = str(info and info.dialect) or "postgres"
  local qualified = schema ~= "" and ident.quote_qualified(schema, table_name, dialect) or ident.quote(table_name, dialect)
  local col_names = {}
  local unnamed
  for i, col in ipairs(cols) do
    if not util.named(col.name) then
      unnamed = unnamed or i
    end
  end
  -- A column with no name cannot appear in an INSERT list: quoting nil gave
  -- `INSERT INTO "t" (, "b")`, which the export reported as written and a
  -- later run could only reject. JSON/markdown/csv have an empty-cell
  -- representation; SQL does not, so refuse instead of emitting broken SQL.
  if unnamed then
    error("column " .. unnamed .. " has no name in the result", 0)
  end
  for _, col in ipairs(cols) do
    table.insert(col_names, ident.quote(col.name, dialect))
  end
  local col_names_str = table.concat(col_names, ", ")
  local lines = {}
  for _, row in ipairs(rows) do
    local vals = {}
    for i = 1, #cols do
      table.insert(vals, sql_escape_val(row[i], dialect))
    end
    table.insert(lines, string.format("INSERT INTO %s (%s) VALUES (%s);",
      qualified, col_names_str, table.concat(vals, ", ")))
  end
  return table.concat(lines, "\n")
end

-------------------------------------------------------------------------------
-- Dispatch
-------------------------------------------------------------------------------

local FORMATTERS = {
  csv = format_csv,
  tsv = format_tsv,
  json = format_json,
  md   = format_markdown,
  sql  = format_sql_insert,
}

-------------------------------------------------------------------------------
-- Export actions
-------------------------------------------------------------------------------

local function export_to_file(data_result, info, format_value, path)
  local fn = FORMATTERS[format_value]
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir and dir ~= "" then
    -- mkdir raises E739 (read-only fs, permission, a file squatting on the
    -- path); unwrapped it killed the export with a raw Vim error instead of
    -- the notify every other failure here speaks
    local ok_dir, dir_err = pcall(vim.fn.mkdir, dir, "p")
    if not ok_dir then
      notify.error("Cannot create directory " .. dir .. ": " .. tostring(dir_err))
      return
    end
  end
  local ok, text = pcall(fn, data_result, info)
  if not ok then
    notify.error("Export failed: " .. tostring(text))
    return
  end
  local tmp = path .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then
    notify.error("Cannot write to " .. path)
    return
  end
  -- Check both halves: a full disk or a revoked directory must not end in the
  -- success notify below with the data sitting in a stale .tmp beside it.
  local ok_write, write_err = pcall(function() f:write(text) end)
  f:close()
  if not ok_write then
    os.remove(tmp)
    notify.error("Export failed while writing: " .. tostring(write_err))
    return
  end
  local renamed = os.rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    notify.error("Export failed: could not move the file into place at " .. path)
    return
  end
  local abs_path = vim.fn.fnamemodify(path, ":p")
  vim.fn.setreg("+", abs_path)
  vim.fn.setreg('"', abs_path)
  -- tonumber, not `or`: a decoded null row_count is the truthy vim.NIL and
  -- string.format("%d", ...) would raise — after the file was already written.
  local row_count = tonumber(data_result.row_count) or #util.list(data_result.rows)
  notify.info(string.format("Exported %d rows to %s (path in clipboard)", row_count, abs_path))
end

local function export_to_clipboard(data_result, info, format_value)
  local fn = FORMATTERS[format_value]
  local ok, text = pcall(fn, data_result, info)
  if not ok then
    notify.error("Export failed: " .. tostring(text))
    return
  end
  vim.fn.setreg("+", text)
  vim.fn.setreg('"', text)
  -- tonumber, not `or`: a decoded null row_count is the truthy vim.NIL and
  -- string.format("%d", ...) would raise — after the file was already written.
  local row_count = tonumber(data_result.row_count) or #util.list(data_result.rows)
  local fmt_label = ""
  for _, f in ipairs(FORMATS) do
    if f.value == format_value then
      fmt_label = f.label
      break
    end
  end
  notify.info(string.format("Copied %d rows as %s to clipboard", row_count, fmt_label))
end

-------------------------------------------------------------------------------
-- Interactive flow
-- Functions are stored in P{} to avoid LuaJIT closure capture limits:
-- nested callbacks can only access upvalues of their direct parent, not
-- module-level locals. P is a module-level local accessible by all.
-------------------------------------------------------------------------------

local P = {}

local function save_default_dir(dir)
  local cfg = load_export_config()
  cfg.last_dir = dir
  save_export_config(cfg)
  notify.info("Default export directory saved: " .. dir)
end

function P.format_picker(on_format)
  vim.ui.select(FORMATS, {
    prompt = "Select export format",
    format_item = function(f) return f.label .. "  " .. f.desc end,
  }, function(choice)
    if choice then on_format(choice.value) end
  end)
end

function P.browse_path(format_value)
  local data_result, info = get_current_data()
  if not data_result then return end
  local ext = ""
  for _, f in ipairs(FORMATS) do
    if f.value == format_value then ext = f.ext; break end
  end
  local filename = generate_filename(info, ext)
  local initial_dir = get_default_dir()

  local ok, finder = pcall(require, "finder")
  if not ok then
    notify.error("beyondlex/finder required for Browse. Add { \"beyondlex/finder\" } to your plugin specs.")
    return
  end

  finder.open({
    mode = "dir",
    initial_path = initial_dir,
    on_confirm = function(path)
      local full_path = path .. "/" .. filename
      export_to_file(data_result, info, format_value, full_path)
      save_default_dir(path)
    end,
    on_cancel = function()
      P.destination_picker(format_value)
    end,
  })
end

function P.destination_picker(format_value)
  local data_result, info = get_current_data()
  if not data_result then return end
  local dir = get_default_dir()
  local ext = ""
  for _, f in ipairs(FORMATS) do
    if f.value == format_value then
      ext = f.ext
      break
    end
  end
  local filename = generate_filename(info, ext)
  local default_path = dir .. "/" .. filename
  local destinations = {
    { value = "quick",  label = "→ " .. dir,          desc = "Quick save to default dir" },
    { value = "browse", label = "Browse...",           desc = "Pick directory (Go to Folder)" },
    { value = "clip",   label = "Clipboard",           desc = "Copy to system clipboard" },
  }
  vim.ui.select(destinations, {
    prompt = "Export " .. format_value:upper() .. " to...",
    format_item = function(d) return d.label end,
  }, function(choice)
    if not choice then
      P.format_picker(function(fmt) P.destination_picker(fmt) end)
      return
    end
    if choice.value == "clip" then
      export_to_clipboard(data_result, info, format_value)
    elseif choice.value == "browse" then
      P.browse_path(format_value)
    else
      export_to_file(data_result, info, format_value, default_path)
    end
  end)
end

-------------------------------------------------------------------------------
-- Public API
-------------------------------------------------------------------------------

--- Main entry: :PosteDbExport [format] [destination] [path]
--- format: csv|tsv|json|md|sql (optional, prompts if omitted)
--- destination: file|clipboard (optional, prompts if omitted)
--- path: file path (only if destination=file, prompts if omitted)
function M.run(format_value, destination, path)
  -- An unknown format used to surface as "Export failed: attempt to call a
  -- nil value" from the formatter dispatch — say what is legal instead.
  if format_value and not FORMATTERS[format_value] then
    notify.error("Unknown export format '" .. tostring(format_value)
      .. "' (csv|tsv|json|md|sql)")
    return
  end

  if format_value and destination == "clipboard" then
    local data_result, info = get_current_data()
    if data_result then
      export_to_clipboard(data_result, info, format_value)
    end
    return
  end

  if format_value and destination == "file" then
    -- documented as `:PosteDbExport [format] file [path]` — the path argument
    -- used to be accepted and silently ignored (interactive picker instead)
    local data_result, info = get_current_data()
    if not data_result then return end
    if path and path ~= "" then
      export_to_file(data_result, info, format_value, vim.fn.expand(path))
    else
      -- path omitted: prompt via the directory browser (generated filename)
      P.browse_path(format_value)
    end
    return
  end

  if format_value then
    P.destination_picker(format_value)
    return
  end

  P.format_picker(function(fmt)
    P.destination_picker(fmt)
  end)
end

--- Command completion helper.
--- Which argument the cursor sits on is decided the way vim delivers the two
--- arguments: ArgLead is the prefix of the word UNDER the cursor, and a
--- trailing space in CmdLine means the cursor starts a fresh empty argument.
--- words[1] is the command name itself, so the 1-based argument number is
--- words - 1 (0 = no argument started yet).
--- The old arithmetic counted the command name as argument #1: mid-word on
--- the format slot (`:PosteDbExport cs<Tab>`) answered with the DESTINATION
--- list — an empty match for "cs", or `clipboard` completed into the format
--- slot, which then failed as "Unknown export format 'clipboard'" — and Tab
--- after a terminated format (`:PosteDbExport csv <Tab>`) fell through to
--- filename completion instead of offering destinations.
function M.complete(ArgLead, CmdLine)
  -- prefix match on plain text: f:find(ArgLead) treats the arg as a Lua
  -- pattern, so a magic `%`/`-` on the command line errors the completion.
  local function starts_with(list, lead)
    local out = {}
    for _, item in ipairs(list) do
      if item:sub(1, #lead) == lead then out[#out + 1] = item end
    end
    return out
  end
  local trailing = CmdLine:match("%s$") ~= nil
  local words = 0
  for _ in CmdLine:gmatch("%S+") do
    words = words + 1
  end
  local arg = words - 1 + (trailing and 1 or 0)
  if arg <= 1 then
    return starts_with({ "csv", "tsv", "json", "md", "sql" }, ArgLead)
  end
  if arg == 2 then
    return starts_with({ "clipboard", "file" }, ArgLead)
  end
  return vim.fn.getcompletion(ArgLead, "file")
end

M._test = {
  get_current_data = get_current_data,
  format_csv = format_csv,
  format_tsv = format_tsv,
  format_json = format_json,
  format_markdown = format_markdown,
  format_sql_insert = format_sql_insert,
  sql_escape_val = sql_escape_val,
  csv_cell = csv_cell,
  generate_filename = generate_filename,
}

return M
