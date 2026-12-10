--- `clean_nil` / `find_file_upwards` / `ensure_job_data` are merged from
--- poste.nvim@5b3759e lua/poste/util.lua (family dissolution).
local M = {}

local width = require("poste-db.width")

function M.utf8_char_bytes(byte)
  if byte < 0x80 then return 1 end
  if byte < 0xE0 then return 2 end
  if byte < 0xF0 then return 3 end
  return 4
end

function M.is_dark_color(color)
  if not color then return true end
  local r = math.floor(color / 0x10000) % 0x100 / 255
  local g = math.floor(color / 0x100) % 0x100 / 255
  local b = color % 0x100 / 255
  return (0.299 * r + 0.587 * g + 0.114 * b) < 0.5
end

--- Fit `s` into `max` display cells, appending "..." when it had to cut.
--- Never splits a UTF-8 character and counts CJK at their real width, so a
--- label or confirm snippet with non-ASCII text stays inside its budget on
--- screen instead of overflowing (byte length) or splitting mid-glyph.
--- @param s string|nil
--- @param max number
--- @return string
function M.ellipsize(s, max)
  s = s or ""
  if width.display_width(s) <= max then return s end
  if max <= 3 then return width.truncate(s, max) end
  return width.truncate(s, max - 3) .. "..."
end

--- Truncate at a BYTE budget without splitting a UTF-8 character: the cut
--- point backs up over continuation bytes. (No ellipsis appended.) A plain
--- `sub` cut emitted invalid UTF-8 whenever the budget landed inside a CJK
--- character — schema summaries and AI context blocks are routinely CJK.
function M.utf8_safe_cut(s, max_bytes)
  -- Coerced like width's helpers: a value that arrives as a number or a
  -- decoded JSON null measured fine everywhere else and then raised on `#s`
  -- at the cut.
  if s == nil or s == vim.NIL then return "" end
  if type(s) ~= "string" then s = tostring(s) end
  if max_bytes <= 0 then return "" end
  if #s <= max_bytes then return s end
  local cut = max_bytes
  while cut > 0 do
    local b = s:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end -- not a continuation byte
    cut = cut - 1
  end
  return s:sub(1, cut)
end

--- Strip one MATCHING pair of identifier quotes (backtick or double quote)
--- from `s`. Names that merely end in a quote character (`a"`) stay
--- verbatim, so a table genuinely named `a"` is not rewritten. Detect
--- responses (`poste context detect`) carry the source spelling of a name —
--- `` `users` `` from a MySQL buffer — and every caller that MATCHES those
--- names against a bare cword needs the quoted form gone first.
--- @param s string|nil
--- @return string
function M.unquote_ident(s)
  -- Only a string can carry a quote pair; a decoded null/table/number is
  -- "no name" here, not a reason to raise inside a detect/complete reader.
  if type(s) ~= "string" then return "" end
  local q = s:sub(1, 1)
  if (q == "`" or q == '"') and #s >= 2 and s:sub(-1) == q then
    return s:sub(2, -2)
  end
  return s
end

