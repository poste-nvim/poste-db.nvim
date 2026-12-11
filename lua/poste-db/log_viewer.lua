--- SQL Execution Log Viewer
--- Reads sql_log.jsonl, renders entries in a buffer with expand/collapse.
local M = {}

local const = require("poste-db.constants")
local syntax = require("poste-db.syntax")
local float_window = require("poste-db.float_window")
local util = require("poste-db.util")
local width = require("poste-db.width")
local notify = require("poste-db.notify")
local ns = vim.api.nvim_create_namespace("poste_db_log")
local buf = nil
local win = nil
local entries = {}
local expanded = {}
local filter_text = ""
local filter_lower = ""
-- Per-entry text geometry, keyed by entry index. `build_lines`, the highlight
-- pass and `_get_entry_at_line` all need the same counts; without the memo a
-- cursor move re-split every expanded entry's SQL above the cursor.
-- Invalidated wherever `entries` is replaced.
local geom_cache = {}

--- The journal's location, from the module that writes it — the viewer must
--- read the same file the writer was pointed at (a spec's `set_log_path`
--- included), not a second copy of the path string.
local function get_log_path()
  return require("poste-db.sql_log").path()
end

--- Fields the viewer reads as strings, coerced at the load seam. The journal
--- lives in the user's data dir, so one hand-edited or corrupt line (a numeric
--- `ts`, an object `error`) used to take the whole viewer down: format_time
--- indexed a number, filter_matches indexed a non-string field, count of an
--- object `error` raised on concat. Numbers and booleans coerce; tables and
--- userdata are unreadable as any of these fields and are treated as absent.
local STRING_FIELDS = { "ts", "source", "sql", "connection", "database",
  "status", "error", "table", "table_name" }

--- Normalize one decoded journal entry; returns nil when the line was not an
--- object at all (a bare `42` in the jsonl used to crash the ts sort).
local function normalize_entry(entry)
  if type(entry) ~= "table" then return nil end
  for _, f in ipairs(STRING_FIELDS) do
    local v = entry[f]
    if v ~= nil and type(v) ~= "string" then
      if type(v) == "number" or type(v) == "boolean" then
        entry[f] = tostring(v)
      else
        entry[f] = nil
      end
    end
  end
  -- summary_parts interpolates it with %5s; a non-number reads as noise
  if entry.elapsed_ms ~= nil and type(entry.elapsed_ms) ~= "number" then
    entry.elapsed_ms = nil
  end
  -- edit_summary gets INDEXED (edit_summary_line reads s.updates/…): a
  -- hand-edited journal line with a number or boolean there raised on
  -- expand. Keep it only as a table — strings survived only by accident of
  -- the string metatable.
  if entry.edit_summary ~= nil and type(entry.edit_summary) ~= "table" then
    entry.edit_summary = nil
  end
  return entry
end

local function load_entries()
  local path = get_log_path()
  local file = io.open(path, "r")
  if not file then return {} end
  local result = {}
  for line in file:lines() do
    if line ~= "" then
      local ok, entry = pcall(vim.json.decode, line)
      if ok then
        entry = normalize_entry(entry)
        if entry then table.insert(result, entry) end
      end
    end
  end
  file:close()
  table.sort(result, function(a, b) return (a.ts or "") > (b.ts or "") end)
  -- Cap at the shared log limit.
  if #result > const.LOG_MAX_ENTRIES then
    local capped = {}
    for i = 1, const.LOG_MAX_ENTRIES do capped[i] = result[i] end
    result = capped
  end
  return result
end

local function filter_matches(entry)
  if filter_text == "" then return true end
  -- `entry.x or ""` keeps a JSON-null (truthy vim.NIL) and `:lower()` then
  -- indexes a userdata. Normalized journal rows never carry one, but a
  -- hand-built entry (the same shape the `_test` seam accepts) may.
  local function hit(v)
    local s = util.named(v)
    return s ~= nil and s:lower():find(filter_lower, 1, true) ~= nil
  end
  if hit(entry.table) or hit(entry.connection) or hit(entry.status)
      or hit(entry.database) or hit(entry.source) or hit(entry.sql) then
    return true
  end
  -- The error text is the one field an expanded entry shows that the filter
  -- skipped: the highlight pass already marks matches on error detail lines,
  -- so searching for the reason ("Timeout", "does not exist") filtering the
  -- list down to nothing read the filter as broken rather than as scoped.
  if hit(entry.error) then return true end
  return false
