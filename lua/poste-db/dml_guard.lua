--- Guard for unfiltered destructive SQL — DELETE/UPDATE statements that lack
--- a WHERE clause (and would therefore hit every row).
---
--- Two duties:
---   1. Buffer lint: purple HINT diagnostics via `M.update(buf)` / `M.clear(buf)`
---      (wired from diagnostics.lua, alongside the syntax + semantic checks).
---   2. Run-time confirm gate: `M.scan_text()` + `M.confirm_message()` power the
---      confirmation dialog in sql_runner.run_sql_request() before execution.
---
--- Tree-sitter-sql drives both paths; a regex fallback covers text that does
--- not parse (parser missing, ERROR fragments). The classifier operates on a
--- small plain-table node shape ({ type, children }) so it is unit-testable
--- without a parser; TSNode subtrees are converted at the parse boundary.

local util = require("poste-db.util")
local ts_stmt = require("poste-db.ts_stmt")
local diag_publish = require("poste-db.diag_publish")

local M = {}

local ns = vim.api.nvim_create_namespace("poste_db_missing_where")
local ns_hl = vim.api.nvim_create_namespace("poste_db_missing_where_highlight")

M.MESSAGES = {
  delete = "DELETE statement without a WHERE clause — this will remove ALL rows in the table",
  update = "UPDATE statement without a WHERE clause — this will modify ALL rows in the table",
}

--- True when `node` has a direct `where` clause child.
--- @param node table { children = table[] }
--- @return boolean
local function clauses_have_where(node)
  for _, c in ipairs(node.children or {}) do
    if c.type == "where" then return true end
  end
  return false
end