--- A name that names something: a non-empty string, or nil. Any value of any
--- other type counts as absent, so a hostile or hand-built table cannot reach
--- `..` as a number or a table.
--- The empty string is the interesting case, and it is not a name: the SQL
--- response envelope normalises an unknown connection/database to `""`
--- (`exec_run.lua`'s `conn or ""`, `shown_db or ""`), and a failed execution
--- carries that into `state.context`, the last error and the AI chat scope.
--- Readers that tested only for nil took the empty string for a target: the
--- system prompt told the model the chat was "scoped to connection " with
--- nothing after it (and hid the buffer's own context behind it), and a session
--- started with `--database ""` — which the CLI applies as a URL rewrite
--- (`exec_file.rs` / `session.rs`: `replace_database_in_url`), so the statement
--- ran with the database stripped off the connection string. Generated SQL took
--- the same bait: `ops_sql.qualified_table_ref` still joined the empty schema to
--- its separator and emitted `."users"` (a syntax error), and a JSON null name
--- decodes to `vim.NIL`, which is truthy, so it raised in `ident.quote` or at
--- the `..` instead of yielding a statement.
--- `nav_ui`, `sql_runner`, `explain`, `completion/data` and `introspect/table`
--- already test `x ~= ""`; this is that rule with the type check attached, so a
--- site reads once instead of re-deriving which of nil, `""` and `vim.NIL` it
--- has to care about.
--- @param v any
--- @return string|nil
function M.named(v)
  if type(v) ~= "string" or v == "" then return nil end
  return v
end

--- Display form of a possibly-untrusted name: always a string, with CR/LF
--- flattened to spaces. An identifier may legally contain a newline
--- (`CREATE TABLE "a\nb"`), but `nvim_buf_set_lines` and winbar reject
--- embedded newlines, so a dialog/buffer fed one raised and the whole
--- operation aborted. One byte in, one byte out — highlight offsets that
--- address the original text stay valid.
--- @param v any
--- @return string
function M.one_line(v)
  return (tostring(v == nil and "?" or v):gsub("[\r\n]", " "))
end

--- True for both Lua `nil` and a decoded JSON null (`vim.NIL`), which is a
--- truthy userdata. Every reader of a `vim.json.decode` result otherwise has
--- to remember `x == nil or x == vim.NIL`; forgetting the second half is a
--- recurring source of "index a userdata" / "concatenate vim.NIL" errors in
--- this repo. Kept deliberately tiny so it can be called per cell/row.
--- @param v any
--- @return boolean
function M.is_null(v)
  return v == nil or v == vim.NIL
end

--- A decoded JSON array, safe to `ipairs`. The binary omits absent lists or
--- sends `[]`, but an explicit `"results": null` decodes to the truthy
--- `vim.NIL`, where `x or {}` keeps the userdata and `ipairs(x)` raises —
--- dropping the whole response the caller was about to render. Non-table
--- values are treated as empty for the same reason.
--- @param v any
--- @return table
function M.list(v)
  if type(v) ~= "table" then return {} end
  return v
end

--- One entry of a decoded `results` array, safe to index. `M.list` guards the
--- array itself; this guards an element: a malformed envelope can carry
--- `"results": [null]` (vim.NIL) or `[42]`, and the render/builder paths do
--- `res.columns` / `res.rows` on it. Those run unpcall'd from the response
--- router, so the raise dropped the whole response. Non-tables read as an
--- empty result.
--- @param v any
--- @return table
function M.result_entry(v)
  if type(v) ~= "table" then return {} end
  return v
end

--- A decoded list reduced to its table elements, in order. For a listing
--- (`items`, `tables`) where each entry must be a record: a `[null]`/`[42]`
--- entry is not a row, and keeping it would render a `?` placeholder (or
--- journal a success for an entry that carries nothing). Unlike
--- `result_entry`, which keeps array length stable, this drops non-records.
--- @param v any
--- @return table
function M.records(v)
  local out = {}
  for _, entry in ipairs(M.list(v)) do
    if type(entry) == "table" then out[#out + 1] = entry end
  end
  return out
end

--- The names of a decoded record listing, in order, skipping records that
--- carry no usable name. The caches and menus built from an introspect
--- listing all want this one rule: a `[null]`/`[42]` entry is not a record,
--- and a record whose `name` is null or blank cannot be completed or
--- fetched. Keeping either shape put `vim.NIL` in a name list, where the
--- next `:lower()`/`..` raised.
--- @param v any
--- @return string[]
function M.record_names(v)
  local out = {}
  for _, record in ipairs(M.records(v)) do
    local name = M.named(record.name)
    if name then out[#out + 1] = name end
  end
  return out
end

--- 0-based index just past the identifier run that starts at or after the
--- 0-based cursor column `col`. The "extend the cursor column over the
--- word" scan shared by go-to-definition (nav/handlers) and introspect
--- target detection (introspect/init): both feed the byte offset of the
--- word's end into `poste context detect`.
--- @param line_text string
--- @param col number
--- @return number
function M.scan_word_end(line_text, col)
  local end_col = col or 0
  local len = #line_text
  while end_col < len do
    local ch = line_text:sub(end_col + 1, end_col + 1)
    if ch:match("[%w_]") then end_col = end_col + 1 else break end
  end
  return end_col
end

---------------------------------------------------------------------------
-- Merged from poste.nvim@5b3759e lua/poste/util.lua (family dissolution)
---------------------------------------------------------------------------

--- Recursively remove vim.NIL values from a parsed JSON table.
---
--- `vim.json.decode` converts JSON `null` to `vim.NIL`. This function
--- replaces those values with Lua `nil` so they can be safely compared
--- with `== nil`. It mutates the table in place and also returns it.
---
--- @param t table|nil  A table from vim.json.decode, or nil
--- @return table|nil    The same table with vim.NIL values removed, or nil
function M.clean_nil(t)
  if not t or type(t) ~= "table" then return t end
  for k, v in pairs(t) do
    if v == vim.NIL then
      t[k] = nil
    elseif type(v) == "table" then
      M.clean_nil(v)
    end
  end
  return t
end

--- Walk up the directory tree from `start_dir` to find a file.
--- Checks each ancestor directory for the given filename, stopping at
--- the filesystem root. Returns the first matching absolute path, or nil.
---
--- @param filename  string  File name to search for (e.g. "env.json")
--- @param start_dir string  Directory to start searching from
--- @return string|nil       Absolute path to the found file, or nil
function M.find_file_upwards(filename, start_dir)
  if not filename or filename == "" then return nil end
  local dir = start_dir or vim.fn.getcwd()
  while true do
    local candidate = dir .. "/" .. filename
    if vim.fn.filereadable(candidate) == 1 then
      return candidate
    end
    local parent = vim.fn.fnamemodify(dir, ":h")
    if parent == dir then
      return nil
    end
    dir = parent
  end
end

--- Directory that config discovery (`connections.toml`, `.env`, `env.json`)
--- starts from: `buf`'s directory when its name is a filesystem path, cwd
--- otherwise. Pseudo buffers carry a URI name (poste://dataset,
--- poste://db_browser, health://, term://…), so the naive "buffer name wins"
--- rule resolved them to "poste:" / "health:" and could read a different
--- connections.toml than the SQL file being edited. Detecting the scheme
--- rather than `buftype` keeps a named nofile buffer that does point at a
--- real path usable. Lives here, dependency-free, so the browser/import/nav
--- paths and connections.lua all share one copy without a require cycle.
--- @param buf number|nil Buffer to derive the directory from; defaults to 0.
--- @return string
function M.get_search_dir(buf)
  buf = buf or 0
  if not vim.api.nvim_buf_is_valid(buf) then return vim.fn.getcwd() end
  local buf_name = vim.api.nvim_buf_get_name(buf)
  if buf_name ~= "" and not buf_name:match("^%a[%w+.-]*://") then
    return vim.fn.fnamemodify(buf_name, ":p:h")
  end
  return vim.fn.getcwd()
end

--- A statement's affected-row count as the response envelope carries it: a
--- number, or nil for "the statement returned no rows and changed nothing"
--- (a SELECT has no count at all). JSON null decodes to the truthy `vim.NIL`,
--- which every consumer would otherwise read as "something was affected", and
--- a count that arrives as a string (`"3"`) is a count.
--- Shared by exec_run's and session_conn's response builders so the two
--- transports cannot disagree about what "no count" looks like.
--- @param v any
--- @return number|nil
function M.affected_rows(v)
  if v == nil or v == vim.NIL then return nil end
  local n = tonumber(v)
  if n == nil or M.is_non_finite(n) then return nil end
  return n
end

--- True for the two doubles `tostring` spells as words: NaN and ±infinity.
--- `vim.json.decode` accepts an out-of-range literal (`1e999`) as
--- `math.huge`, and `vim.json.encode` then refuses to write the value back.
--- @param v any
--- @return boolean
function M.is_non_finite(v)
  return type(v) == "number" and (v ~= v or v == math.huge or v == -math.huge)
end

--- The largest double that still names every integer exactly (2^53).
--- `string.format("%d", 1e300)` does not raise: it clamps to the int64
--- ceiling, so an absurd count rendered as 9223372036854775807 rows. Clamping
--- here keeps every later `%d`/`math.ceil` arithmetic inside the exact range.
M.MAX_SAFE_INTEGER = 2 ^ 53

--- The decimal text of an integral double the double can name exactly.
--- `%.0f` is used instead of `tostring` because LuaJIT rewrites a 15-digit
--- integer in exponent form and rounds its tail (`123456789012345` became
--- `...340`). Past 2^53 the same `%.0f` prints a long expansion that only
--- looks exact, so this returns nil and the caller keeps a compact form.
--- @param v any
--- @return string|nil nil when `v` is not an exact integral double
function M.exact_integer_text(v)
  if type(v) ~= "number" or M.is_non_finite(v) then return nil end
  if v ~= math.floor(v) or math.abs(v) > M.MAX_SAFE_INTEGER then return nil end
  return string.format("%.0f", v)
end

--- `tonumber` that reads a non-finite number as the default, and any finite
--- magnitude past the exact-integer range as `MAX_SAFE_INTEGER`.
--- A corrupt stream can deliver `execution_time_ms: 1e999` or an implausible
--- `total_rows: 1e300`; summing the first leaves the total infinite, and the
--- second inflates a row-number gutter to hundreds of digits. The clamp keeps
--- a nonsense value from becoming a visible-but-wrong count.
--- @param v any
--- @param default any
--- @return number|any
function M.finite_number(v, default)
  local n = tonumber(v)
  if n == nil or M.is_non_finite(n) then return default end
  if n > M.MAX_SAFE_INTEGER then return M.MAX_SAFE_INTEGER end
  if n < -M.MAX_SAFE_INTEGER then return -M.MAX_SAFE_INTEGER end
  return n
end

--- Copy `val` with non-finite numbers respelled as the strings the poste
--- binary itself emits for them (`float_json` in the Rust executor). Raises
--- on a cycle so the caller's pcall can report "not encodable".
local function json_safe_copy(val, seen)
  if type(val) == "number" then
    if not M.is_non_finite(val) then return val end
    if val ~= val then return "NaN" end
    return val == math.huge and "Infinity" or "-Infinity"
  end
  if type(val) ~= "table" then return val end
  if seen[val] then error("json_encode_safe: cycle", 0) end
  -- Only the current path is marked: a table shared by two siblings is a DAG,
  -- not a cycle, and encodes fine.
  seen[val] = true
  local out = {}
  for k, v in pairs(val) do out[k] = json_safe_copy(v, seen) end
  seen[val] = nil
  return out
end

--- `vim.json.encode`, but a non-finite number becomes its string spelling
--- instead of raising. Response data reaches the editor through JSON, so an
--- infinity here means either the binary's own encoding or a corrupt stream —
--- both should render, neither should abort the callback that is about to
--- clear the request. Returns nil when the value is genuinely not encodable
--- (a function, a cycle).
--- @param val any
--- @return string|nil
function M.json_encode_safe(val)
  local ok, encoded = pcall(vim.json.encode, val)
  if ok then return encoded end
  local ok_safe, safe = pcall(function()
    return vim.json.encode(json_safe_copy(val, {}))
  end)
  if ok_safe then return safe end
  return nil
end

--- Given an array of lines from a job's stdout/stderr callback, remove
--- trailing empty strings. Neovim's jobstart callbacks often include
--- one or more trailing empty strings; this is a safe normalizer.
---
--- Returns the same array (mutated in place) with trailing empties
--- removed, for consistency with existing calling conventions.
---
--- @param data string[]|nil  Lines from a job callback
--- @return string[]          Cleaned array (may be empty)
function M.ensure_job_data(data)
  if not data or type(data) ~= "table" then return {} end
  while #data > 0 and data[#data] == "" do
    data[#data] = nil
  end
  return data
end

--- Decoded body of a CLI response envelope, or nil when there is nothing
--- decodable (no body, invalid JSON, or a non-object body). nil — not an
--- empty table — is the contract: render_dataset treats a missing `data`
--- as "fall back to state.last_response.body", and that fallback must stay
--- reachable when decoding fails.
--- @param resp table|nil  response envelope with a `body` JSON string
--- @return table|nil
function M.decode_dataset_body(resp)
  if type(resp) ~= "table" or not resp.body then return nil end
  local ok, body = pcall(vim.json.decode, resp.body)
  if not ok or type(body) ~= "table" then return nil end
  return body
end

--- Iterate the lines of `text`. Equivalent to the
--- `(text .. "\n"):gmatch("(.-)\n")` incantation that had been copied into
--- eleven call sites (format, buffer render, cell preview, the log viewer): a
--- trailing newline yields a final empty line, and "" yields one empty line.
--- Centralized so a future CRLF/empty-line decision is made once.
--- @param text string|nil
function M.each_line(text)
  return ((text or "") .. "\n"):gmatch("(.-)\n")
end

--- Strip leading/trailing whitespace.
--- `vim.trim` exists, but this reads `nil` as "" instead of raising, so a
--- nil field from a decoded response needs no `or ""` at the call site. Six
--- modules had the same `gsub` chain plus that guard.
--- @param text string|nil
--- @return string
function M.trim(text)
  return ((text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Collapse every whitespace run to one space, then trim.
--- The "is this SQL already normalised?" check (statement, DML guard, the
--- copy pipeline) pasted this three-step chain; keeping it one place means
--- the definition of "normalised" cannot drift between them.
--- @param text string|nil
--- @return string
function M.collapse_ws(text)
  return ((text or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Subsequence match: every character of `pattern` must appear in `text` in
--- order, case-insensitively. Empty pattern matches. Two callers had their own
--- copy (completion's fallback filter and the browser's table search); the
--- browser one also records the matched 1-based byte positions for
--- highlighting, hence `with_positions`.
--- @param text string|nil
--- @param pattern string|nil
--- @param with_positions boolean|nil
--- @return boolean ok
--- @return table|nil positions
function M.fuzzy_match(text, pattern, with_positions)
  text = text or ""
  pattern = pattern or ""
  local positions = with_positions and {} or nil
  if pattern == "" then return true, positions end

  local ti = 1
  local plower = pattern:lower()
  local tlower = text:lower()
  for pi = 1, #plower do
    local pc = plower:sub(pi, pi)
    local found = false
    while ti <= #tlower do
      if tlower:sub(ti, ti) == pc then
        if positions then positions[#positions + 1] = ti end
        ti = ti + 1
        found = true
        break
      end
      ti = ti + 1
    end
    if not found then return false end
  end
  return true, positions
end

--- Arguments for `poste exec-file`, without the binary (callers prepend it).
--- Two modules used to build this list themselves — exec_run for buffer/query
--- runs and file_exec for whole-file runs — and the copies had already
--- diverged: one accepted a `timeout` and a `max_rows` override, the other
--- hardcoded 1000 rows and always sent a timeout. One list here means a flag
--- added for the binary cannot reach only one of the two paths.
---
--- Only a name that names something goes on the command line: a blank
--- `--database` makes the CLI strip the database from the connection URL, and
--- `vim.NIL` (a decoded JSON null) is truthy and would reach jobstart as a
--- userdata. A nil `timeout` omits the flag (the binary's own default).
--- @param filepath string
--- @param opts table|nil conn_url, database, mode, timeout, max_rows
--- @return string[]
function M.exec_file_args(filepath, opts)
  opts = opts or {}
  local cmd = {
    "exec-file", filepath,
    "--env", require("poste-db.state").current_env or "dev",
    "--mode", opts.mode or "greedy",
  }
  if opts.timeout ~= nil then
    cmd[#cmd + 1] = "--timeout"; cmd[#cmd + 1] = tostring(opts.timeout)
  end
  cmd[#cmd + 1] = "--max-rows"
  cmd[#cmd + 1] = tostring(opts.max_rows == nil and 0 or opts.max_rows)
  cmd[#cmd + 1] = "--json"
  local conn_url = M.named(opts.conn_url)
  local database = M.named(opts.database)
  if conn_url then
    cmd[#cmd + 1] = "--connection"; cmd[#cmd + 1] = conn_url
  end
  if database then
    cmd[#cmd + 1] = "--database"; cmd[#cmd + 1] = database
  end
  return cmd
end

return M