end
M._filter_matches = filter_matches

--- source field → summary-column tag. The log is the journal of every SQL
--- request (manual runs, run-file, AI, EXPLAIN, commits, imports, browser
--- queries, schema introspection, connection probes), so each surface gets a
--- short tag for the summary row.
local SOURCE_TAGS = {
  manual_exec = "exec",
  run_file = "file",
  ai_chat = "ai",
  dataset_commit = "commit",
  import = "import",
  explain = "explain",
  browser = "browser",
  introspect = "schema",
  connection = "conn",
}

local function source_tag(entry)
  return SOURCE_TAGS[entry.source or ""] or tostring(entry.source or "exec")
end
M._source_tag = source_tag

local function format_time(ts)
  if type(ts) ~= "string" then return "??-?? ??:??:??" end
  local _, month, day, hms = ts:match("(%d+)-(%d+)-(%d+)T(%d+:%d+:%d+)")
  if month and day and hms then
    return string.format("%s-%s %s", month, day, hms)
  end
  local t = ts:match("T(%d+:%d+:%d+)")
  if t then return t end
  t = ts:match("T(%d+:%d+)")
  return t or ts
end
M._format_time = format_time

local function preview_sql(sql, max_len)
  -- `not sql` does not catch a decoded null: vim.NIL is truthy and its
  -- `:match` raises. A filtered-out or malformed entry reaches here too.
  sql = util.named(sql)
  if not sql then return "" end
  local first_line = sql:match("^(.-)\n")
  if first_line then
    first_line = (first_line:gsub("%s+$", ""))
    if width.display_width(first_line) <= max_len - 1 then
      return first_line .. "…"
    end
  end
  return util.ellipsize(sql, max_len)
end
M._preview_sql = preview_sql

local function clean_sql(sql)
  if not sql then return "" end
  local lines = {}
  for line in util.each_line(sql) do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed and not const.is_directive_comment(trimmed) and trimmed ~= const.SECTION_MARKER then
      table.insert(lines, trimmed)
    end
  end
  local result = table.concat(lines, "\n")
  return result:match("^%s*(.-)%s*$") or ""
end
M._clean_sql = clean_sql

local function guess_table(sql)
  sql = util.named(sql)
  if not sql then return nil end
  local patterns = {
    "[Jj][Oo][Ii][Nn]%s+([%w_]+)",
    "[Ff][Rr][Oo][Mm]%s+([%w_]+%.?([%w_]+))",
    "[Uu][Pp][Dd][Aa][Tt][Ee]%s+([%w_]+)",
    "[Ii][Nn][Tt][Oo]%s+([%w_]+)",
    "[Dd][Ee][Ll][Ee][Tt][Ee]%s+[Ff][Rr][Oo][Mm]%s+([%w_]+)",
    "[Ii][Nn][Ss][Ee][Rr][Tt]%s+[Ii][Nn][Tt][Oo]%s+([%w_]+)",
  }
  for _, pat in ipairs(patterns) do
    local t = sql:match(pat)
    if t then
      local _, after_dot = t:match("([%w_]+)%.([%w_]+)")
      return after_dot or t
    end
  end
  return nil
end
M._guess_table = guess_table

local function entry_table(entry)
  -- A number is displayable text (`table = 7` from a hand-built row); a
  -- decoded null is not. `util.named` would drop the number too.
  local function shown(v)
    if type(v) == "string" then return v ~= "" and v or nil end
    if type(v) == "number" or type(v) == "boolean" then return tostring(v) end
    return nil
  end
  local table_name = shown(entry.table) or shown(entry.table_name)
  if table_name then return table_name end
  return guess_table(entry.sql)
end
M._entry_table = entry_table

--- SQL/error line counts for one entry. `build_lines`, `count_detail_lines`
--- and the highlight pass all need them; computing them once per entry keeps
--- an expansion linear instead of re-splitting the same SQL per detail line
--- (measured: 1000 entries × 180-line SQL took 369k each_line calls).
local function detail_geometry(entry)
  local n_sql, n_err = 0, 0
  local display_sql = clean_sql(entry.sql)
  if display_sql and display_sql ~= "" then
    for _ in util.each_line(display_sql) do n_sql = n_sql + 1 end
  end
  if entry.error and entry.error ~= "" then
    for _ in util.each_line(entry.error) do n_err = n_err + 1 end
  end
  return n_sql, n_err
