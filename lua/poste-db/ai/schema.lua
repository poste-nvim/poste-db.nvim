--- Auto-injected database schema for the AI chat. When the chat scope binds a
--- connection (via /connections, /databases), each request gets a compact
--- context block: the table list (name + comment) always, plus full column
--- lines only for tables whose names appear in the user's text. Cached per
--- connection/database until a DDL invalidates it through
--- `schema_cache.invalidate` (the same path completion and diagnostics use).

local M = {}

local MAX_TABLES = 120
local MAX_EXPAND = 5      -- tables introspected per request
local MAX_CHARS = 6000

local introspect = require("poste-db.ai.introspect").run
local util = require("poste-db.util")

local cache = {}  -- "conn/db" → { tables = { { name, comment } }, columns = { [name] = line }, capped = n }

--- Drop cached schema for `conn` (and `db`, when given). Same contract as the
--- completion/diagnostics invalidators so a DDL from any execution path
--- refreshes the auto-context instead of pinning a dropped table's columns
--- for the rest of the session.
--- @param conn string|nil
--- @param db string|nil nil clears every database of `conn`
function M.invalidate(conn, db)
  local name = util.named(conn)
  if not name then
    cache = {}
    return
  end
  local database = util.named(db)
  local prefix = name .. "/"
  local db_key = database and (prefix .. database)
  for key in pairs(cache) do
    if key == db_key then
      cache[key] = nil
    elseif db_key == nil then
      -- A DDL with no database named may have touched the connection's
      -- default database (the `(default)` key) or any other; be safe.
      if key:sub(1, #prefix) == prefix then cache[key] = nil end
    end
  end
end

--- The cache key names the *effective* target: `""` and nil both mean "the
--- connection's default database", and two spellings of one target would hold
--- two entries — the second re-introspecting the tables the first already had.
local function cache_key(scope)
  return (util.named(scope.connection) or "?") .. "/" .. (util.named(scope.database) or "(default)")
end

local function pattern_esc(s)
  return (s:lower():gsub("[%W]", "%%%1"))
end

--- Boundary match so "user" doesn't match inside "user_id".
local function word_in_text(name, text_l)
  if type(name) ~= "string" or name == "" then return false end
  local pat = pattern_esc(name)
  return text_l:match("[^%w_]" .. pat .. "[^%w_]") ~= nil
    or text_l:match("^" .. pat .. "[^%w_]") ~= nil
    or text_l:match("[^%w_]" .. pat .. "$") ~= nil
    -- the whole-text case compares text, not the escaped pattern: `my-table`
    -- against `my%-table` never matched
    or text_l == name:lower()
end

local function comment_of(entry, name)
  for _, t in ipairs(entry.tables or {}) do
    if type(t) == "table" and t.name == name then return t.comment end
  end
  return nil
end

--- Render the context block from a cache entry; `expanded` holds the table
--- names whose full column lines should be included.
local function render(entry, expanded, scope)
  local db = util.named(scope.database)
  local md = "## Database schema (auto)\n"
    .. (db and ("Database `" .. db .. "`") or "Connection `" .. scope.connection .. "` (default database)")
    .. " tables:\n"
  for _, t in ipairs(entry.tables or {}) do
    -- introspection JSON: a null name would reach `..` and a table name is
    -- what the model keys on, so a nameless row is skipped rather than shown
    local name = type(t) == "table" and util.named(t.name) or nil
    local line
    if not name then
      line = nil
    elseif expanded[name] and entry.columns[name] then
      line = entry.columns[name]
    else
      line = "- " .. name
      if util.named(t.comment) then line = line .. " (" .. t.comment .. ")" end
    end
    if line then md = md .. line .. "\n" end
  end
  if entry.capped and entry.capped > 0 then
    md = md .. "(+" .. entry.capped .. " more tables not listed)\n"
  end
  md = md .. "Use these names as-is; do not invent tables or columns."
  if #md > MAX_CHARS then
    -- drop expanded column lines (most verbose) until it fits
    for _, t in ipairs(entry.tables or {}) do
      if #md <= MAX_CHARS then break end
      local name = type(t) == "table" and util.named(t.name) or nil
      if name and expanded[name] and entry.columns[name] then
        local short = "- " .. name
        if util.named(t.comment) then short = short .. " (" .. t.comment .. ")" end
        md = md:gsub(vim.pesc(entry.columns[name]) .. "\n", short:gsub("%%", "%%%%") .. "\n", 1)
      end
    end
    if #md > MAX_CHARS then md = util.utf8_safe_cut(md, MAX_CHARS) .. "\n(truncated)" end
  end
  return md
end

--- Expand candidate tables (present in the text) whose columns aren't cached
--- yet, then render. Sequential introspection, then cb.
local function expand_and_render(text, scope, entry, cb)
  local text_l = (text or ""):lower()
  -- tables named in the text whose columns are already cached still render
  -- their column lines: `expanded` must include them, or a table mentioned a
  -- second time degraded to its one-line form even though its columns sit
  -- in the cache (defeating the cache's whole purpose)
  local expanded = {}
  for _, t in ipairs(entry.tables or {}) do
    local name = type(t) == "table" and util.named(t.name) or nil
    if name and entry.columns[name] and word_in_text(name, text_l) then
      expanded[name] = true
    end
  end
  local candidates = {}
  for _, t in ipairs(entry.tables or {}) do
    if #candidates >= MAX_EXPAND then break end
    local name = type(t) == "table" and util.named(t.name) or nil
    if name and not entry.columns[name] and word_in_text(name, text_l) then
      candidates[#candidates + 1] = name
    end
  end
  if #candidates == 0 then
    cb(render(entry, expanded, scope))
    return
  end
  local conn = scope.connection
  local db = util.named(scope.database)
  local idx = 0
  local function next_table()
    idx = idx + 1
    local name = candidates[idx]
    if not name then
      cb(render(entry, expanded, scope))
      return
    end
    introspect(conn, "columns", name, db, function(columns)
      -- A transient introspect failure (nil columns) must NOT be cached: the
      -- degraded "- name" line would mark the table as already expanded, so
      -- every later request skipped it and the model never saw its columns.
      -- Same failure shape the tables listing already guards above.
      if type(columns) == "table" then
        entry.columns[name] = require("poste-db.ai.mentions").table_line(
          name, comment_of(entry, name), columns)
        expanded[name] = true
      end
      next_table()
    end)
  end
  next_table()
end

--- poste-ai auto_context contract: cb(md_or_nil) with a schema block for the
--- scoped connection/database. nil when no connection is bound.
--- @param text string user message text
--- @param scope table chat scope snapshot
--- @param cb function(md_or_nil)
function M.auto_context(text, scope, cb)
  local conn = util.named(scope and scope.connection)
  if not conn then cb(nil) return end
  local key = cache_key(scope)
  local entry = cache[key]
  if entry then
    expand_and_render(text, scope, entry, cb)
    return
  end
  introspect(conn, "tables", nil, util.named(scope.database), function(items)
    -- `items == nil` / `vim.NIL` (JSON null) means the introspection did NOT
    -- answer — a transient binary/connection failure. Caching that as an
    -- empty schema poisoned the whole session: every later request hit the
    -- empty cache entry and rendered a schema block with zero tables instead
    -- of retrying. A successful EMPTY listing is a real answer and IS cached
    -- below.
    if type(items) ~= "table" then
      cb(nil)
      return
    end
    if #items == 0 then
      cache[key] = { tables = {}, columns = {} }
      cb(nil)
      return
    end
    local tables, capped = {}, 0
    for _, item in ipairs(items) do
      local name = type(item) == "table" and util.named(item.name) or nil
      if name then
        if #tables < MAX_TABLES then
          tables[#tables + 1] = { name = name, comment = util.named(item.comment) }
        else
          capped = capped + 1
        end
      end
    end
    cache[key] = { tables = tables, columns = {}, capped = capped }
    expand_and_render(text, scope, cache[key], cb)
  end)
end

M._test = {
  auto_context = M.auto_context,
  word_in_text = word_in_text,
  render = render,
  cache_key = cache_key,
  _cache = function() return cache end,
  _reset = function() cache = {} end,
  MAX_EXPAND = MAX_EXPAND,
}

return M