--- Classify a DML statement container (plain table: { type, children }) and
--- return its kind ("delete"/"update") when it lacks a top-level WHERE clause,
--- nil otherwise.
---
--- tree-sitter-sql keeps the DELETE WHERE inside the statement's `from` clause
--- (a sibling of the `delete` node), while UPDATE carries `where` directly on
--- the `update` node. A `where` inside a nested subquery (e.g. `UPDATE t
--- SET x = (SELECT ... WHERE ...)`) does NOT count — it filters the subquery,
--- not the rows being changed.
--- @param node table { type = "statement"|"transaction", children = table[] }
--- @return string|nil "delete"|"update" when unfiltered; nil otherwise
function M.missing_where(node)
  if not node then return nil end
  -- A statement whose risk lives in a CTE body answers nil here: the
  -- collector descends into that body and classifies IT, so the hit's
  -- snippet names the DELETE/UPDATE itself (one statement, one question —
  -- the outer WITH text would not dedup against regex_scan's body hit).
  for _, c in ipairs(node.children or {}) do
    if c.type == "cte" then
      for _, cc in ipairs(c.children or {}) do
        if cc.type == "statement" and M.missing_where(cc) then return nil end
      end
    end
  end
  local found_delete = false
  local delete_filtered = false
  for _, c in ipairs(node.children or {}) do
    local t = c.type
    if t == "delete" then
      found_delete = true
    elseif t == "update" then
      if not clauses_have_where(c) then return "update" end
    elseif t == "from" then
      if clauses_have_where(c) then delete_filtered = true end
    end
  end
  if found_delete then
    if delete_filtered then return nil end
    return "delete"
  end
  return nil
end

--- Collect the DML statement containers (TSNode "statement" nodes) in `root`,
--- descending through "transaction" groups.
--- @param root TSNode
--- @return TSNode[]
local function container_tsnodes(root)
  local containers = {}
  local function visit(node)
    local t = node:type()
    if t == "statement" then
      containers[#containers + 1] = node
      -- A data-modifying CTE nests its own statement; collect it too so the
      -- hit's snippet names the DELETE/UPDATE itself (the outer WITH text
      -- would not dedup against regex_scan's CTE-body hit).
      for c in node:iter_children() do
        if c:type() == "cte" then
          for cc in c:iter_children() do
            if cc:type() == "statement" then visit(cc) end
          end
        end
      end
      return
    end
    for c in node:iter_children() do visit(c) end
  end
  visit(root)
  return containers
end

--- Convert a TSNode subtree to the plain { type, children } shape, bounded
--- to the depth the classifier reads: `missing_where` reads children types
--- (depth 1) and `clauses_have_where` reads grandchildren types (depth 2).
--- The unbounded copy materialized the whole tree — hundreds of thousands of
--- tables per keystroke for a 10k-row `INSERT … VALUES` — to read two levels.
--- @param node TSNode
--- @param depth number current depth, 0 for the root
--- @return table { type, children }
--- Depth 4: a data-modifying CTE nests statement > cte > statement > from >
--- where — the classifier must see the inner statement's WHERE, not just its
--- type names. The bound still refuses to materialize VALUES lists.
local PLAIN_MAX_DEPTH = 4
local function to_plain(node, depth)
  depth = depth or 0
  local plain = { type = node:type(), children = {} }
  if depth >= PLAIN_MAX_DEPTH then return plain end
  for c in node:iter_children() do
    plain.children[#plain.children + 1] = to_plain(c, depth + 1)
  end
  return plain
end

--- Compute unfiltered DML statements in a buffer (0-based ranges, diagnostics
--- ready). Empty when tree-sitter-sql is unavailable or nothing is risky.
--- @param buf number
--- @return table[] each entry: { kind, lnum, col, end_lnum, end_col }
function M.compute(buf)
  local hits = {}
  local root = ts_stmt.root(buf)
  if not root then
    -- The parser is optional. Without it the buffer lint used to disappear
    -- entirely, though the run-time gate still fell back to the regex scan.
    -- regex_scan's hits carry no line numbers, so place them on the line the
    -- snippet occurs on (0-based), which is what the diagnostic wants.
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = table.concat(lines, "\n")
    for _, hit in ipairs(M.regex_scan(text)) do
      local lnum = 0
      local at = text:find(hit.snippet, 1, true)
      if at then
        lnum = select(2, text:sub(1, at):gsub("\n", ""))
      end
      local end_lnum = lnum + select(2, hit.snippet:gsub("\n", ""))
      hits[#hits + 1] = {
        kind = hit.kind,
        lnum = lnum,
        col = 0,
        end_lnum = end_lnum,
        end_col = 0,
      }
    end
    return hits
  end
  for _, stmt in ipairs(container_tsnodes(root)) do
    local kind = M.missing_where(to_plain(stmt))
    if kind then
      local s, sc, e, ec = stmt:range()
      hits[#hits + 1] = { kind = kind, lnum = s, col = sc, end_lnum = e, end_col = ec }
    end
  end
  return hits
end

--- Set purple HINT diagnostics for unfiltered DELETE/UPDATE statements.
--- @param buf number
function M.update(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local hits = M.compute(buf)
  local diags = {}
  for _, h in ipairs(hits) do
    diags[#diags + 1] = {
      lnum = h.lnum,
      col = h.col,
      end_lnum = h.end_lnum,
      end_col = h.end_col,
      severity = vim.diagnostic.severity.HINT,
      source = "poste-db",
      message = M.MESSAGES[h.kind],
    }
  end
  diag_publish.publish(buf, ns, ns_hl, diags, "PosteDbMissingWhere")
end

--- Clear the missing-WHERE diagnostics for a buffer.
--- @param buf number
function M.clear(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.diagnostic.reset(ns, buf)
    vim.api.nvim_buf_clear_namespace(buf, ns_hl, 0, -1)
  end
end

--- Trim, collapse whitespace and truncate a SQL snippet for confirm dialogs.
--- @param text string|nil
--- @param max number|nil
--- @return string
function M.snippet(text, max)
  max = max or 64
  local s = util.collapse_ws(text)
  s = util.ellipsize(s, max)
  return s
end

--- Blank out quoted literals, comments and dollar-quoted bodies so keyword
--- scanning sees code only: a `where` inside a string is not a WHERE clause, and
--- a `--` inside a string is not a comment. One pass with a small state machine
--- — a gsub chain cannot get both directions right: stripping comments first
--- lets a `--` in a literal swallow the rest of the batch (hiding a DELETE
--- behind it), stripping literals first lets an apostrophe in a comment
--- (`-- don't`) open a literal that erases real code. An unterminated literal,
--- block comment or dollar-quote body runs to end of input, which is what the
--- server does with it too. Newlines are kept so line structure survives for the
--- callers that map back to the buffer.
---
--- Dollar quoting (`$$ … $$`, `$body$ … $body$`) matters for the same reason: a
--- PL/pgSQL function body is not code the outer statement runs, so a
--- `DELETE FROM t` inside one must neither trip this guard nor split the batch
--- at its internal `;`.
---
--- `backslash_escapes` says whether `\'` reads as an escaped quote (MySQL's
--- default `sql_mode`) or as ordinary content with the literal closing there
--- (PostgreSQL/SQLite, `standard_conforming_strings` on). The two readings
--- disagree about where a literal ends, and either disagreement alone can hide
--- an unfiltered statement: the backslash reading swallows the `;`-separated
--- `DELETE` that follows a postgres-legal `'a\'`, while the standard reading
--- hides a MySQL-legal `'it\'s'; DELETE FROM t` inside a phantom literal. The
--- scanner therefore runs BOTH readings at the call sites that decide whether
--- to warn (see `regex_scan`) — a confirm gate must over-flag, never under.
--- @param sql string
--- @param backslash_escapes boolean|nil  default true (the historical reading)
--- @return string
--- @param dash_comments boolean|nil default true; MySQL with a non-empty
---   `sql_mode` needs whitespace after `--` (NN is arithmetic there)
local QUOTE_STATE = { ["'"] = "squote", ['"'] = "dquote", ["`"] = "bquote" }
local CLOSING_QUOTE = { squote = "'", dquote = '"', bquote = "`" }
-- `$` starts a tag only when the closing `$` follows at once (`$$`) or a run of
-- identifier chars (`$body$`); `$1` is a placeholder, not a tag.
local DOLLAR_TAG = "^%$[%w_]*%$"

function M.strip_non_code(sql, backslash_escapes, dash_comments, line_states)
  if backslash_escapes == nil then backslash_escapes = true end
  if dash_comments == nil then dash_comments = true end
  local out = {}
  local i, n = 1, #sql
  local state = "code"
  local dollar_tag = nil
  local line = 1
  if line_states then line_states[1] = true end
  while i <= n do
    local c = sql:sub(i, i)
    if c == "\n" and line_states then
      -- The next line starts in code when this newline ends a line comment
      -- (or sits in code); a newline inside a literal/block/dollar body keeps
      -- the following line opaque.
      line = line + 1
      line_states[line] = (state == "code" or state == "line")
    end
    if state == "code" then
      local nx = sql:sub(i + 1, i + 1)
      local tag = (c == "$") and sql:match(DOLLAR_TAG, i) or nil
      -- MySQL (with a non-empty sql_mode) starts a comment only at `--`
      -- followed by whitespace/control; `1--2` is arithmetic there. Reading
      -- it as a comment blanked the rest of the line, which hid a following
      -- `DELETE FROM users` from the confirm gate.
      if c == "-" and nx == "-"
          and (dash_comments or sql:sub(i + 2, i + 2):match("^%s*$") ~= nil) then
        state, i = "line", i + 2
      elseif c == "/" and nx == "*" then
        state, i = "block", i + 2
      elseif tag then
        dollar_tag = tag
        state, i = "dollar", i + #tag
      elseif QUOTE_STATE[c] then
        state, i = QUOTE_STATE[c], i + 1
      else
        i = i + 1
      end
      out[#out + 1] = (state == "code") and c or " "
    elseif state == "line" then
      out[#out + 1] = (c == "\n") and "\n" or " "
      if c == "\n" then state = "code" end
      i = i + 1
    elseif state == "block" then
      if c == "*" and sql:sub(i + 1, i + 1) == "/" then
        state, i = "code", i + 2
      else
        out[#out + 1] = (c == "\n") and "\n" or " "
        i = i + 1
      end
    elseif state == "dollar" then
      if sql:find(dollar_tag, i, true) == i then
        state, dollar_tag, i = "code", nil, i + #dollar_tag
      else
        out[#out + 1] = (c == "\n") and "\n" or " "
        i = i + 1
      end
    else
      local closing = CLOSING_QUOTE[state]
      if c == "\\" and backslash_escapes and state ~= "bquote" then
        i = i + 2 -- an escape consumes its next byte in every quoting style that honors it
      elseif c == closing then
        if sql:sub(i + 1, i + 1) == closing then
          i = i + 2 -- doubled quote: still inside the literal
        else
          state, i = "code", i + 1
        end
      else
        out[#out + 1] = (c == "\n") and "\n" or " "
        i = i + 1
      end
    end
  end
  return table.concat(out)
end

--- One state per line of `sql`: true when the line's first byte is inside
--- code (not a literal, comment or dollar body). Shared by callers that must
--- drop whole lines only where a comment/marker is really a comment/marker —
--- a `-- @connection` inside a multi-line literal is the literal's text.
--- @param sql string
--- @param backslash_escapes boolean|nil
--- @param dash_comments boolean|nil
--- @return boolean[]
function M.line_starts_in_code(sql, backslash_escapes, dash_comments)
  local states = {}
  M.strip_non_code(sql, backslash_escapes, dash_comments, states)
  return states
end

--- The driving DML verb of a statement shell: the verb either opens the
--- statement or follows a `WITH x AS, y AS` CTE naming chain (whose bodies are
--- already gone with their parentheses). Anything before it must be naming, so
--- an `ON UPDATE CASCADE` clause does not read as an UPDATE statement.
---
--- The verbs are scanned one at a time rather than with `%f[%w_](DELETE|UPDATE)`:
--- LuaJIT's pattern matcher cannot combine a frontier pattern with a capture
--- alternation (the match always fails), and Neovim ships Lua 5.1.
--- @param shell string whitespace-collapsed, parenthesis-free statement text
--- @return string|nil "delete"|"update"
local DML_KEYWORDS = { "DELETE", "UPDATE" }

local function dml_verb(shell)
  local upper = shell:upper()
  local pos, verb
  for _, kw in ipairs(DML_KEYWORDS) do
    local at = (upper:find("%f[%w_]" .. kw .. "%f[^%w_]"))
    if at and (not pos or at < pos) then pos, verb = at, kw end
  end
  if not pos then return nil end
  local prefix = upper:sub(1, pos - 1)
  if prefix:match("^%s*$") or prefix:match("^%s*WITH[%w_%s,]*$") then
    return verb:lower()
  end
  return nil
end

--- Split SQL into statement chunks under BOTH quote-escape AND dash-comment
--- readings.
--- `strip_non_code` blanks literals/comments, so separators inside them are
--- gone. `gmatch("[^;]*")` yields an empty match after every separator (and
--- a final one at end-of-input) — callers skip empty chunks, exactly as the
--- three copies of this loop did before it moved here. The readings disagree
--- about where a literal ends, so each yields its own chunk list: a write
--- parked inside one reading's phantom literal is a real chunk in the
--- other's. The `-- comment` reading differs the same way: standard SQL
--- starts a comment after any `--`, MySQL needs whitespace, so `1--2; DELETE
--- FROM t` is one comment in one reading and two statements in the other.
--- Gates that must over-flag (regex_scan, the AI read-only check) scan every
--- reading; a gate that knows its dialect (explain) picks one.
--- @param sql string
--- @return string[][] one chunk list per reading, in scan order
local function split_readings(sql)
  local readings = {}
  for _, dash in ipairs({ true, false }) do
    for _, backslash in ipairs({ false, true }) do
      local chunks = {}
      for chunk in (M.strip_non_code(sql, backslash, dash) .. ";"):gmatch("[^;]*") do
        chunks[#chunks + 1] = chunk
      end
      readings[#readings + 1] = chunks
    end
  end
  return readings
end
M.split_readings = split_readings

--- Regex fallback for `scan_text`: split on `;`, flag DELETE/UPDATE chunks
--- without a top-level WHERE. Parens are dropped before scanning so a WHERE
--- inside a subquery does not count as the statement's filter — but a
--- data-modifying CTE's body IS a statement the batch runs, so each
--- parenthesized body that opens with DELETE/UPDATE (after an optional WITH
--- naming chain) is scanned on its own before it goes.
---
--- This runs when tree-sitter is unavailable, and `scan_text` always unions
--- its hits with the tree-sitter pass, so it scans the text under BOTH
--- quote-escape readings and unions the
--- hits: the dialects disagree on whether `\'` escapes the quote, and either
--- single reading can park an unfiltered DELETE inside a phantom literal. A
--- confirm gate that over-flags one extra edge is fine; one that misses a
--- statement is
--- not. Deduped on kind+snippet so a statement both readings flag asks once.
--- @param sql string
--- @return table[] each entry: { kind, snippet }
function M.regex_scan(sql)
  local hits, seen = {}, {}
  if not sql or #sql == 0 then return hits end
  for _, chunks in ipairs(split_readings(sql)) do
    for _, chunk in ipairs(chunks) do
      local stmt = util.collapse_ws(chunk)
      if stmt ~= "" then
        for body in stmt:gmatch("%b()") do
          local inner = body:sub(2, -2):gsub("^%s+", "")
          local inner_shell = (inner:gsub("%b()", " "):gsub("%s+", " "))
          local inner_kind = dml_verb(inner_shell)
          if inner_kind and not inner_shell:upper():find("%sWHERE%s") then
            local key = inner_kind .. "\0" .. inner
            if not seen[key] then
              seen[key] = true
              hits[#hits + 1] = { kind = inner_kind, snippet = inner }
            end
          end
        end
        local shell = (stmt:gsub("%b()", " "):gsub("%s+", " "))
        local kind = dml_verb(shell)
        if kind and not shell:upper():find("%sWHERE%s") then
          local key = kind .. "\0" .. stmt
          if not seen[key] then
            seen[key] = true
            hits[#hits + 1] = { kind = kind, snippet = stmt }
          end
        end
      end
    end
  end
  return hits
end

--- Scan SQL text for DELETE/UPDATE statements that lack a WHERE clause.
--- Tree-sitter when available, UNIONED with `regex_scan` — not "TS, else
--- regex": the TS parse reads one quote-escape dialect, so a MySQL-escaped
--- literal can park a DELETE inside a phantom literal the regex readings
--- expose. A confirm gate over-flags, never under. Deduped on kind +
--- whitespace-normalized snippet so one statement both passes flag asks once.
--- @param sql string
--- @return table[]
function M.scan_text(sql)
  if not sql or #sql == 0 then return {} end
  local hits = {}
  local seen = {}
  -- The TS snippet is ellipsized for the dialog; the regex snippet is the
  -- whole statement. When one is a prefix of the other they name the same
  -- statement — exact-key dedup alone asked twice (the count then read "2
  -- statement(s)" for one DELETE).
  local function same_statement(a, b)
    if a == b then return true end
    local short, long = a, b
    if #short > #long then short, long = long, short end
    if #short < 8 then return false end
    return long:sub(1, #short) == short
  end
  local function add(hit)
    -- Trim both ends too: the TS snippet keeps the statement's trailing `;`
    -- while regex_scan's chunk split drops it — one statement, one question.
    local normalized = util.collapse_ws(hit.snippet):gsub(";+$", "")
    for _, prev in ipairs(seen[hit.kind] or {}) do
      if same_statement(prev, normalized) then return end
    end
    seen[hit.kind] = seen[hit.kind] or {}
    table.insert(seen[hit.kind], normalized)
    hits[#hits + 1] = hit
  end
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, vim.split(sql, "\n", { plain = true }))
  local root = ts_stmt.root(buf)
  if root then
    for _, stmt in ipairs(container_tsnodes(root)) do
      local kind = M.missing_where(to_plain(stmt))
      if kind then
        add({
          kind = kind,
          snippet = M.snippet(vim.treesitter.get_node_text(stmt, buf)),
        })
      end
    end
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  for _, hit in ipairs(M.regex_scan(sql)) do
    add(hit)
  end
  return hits
end

--- Build the confirm question for a list of risky statements.
--- @param risky table[] { kind, snippet }
--- @return string
function M.confirm_message(risky)
  local n = #risky
  -- The only caller gates on #risky > 0 before opening the dialog, but this is
  -- an exported API: "contains 0 statement(s)" would be a nonsense question.
  if n == 0 then return "No unfiltered DELETE/UPDATE statements found." end
  local kinds = {}
  local seen = {}
  for _, r in ipairs(risky) do
    -- `seen[nil] = true` raises "table index is nil": an exported API must
    -- not crash on a malformed entry, so kindless entries are skipped
    if type(r) == "table" and r.kind and not seen[r.kind] then
      seen[r.kind] = true
      kinds[#kinds + 1] = (r.kind == "delete") and "DELETE statement" or "UPDATE statement"
    end
  end
  if #kinds == 0 then return "SQL contains unfiltered statement(s) without a WHERE clause." end
  local head
  if n == 1 and risky[1].snippet and risky[1].snippet ~= "" then
    head = string.format("%s without a WHERE clause:\n  %s", kinds[1], risky[1].snippet)
  elseif n == 1 then
    head = kinds[1] .. " without a WHERE clause"
  else
    head = string.format("SQL contains %d statement(s) without a WHERE clause (%s)",
      n, table.concat(kinds, ", "))
  end
  return head .. "\n\nThis affects ALL rows — execute anyway?"
end

M._test = {
  missing_where = M.missing_where,
  regex_scan = M.regex_scan,
  confirm_message = M.confirm_message,
  snippet = M.snippet,
  strip_non_code = M.strip_non_code,
  dml_verb = dml_verb,
}

return M