end

local function count_detail_lines(entry, n_sql, n_err)
  if n_sql == nil then n_sql, n_err = detail_geometry(entry) end
  local n = 0
  if entry.connection or entry.database or entry.source then
    n = n + 1
  end
  if entry.edit_summary then
    n = n + 1
  end
  n = n + n_sql + n_err
  n = n + 1 -- trailing blank line
  return n
end
M._count_detail_lines = count_detail_lines

local function entry_geometry(idx, entry)
  local g = geom_cache[idx]
  if not g then
    local n_sql, n_err = detail_geometry(entry)
    g = { n_sql, n_err }
    geom_cache[idx] = g
  end
  return g[1], g[2]
end

--- Set entries directly (for testing). Runs the same normalization the disk
--- load applies, so a spec feeding raw hostile-shaped data exercises the seam
--- every entry really passes through.
function M._set_entries(data)
  local normalized = {}
  for _, e in ipairs(data or {}) do
    local n = normalize_entry(e)
    if n then normalized[#normalized + 1] = n end
  end
  entries = normalized
  expanded = {}
  geom_cache = {}
  filter_text = ""
  filter_lower = ""
end

--- Set filter text directly (for testing).
function M._set_filter_text(text)
  filter_text = text
  filter_lower = text:lower()
end

--- Set expanded state directly (for testing).
function M._set_expanded(idx, val)
  expanded[idx] = val
end

local TBL_W = 0

-- Per-render memo for entry_database's connections.toml lookups. One render
-- asks for the same connection up to three times per entry (width calc, every
-- summary row, every expanded row) — with LOG_MAX_ENTRIES = 1000 that used to
-- be ~3000 get_connection_config calls, each a fresh apply_env table build.
-- The answer for a connection cannot change within one render; the memo is
-- dropped wherever a render begins.
local _db_memo = {}

--- Drop the per-render connection memo (render does this; specs call it).
function M._reset_db_memo()
  _db_memo = {}
end

local function entry_database(entry)
  -- Journal rows are JSON: a non-string `database` (a hand-edited or older
  -- writer's value) is display-only here and must not reach `..#`/`..`.
  if type(entry.database) == "string" and entry.database ~= "" then return entry.database end
  if entry.connection and entry.connection ~= "" then
    local conn = entry.connection
    -- `false` (not nil) is the "looked up, nothing found" sentinel: caching
    -- nil made the `~= nil` test never hit for a connection without a
    -- database, so every row repeated the get_connection_config call.
    if _db_memo[conn] ~= nil then return _db_memo[conn] or nil end
    local db = nil
    local ok, config = pcall(require, "poste-db.connections")
    if ok then
      local cfg = config.get_connection_config(conn)
      if cfg and type(cfg.database) == "string" and cfg.database ~= "" then db = cfg.database end
    end
    _db_memo[conn] = db or false
    return db
  end
  return nil
end
M._entry_database = entry_database

--- Outcome column, first character of every summary row: ✗ = the request
--- failed, ! = it ran but delivered less than it promised (a partial edit
--- commit), blank = success or an outcome the writer did not classify. The
--- row-wide red tint is easy to miss in a long list and says nothing about a
--- partial commit, which is neither success nor failure.
local function status_mark(entry)
  if entry.status == "error" then return "✗" end
  if entry.status == "partial" then return "!" end
  return " "
end
M._status_mark = status_mark

local function compute_table_width()
  local max_w = 0
  for _, entry in ipairs(entries) do
    local db = entry_database(entry) or entry_table(entry) or "?"
    -- display width, not byte length: CJK names count 2 columns per char
    max_w = math.max(max_w, width.display_width(db))
  end
  TBL_W = math.min(math.max(max_w, 4), 25)
end

--- Pad/truncate one cell to `width` display columns, or to the width computed
--- for the current render when the caller has no opinion.
local function pad_table(s, col_width)
  -- Callers pass journal/config values; only a real string is concatenable.
  if s == nil then s = "?" elseif type(s) ~= "string" then s = tostring(s) end
  local w = col_width or TBL_W
  local dw = width.display_width(s)
  if dw > w then return util.ellipsize(s, w) end
  return s .. string.rep(" ", w - dw)
end

--- Summary-line segments, shared by render and apply_highlights so the
--- highlight byte offsets derive from the real parts. Fixed arithmetic used
--- to assume a 15-byte timestamp (actual: 14) and a db segment of exactly
--- TBL_W bytes — both wrong once a name has multibyte characters, since
--- pad_table pads to display width, not bytes.
--- Part order (see apply_highlights): 2 = outcome mark, 4 = time, 6 = db,
--- 8 = duration, 10 = source tag, 12 = SQL preview.
local function summary_parts(entry, col_width)
  local time = format_time(entry.ts)
  local db = pad_table(entry_database(entry) or entry_table(entry) or "?", col_width)
  local ms = string.format("%5s", tostring(entry.elapsed_ms or 0) .. "ms")
  local src_tag = string.format("%-7s", source_tag(entry))
  local display_sql = clean_sql(entry.sql)
  local sql = preview_sql(display_sql, 70)
  return { " ", status_mark(entry), "  ", time, "  ", db, "  ", ms, "  ", src_tag, " ", sql }
end

--- Byte range [start, end) of part `n` (1-based) in the concatenated summary.
local function part_range(parts, n)
  local start = 0
  for i = 1, n - 1 do start = start + #parts[i] end
  return start, start + #parts[n]
end

--- @param line_idx number 1-based buffer line of the summary row
--- @param entry table the journal entry that row renders
--- @param parts string[] the row's summary segments, already built by
---   `build_lines` — recomputing them here (clean_sql + preview_sql +
---   pad_table, each measuring display width) doubled the cost of every
---   render, and the two computations could drift apart again
local function apply_highlights(line_idx, entry, parts)
  parts = parts or summary_parts(entry)
  local line_len = 0
  for i = 1, #parts do line_len = line_len + #parts[i] end

  -- Error row: red for entire line (low priority so element colors show through)
  if entry.status == "error" and line_len > 0 then
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 0, {
      end_col = line_len, hl_group = "PosteDbHistoryError", priority = 100, hl_mode = "combine",
    })
  end

  local mark_s, mark_e = part_range(parts, 2)
  local time_s, time_e = part_range(parts, 4)
  local db_s, db_e = part_range(parts, 6)
  local ms_s, ms_e = part_range(parts, 8)
  local src_s, src_e = part_range(parts, 10)

  -- Outcome mark (red ✗ / yellow !)
  if entry.status == "error" then
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, mark_s, {
      end_col = mark_e, hl_group = "PosteDbHistoryError", priority = 170,
    })
  elseif entry.status == "partial" then
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, mark_s, {
      end_col = mark_e, hl_group = "PosteDbHistoryWarning", priority = 170,
    })
  end

  -- Timestamp (gray)
  vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, time_s, {
    end_col = time_e, hl_group = "PosteDbDatasetMetaDim", priority = 150,
  })
  -- Table/db name
  vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, db_s, {
    end_col = db_e, hl_group = "PosteDbDatasetMeta", priority = 150,
  })
  -- Duration (yellow)
  vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, ms_s, {
    end_col = ms_e, hl_group = "PosteDbDatasetWinbarModified", priority = 150,
  })
  -- Source tag (gray)
  vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, src_s, {
    end_col = src_e, hl_group = "PosteDbDatasetMetaDim", priority = 150,
  })

  -- Filter word highlight (one concat of the segments we already hold, instead
  -- of reading the line back out of the buffer)
  if filter_text ~= "" and line_len > 0 then
    local line = table.concat(parts)
    local lower = line:lower()
    local ftext = filter_text:lower()
    local scan_pos = 1
    while scan_pos <= line_len do
      local start = lower:find(ftext, scan_pos, true)
      if not start then break end
      vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, start - 1, {
        end_col = start - 1 + #filter_text,
        hl_group = "PosteDbDatasetSearchActive",
        priority = 180,
        hl_mode = "combine",
      })
      scan_pos = start + #filter_text
    end
  end
