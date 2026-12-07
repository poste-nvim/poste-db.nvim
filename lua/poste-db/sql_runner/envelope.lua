--- SQL runner --- one response envelope shape for both transports.
---
--- exec_run (one-shot `poste exec-file`) and session_conn (the persistent
--- session) each used to normalize every result event and run the same
--- totals/classification loop inline. They had already drifted (only the
--- exec-file side carried `rolled_back`), and a fix to one (a null `sql`
--- raising after the pending entry was cleared) had to be repeated in the
--- other. Both now build results and totals through here.
local util = require("poste-db.util")
local verdict = require("poste-db.verdict")

local M = {}

--- One decoded `result` event → the per-statement result table the renderers
--- and statuslines consume. Text fields are normalized so `sql`/`error` are
--- either a non-empty string or absent: a decoded JSON null (`vim.NIL`) is
--- truthy and used to reach a `..` downstream.
--- @param ev table decoded result event
--- @param error_fallback string|nil text to use when an error event names none
--- @return table
function M.result_from_event(ev, error_fallback)
  local res = {
    columns = ev.columns or {},
    rows = ev.rows or {},
    row_count = util.finite_number(ev.row_count, 0),
    affected_rows = util.affected_rows(ev.affected_rows),
    execution_time_ms = util.finite_number(ev.execution_time_ms, 0),
  }
  -- The fallback applies only to a rejected statement: a clean event keeps no
  -- error text even when the caller supplies one.
  local err_text = verdict.error_text(ev.error)
    or (ev.status ~= "ok" and error_fallback)
  if err_text then res.error = err_text end
  local ev_sql = util.named(ev.sql)
  if ev_sql then res.sql = ev_sql end
  -- Named `failed`, not `status`: the per-statement `status` in file_exec and
  -- the progress dialogs is a different shape.
  if ev.status ~= "ok" then res.failed = true end
  return res
end

--- Aggregate a list of result tables: row/affected totals, failure count, and
--- whether any statement makes the response a resultset. A rejected
--- statement is never a resultset and contributes no affected rows.
--- @param results table[]
--- @return table { total_rows, total_affected, failed, is_query }
function M.totals(results)
  local total_rows, total_affected, failed = 0, 0, 0
  local is_query = false
  for _, r in ipairs(results) do
    if r.failed then failed = failed + 1 end
    total_rows = total_rows + util.finite_number(r.row_count, 0)
    if not r.failed and r.affected_rows then
      total_affected = total_affected + util.finite_number(r.affected_rows, 0)
    end
    local clean = not r.failed and not r.error
    if clean and (verdict.carries_resultset(r) or verdict.is_query_sql(r.sql or "")) then
      is_query = true
    end
  end
  return {
    total_rows = total_rows,
    total_affected = total_affected,
    failed = failed,
    is_query = is_query,
  }
end

return M
