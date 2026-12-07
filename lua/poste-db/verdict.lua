--- How to read one statement's outcome from an exec envelope.
---
--- A result's verdict and its message are two different fields, and the message
--- is optional: `exec_run` counts failures from each event's `status`, so a run
--- can report "this statement failed" with nothing to say beyond that. Any
--- consumer that infers success from "there was no error text" therefore renders
--- a rejected statement as if it had run — a green ✓, a `Query OK`, an empty
--- plan float. This module keeps that rule in one place: the flag decides, the
--- text only explains.
---
--- Free of eager dependencies, so every reader can require it without a cycle
--- and without a spec being able to stub another module's behaviour by
--- accident. `is_query_sql` lazily requires `lex` (which only needs
--- `constants`), so the common verdict readers still pay nothing.
local M = {}

--- Shown when a statement is flagged failed but carried no message. Naming the
--- gap beats an empty error panel; the two builders that could still produce it
--- are the CLI/parser seam (no status field at all) and a binary older or newer
--- than this plugin.
M.UNEXPLAINED_FAILURE = "the server reported a failed statement without a message"

--- Normalise one error field into text to show, or nil for "nothing was said".
--- `vim.NIL` is a truthy userdata (and concatenating it raises), and an empty
--- string carries nothing, so neither may survive as the reason; a driver that
--- sends a structured error object keeps its content.
--- @param raw any|nil
--- @return string|nil
function M.error_text(raw)
  if raw == nil or raw == vim.NIL then return nil end
  if type(raw) == "string" then return raw ~= "" and raw or nil end
  return vim.inspect(raw)
end

--- Was this statement rejected, and with what text?
--- @param result table|nil one entry of a response's `results`
--- @return boolean failed, string|nil text nil text only when not failed
function M.classify(result)
  if type(result) ~= "table" then return false, nil end
  local raw = M.error_text(result.error)
  -- `== true`, not truthiness: a JSON null decodes to vim.NIL, which is
  -- truthy, and every real producer writes exactly `true` or omits the
  -- flag — a null `failed` means "not failed", not "failed unexplained".
  if not raw and result.failed ~= true then return false, nil end
  return true, raw or M.UNEXPLAINED_FAILURE
end

--- Does one clean result carry a resultset? One rule for every transport
--- builder (exec_run, session_conn single and sequence): the binary contract
--- (schema.md) says a SELECT always ships columns, so columns or rows decide
--- BEFORE the affected count — a driver reporting affected_rows for a read
--- must not demote the envelope to "affected"/Query OK. Callers layer their
--- own tiebreaks on top (exec_run also treats query-shaped SQL as a
--- resultset for results that carry none of the three).
---
--- The deciding pair is columns/rows, deliberately not the affected count:
--- the binary writes `"affected_rows": null` for every read, so a count-less
--- 0x0 result must be judged by its shape — a bare `SET`/DDL is Query OK, not
--- an empty grid. The residual gap (a 0-row SELECT whose describe-recovery
--- produced `columns: []`) is the shared SQL-shape tiebreak's to catch
--- (verdict.is_query_sql, applied by exec_run and both session builders).
--- @param result table|nil one entry of a response's `results`
--- @return boolean
function M.carries_resultset(result)
  if type(result) ~= "table" then return false end
  -- Columns or rows decide first: a driver that reports an affected count for
  -- a read must not demote it to "Query OK".
  -- A non-finite count is not a count; left as math.huge it would classify
  -- the statement as a resultset on the strength of a corrupt number. Written
  -- out here rather than requiring util: this module is deliberately
  -- dependency-free so every reader can load it without a cycle.
  local row_count = tonumber(result.row_count)
  if row_count and row_count ~= math.huge and row_count == row_count and row_count > 0 then
    return true
  end
  if type(result.columns) == "table" and #result.columns > 0 then return true end
  if type(result.rows) == "table" and #result.rows > 0 then return true end
  -- Nothing to show: no rows, no columns, and no affected count either. (The
  -- binary writes null — normalized to nil by util.affected_rows — for every
  -- read's affected_rows, so a count-less 0x0 result must be judged by its
  -- shape, not by the field's absence: a bare `SET`/DDL is Query OK, not an
  -- empty grid. A 0-row SELECT's columns are what keep it a resultset, and a
  -- 0x0 SELECT is caught by the SQL-shape tiebreak.)
  return false
end

--- Does the statement text read like a query? The tiebreak for a result that
--- carries none of carries_resultset's three signals (a 0-row SELECT whose
--- describe-recovery produced `columns: []`, or a driver reporting a null
--- affected count). Shared by every transport's response builder so a SELECT
--- cannot render as Query OK on one path and a grid on another.
--- @param sql string|nil
--- @return boolean
-- Fallback keyword table for `is_query_sql`. NB — intentional mirror drift vs
-- the Rust `QueryKinds` (poste-exec/src/sql_exec_common.rs): that list is
-- per-dialect and has no CALL/EXEC entries; this flat list is a superset used
-- ONLY to break ties when reconstructing a legacy response (the Rust event's
-- `affected_rows` null-ness and column/row presence decide first). Never
-- promote it to an authority; reconcile with QueryKinds only if it ever stops
-- being a last-resort tie-breaker.
local QUERY_PREFIXES = {
  "SELECT", "WITH", "EXPLAIN", "SHOW", "VALUES", "PRAGMA", "DESCRIBE",
  "TABLE", "DESC", "RETURNING", "CALL", "EXEC",
}

function M.is_query_sql(sql)
  if not sql or sql == "" then return false end
  -- DML with RETURNING returns rows (pg/sqlite): classify as a query. The
  -- word-boundary check keeps a column like `my_returning_col` from matching.
  local flat = require("poste-db.lex").blank_regions(sql):lower()
  if flat:find("%f[%w_]returning%f[^%w_]") then return true end
  -- The head reads the BLANKED text too: a BOM, a leading `-- note` or
  -- `/* note */` line hid the keyword from the raw-text match, and an
  -- empty SELECT behind a comment lost the 0x0 tiebreak.
  local head = flat:match("^[%s\239\187\191]*([a-z]+)")
  head = head and head:upper() or ""
  for _, p in ipairs(QUERY_PREFIXES) do
    if head == p then return true end
  end
  return false
end

return M