end

--- Apply SQL syntax highlighting to a single line via shared syntax module.
--- @param buf number  Buffer handle
--- @param ns number   Namespace
--- @param line_idx number  Buffer line (1-indexed)
--- @param text string SQL text for this line (without buffer prefix)
--- @param offset number  Column offset in buffer
--- @param line string   the detail line already built for the buffer
--- @param n_sql number  SQL line count from `detail_geometry`
--- @param n_err number  error line count from `detail_geometry`
local function apply_detail_highlights(line_idx, entry, detail_idx, line, n_sql, n_err)
  local line_len = #line

  if line_len == 0 then return end

  -- Determine line type by position (order: SQL → error → meta → edit)
  local pos = detail_idx
  if pos <= n_sql then
    -- SQL line: vertical bar + > marker + keyword highlights
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 2, {
      virt_text = {{"│", "PosteDbDatasetMetaDim"}}, virt_text_pos = "overlay",
      priority = 90,
    })
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 3, {
      virt_text = {{"> ", "PosteDbHistorySQL"}}, virt_text_pos = "overlay",
      priority = 170,
    })
    -- Full SQL syntax highlighting
    if line_len > 5 then
      syntax.highlight_line(buf, ns, line_idx, line:sub(6), 5)
    end
  elseif pos <= n_sql + n_err then
    -- Reason line: vertical bar + red fg + < marker. A "partial" entry stores
    -- what was missed in the same field, but the statements did run and some
    -- changes landed — so that one is tinted as a warning, not an error.
    local reason_hl = entry.status == "partial" and "PosteDbHistoryWarning" or "PosteDbHistoryError"
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 0, {
      end_col = line_len, hl_group = reason_hl, priority = 160,
    })
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 2, {
      virt_text = {{"│", "PosteDbDatasetMetaDim"}}, virt_text_pos = "overlay",
      priority = 90,
    })
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 3, {
      virt_text = {{"< ", reason_hl}}, virt_text_pos = "overlay",
      priority = 170,
    })
  else
    -- Meta/edit line: gray, bar, no marker
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 2, {
      virt_text = {{"│", "PosteDbDatasetMetaDim"}}, virt_text_pos = "overlay",
      priority = 90,
    })
    vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, 0, {
      end_col = line_len, hl_group = "PosteDbDatasetMetaDim", priority = 160,
    })
  end

  -- Filter word highlight on detail lines
  if filter_text ~= "" and line_len > 0 then
    local lower = line:lower()
    local ftext = filter_text:lower()
    local scan_pos = 1
    while scan_pos <= line_len do
      local start = lower:find(ftext, scan_pos, true)
      if not start then break end
      vim.api.nvim_buf_set_extmark(buf, ns, line_idx - 1, start - 1, {
        end_col = start - 1 + #filter_text,
        hl_group = "PosteDbDatasetSearchActive",
        priority = 180,
        hl_mode = "combine",
      })
      scan_pos = start + #filter_text
    end
  end
end

local function update_winbar()
  if not win or not vim.api.nvim_win_is_valid(win) then return end
  local total = #entries
  local count = 0
  for _, entry in ipairs(entries) do
    if filter_matches(entry) then count = count + 1 end
  end
  local parts = { "%#PosteDbDatasetMeta# SQL Log" }
  if filter_text ~= "" then
    -- statusline items: a literal `%` in the user's filter (%f = buffer name,
    -- %{...} = expression) was evaluated on every redraw
    local shown = filter_text:gsub("%%", "%%%%")
    table.insert(parts, string.format(" %%#PosteDbHistoryFilter#filter: %s%%#PosteDbDatasetMeta#", shown))
  end
  table.insert(parts, string.format("  [%d/%d]", count, total))
  if count < total then
    table.insert(parts, "  %#PosteDbDatasetMetaDim#filtered%#PosteDbDatasetMeta#")
  end
  table.insert(parts, "  %#PosteDbDatasetMetaDim#│  q=close  f=filter  F=clear  y=copy  r=to buffer  C=delete-all  ↵=expand%#PosteDbDatasetMeta#")
  pcall(vim.api.nvim_set_option_value, "winbar", table.concat(parts), { win = win })
end

--- Edit-commit detail line: what the commit intended, and — when the writer
--- recorded it — what actually landed. Without the second half, a partial
--- commit expands to "Edit: 2 updates, 0 inserts, 0 deletes" and looks
--- indistinguishable from a clean one.
local function edit_summary_line(entry)
  local s = entry.edit_summary
  if not s then return nil end
  -- `or 0` only catches nil; a hand-edited journal line carrying a string
  -- ("many") reached %d and raised on expand — the header promises hand-edited
  -- lines cannot take the viewer down, so coerce the type too.
  local updates = tonumber(s.updates) or 0
  local inserts = tonumber(s.inserts) or 0
  local deletes = tonumber(s.deletes) or 0
  local line = string.format("     Edit: +%d updates, %d inserts, %d deletes",
    updates, inserts, deletes)
  if type(entry.affected_rows) == "number" then
    local expected = updates + inserts + deletes
    line = line .. string.format(" · %d of %d row(s) affected", entry.affected_rows, expected)
  end
  return line
end
M._edit_summary_line = edit_summary_line

--- Build the buffer lines for the current filter.
--- @return string[] lines
--- @return number[] filtered indices into `entries`
--- @return table<number, string[]> parts_by_line summary segments per 1-based
---   line number, so the highlight pass does not have to rebuild them
local function build_lines()
  local lines = {}
  local filtered = {}
  local parts_by_line = {}
  for i, entry in ipairs(entries) do
    if filter_matches(entry) then
      table.insert(filtered, i)
    end
  end
  compute_table_width()
  local line_idx = 1
  for _, idx in ipairs(filtered) do
    local entry = entries[idx]
    local parts = summary_parts(entry)
    parts_by_line[line_idx] = parts
    table.insert(lines, table.concat(parts))
    line_idx = line_idx + 1
    if expanded[idx] then
      -- SQL lines first
      entry_geometry(idx, entry)
      local display_sql = clean_sql(entry.sql)
      if display_sql and display_sql ~= "" then
        for sql_line in util.each_line(display_sql) do
          table.insert(lines, "     " .. sql_line)
          line_idx = line_idx + 1
        end
      end
      -- Error lines
      if entry.error and entry.error ~= "" then
        for err_line in util.each_line(entry.error) do
          table.insert(lines, "     " .. err_line)
          line_idx = line_idx + 1
        end
      end
      -- Connection info (gray)
      local entry_db = entry_database(entry) or ""
      if entry.connection or entry.database or entry.source then
        table.insert(lines, "     " .. table.concat({
          "Connection: " .. (entry.connection or "?"),
          "Database: " .. (entry_db ~= "" and entry_db or "?"),
          "Source: " .. (entry.source or "?"),
        }, " · "))
        line_idx = line_idx + 1
      end
      -- Edit summary (gray)
      local edit_line = edit_summary_line(entry)
      if edit_line then
        table.insert(lines, edit_line)
        line_idx = line_idx + 1
      end
      table.insert(lines, "")
      line_idx = line_idx + 1
    end
  end
  return lines, filtered, parts_by_line
end

local function render()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
  M._reset_db_memo()
  local lines, filtered, parts_by_line = build_lines()
  if #lines == 0 then
    lines = { "  <empty>" }
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  -- The winbar must be refreshed on the empty path too: a filter that matches
  -- nothing used to keep advertising the unfiltered count, and an empty
  -- journal never set the key help at all.
  update_winbar()
  if #filtered == 0 then
    local line_len = #(lines[1] or "")
    if line_len > 0 then
      vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {
        end_col = line_len, hl_group = "PosteDbDatasetMetaDim", priority = 150,
      })
    end
    return
  end
  local line_idx = 1
  for _, idx in ipairs(filtered) do
    local entry = entries[idx]
    apply_highlights(line_idx, entry, parts_by_line[line_idx])
    line_idx = line_idx + 1
    if expanded[idx] then
      local n_sql, n_err = entry_geometry(idx, entry)
      local dl = count_detail_lines(entry, n_sql, n_err)
      for d = 1, dl do
        -- The buffer line was just built into `lines`; reuse it rather than
        -- reading it back (one nvim_buf_get_lines per detail line).
        apply_detail_highlights(line_idx, entry, d, lines[line_idx] or "", n_sql, n_err)
        line_idx = line_idx + 1
      end
    end
  end
end

function M.get_entry_at_cursor()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return M._get_entry_at_line(0) end
  local cursor = vim.api.nvim_win_get_cursor(win or 0)
  return M._get_entry_at_line(cursor[1] or 0)
end

function M._get_entry_at_line(line_idx)
  if line_idx == 0 then return nil end
  local filtered = {}
  for i, _ in ipairs(entries) do
    if filter_matches(entries[i]) then
      table.insert(filtered, i)
    end
  end
  local current = 1
  for _, idx in ipairs(filtered) do
    if current == line_idx then return idx end
    current = current + 1
    if expanded[idx] then
      local n_sql, n_err = entry_geometry(idx, entries[idx])
      current = current + count_detail_lines(entries[idx], n_sql, n_err)
    end
    if current > line_idx then return idx end
  end
  return nil
end

function M.toggle_expand()
  local idx = M.get_entry_at_cursor()
  if not idx then return end
  expanded[idx] = not expanded[idx]
  if buf and vim.api.nvim_buf_is_valid(buf) then
    render()
  end
end

function M.set_filter()
  vim.ui.input({ prompt = "SQL log filter: ", default = filter_text }, function(input)
    if input == nil then return end
    filter_text = input
    filter_lower = input:lower()
    render()
  end)
end

function M.clear_filter()
  filter_text = ""
  filter_lower = ""
  render()
end

--- Lines for the scratch buffer `r` hands the statement to: an optional
--- connection directive, then the SQL verbatim.
---
--- A logged `connection` is either a name or a redacted URL (`sql_log` runs
--- `redact_url` on write when no name override was given). Only the name is
--- usable: a `postgres://user:***@host/db` line would be echoed into the
--- buffer, and the directive parser would try to resolve that as a stanza.
local function rerun_lines(entry)
  local lines = {}
  local conn = entry.connection
  if type(conn) == "string" and conn ~= "" and not conn:find("://", 1, true) then
    table.insert(lines, "-- @connection " .. conn)
  end
  for line in util.each_line(entry.sql) do
    table.insert(lines, line)
  end
  return lines
end

M._rerun_lines = rerun_lines

--- Open `lines` in a fresh, listed SQL buffer and focus it. The filetype must
--- be the plugin's own (`poste_sql`), not the generic `sql`: the FileType
--- autocommand installs the guarded `<CR>`/K/gd keymaps only for
--- `poste_sql`/`poste_sqlite`, so `sql` left the buffer with the notify
--- promising "run it with <CR>" and no keymap to do it. `poste_sql` is the
--- filetype ftdetect gives real `.sql` files anyway, and buffer-local
--- keymaps/autocmds are what make the handoff buffer runnable.
function M._open_in_sql_buffer(lines)
  local new_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(new_buf, 0, -1, true, lines)
  vim.bo[new_buf].filetype = "poste_sql"
  vim.api.nvim_win_set_buf(0, new_buf)
  -- Park on the statement, not the directive: the cursor line is where the
  -- runner resolves context and picks the statement under point. Matched
  -- literally because `rerun_lines` is what writes the line — a `^%-%s*@`
  -- pattern looks right and never matches, since the directive has two dashes.
  local first = (lines[1] or ""):sub(1, 4) == "-- @" and 2 or 1
  pcall(vim.api.nvim_win_set_cursor, 0, { first, 0 })
  return new_buf
end

--- `r`: take the entry's SQL into a real `.sql` buffer.
---
--- Deliberately *not* an execution. The viewer has no DML guard, no
--- confirmation step and no dataset window, and a logged `DELETE` is exactly
--- as destructive the second time; the `.sql` buffer has all three. So `r`
--- closes the float and hands the statement (plus its connection directive) to
--- a buffer the user runs from, rather than firing it from a window whose
--- keystrokes were never meant to reach a database.
function M.re_run()
  local idx = M.get_entry_at_cursor()
  if not idx then return end
  local entry = entries[idx]
  if not entry.sql or entry.sql == "" then
    notify.warn("No SQL to re-run")
    return
  end
  local lines = rerun_lines(entry)
  M.close()
  M._open_in_sql_buffer(lines)
  notify.info("SQL moved to a buffer — run it with <CR>")
end

function M.yank_sql()
  local idx = M.get_entry_at_cursor()
  if not idx then return end
  local entry = entries[idx]
  if not entry.sql or entry.sql == "" then
    notify.warn("No SQL to yank")
    return
  end
  vim.fn.setreg('"', entry.sql)
  vim.fn.setreg("+", entry.sql)
  notify.info("SQL yanked")
end

function M.close()
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  buf = nil
  win = nil
end

--- `C` used to wipe the whole journal on one keypress. The journal is the
--- only copy of what ran — the notify that reported a failure scrolled off
--- seconds later — and `C` sits one key away from `y`/`r`/`f` in normal mode.
--- Ask first, in the same `[y] / [n]` shape the paste confirm already uses.
--- `M.clear_logs` stays the unconditional entry point for callers that have
--- already decided (and for specs).
--- @param opts table|nil { on_confirm = fun(), on_cancel = fun() } for tests
function M.request_clear(opts)
  opts = opts or {}
  if #entries == 0 then
    -- nothing to lose: skip the question
    M.clear_logs()
    if opts.on_confirm then opts.on_confirm() end
    return true
  end

  local dialog = require("poste-db.dialog")
  local path = get_log_path()
  local lines = {
    "  Entries:  " .. #entries,
    "  File:     " .. path,
    "",
    "  The journal is the only record of what ran — this cannot be undone.",
    "",
    "  [y] Clear  [n] Cancel",
  }

  -- One settle path, like show_paste_confirm: y clears, and n / q / <Esc> /
  -- WinLeave all count as cancel, so a bare close cannot be read as consent.
  local answered = false
  local dlg
  local function answer(is_cancel)
    if answered then return end
    answered = true
    dlg:close() -- re-enters via on_close; the answered flag absorbs it
    if is_cancel then
      notify.info("SQL log left untouched")
      if opts.on_cancel then opts.on_cancel() end
      return
    end
    M.clear_logs()
    if opts.on_confirm then opts.on_confirm() end
  end

  dlg = dialog.open({
    title = "Clear SQL log",
    width = math.max(60, 8 + vim.fn.strdisplaywidth(path)),
    height = #lines + 2,
    border = "rounded",
    backdrop = true,
    on_close = function() answer(true) end,
  })

  local km = { buffer = dlg.buf, noremap = true, silent = true, nowait = true }
  vim.keymap.set("n", "y", function() answer(false) end, km)
  vim.keymap.set("n", "n", function() answer(true) end, km)

  dlg:update(lines)
  return true
end

function M.clear_logs()
  local path = get_log_path()
  local dir = vim.fn.fnamemodify(path, ":h")
  if vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p") -- E739 on a permission wall; io.open below reports
  end
  local f = io.open(path, "w")
  local truncated = f ~= nil
  if f then
    f:write("")
    f:close()
  end
  entries = {}
  expanded = {}
  filter_text = ""
  filter_lower = ""
  geom_cache = {}
  render()
  -- The in-memory view is always cleared; only claim the file itself is
  -- gone when the truncate actually opened for writing.
  if truncated then
    notify.info("SQL log cleared")
  else
    notify.warn("Cleared the in-memory log, but " .. path .. " could not be written")
  end
end

function M.toggle()
  if buf and vim.api.nvim_buf_is_valid(buf) then
    M.close()
    return
  end
  entries = load_entries()
  expanded = {}
  filter_text = ""
  filter_lower = ""
  geom_cache = {}
  buf, win = float_window.open({
    filetype = "poste_db_log",
    buf_options = { buftype = "nofile", bufhidden = "wipe", swapfile = false },
    relative = "editor",
    width = math.floor(vim.o.columns * 0.85),
    height = math.floor(vim.o.lines * 0.75),
    row = math.floor(vim.o.lines * 0.12),
    col = math.floor(vim.o.columns * 0.07),
    win_options = { cursorline = true, breakindent = true },
  })
  vim.api.nvim_buf_set_name(buf, "poste://sql-log")
  render()
  local opts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set("n", "q", M.close, opts)
  vim.keymap.set("n", "<Esc>", M.close, opts)
  vim.keymap.set("n", "j", "<Cmd>normal! j<CR>", opts)
  vim.keymap.set("n", "k", "<Cmd>normal! k<CR>", opts)
  vim.keymap.set("n", "<CR>", M.toggle_expand, opts)
  vim.keymap.set("n", "f", M.set_filter, opts)
  vim.keymap.set("n", "F", M.clear_filter, opts)
  vim.keymap.set("n", "r", M.re_run, opts)
  vim.keymap.set("n", "y", M.yank_sql, opts)
  vim.keymap.set("n", "C", M.request_clear, opts)
end

--- The load-seam normalizer, for direct hostile-shape specs.
function M._normalize_entry(e)
  return normalize_entry(e)
end

--- Pad/truncate to a given width; `width` nil falls back to the width computed
--- for the current render, exactly like the render path itself. Deliberately a
--- parameter and not a write: this hook used to assign `TBL_W`, so one spec that
--- pinned a column width leaked it into every later row of the same process and
--- the padding assertions had to match by `find` — which width a row got
--- depended on which test ran first.
function M._pad_table(s, col_width)
  return pad_table(s, col_width)
end

--- The summary row split into its highlight parts. apply_highlights addresses
--- them by hand-numbered index, so the part count and order are a contract.
--- `width` pads the db segment; nil uses the current render's width.
function M._summary_parts(entry, col_width)
  return summary_parts(entry, col_width)
end

return M
