--- Response handling for sql_runner — result routing, dataset rendering,
--- indicator placement and cache invalidation. Split from run_sql_request's
--- closures; every request-scoped value arrives explicitly via `deps`, so
--- nothing here closes over request locals:
---
---   entry, current_seq, get_exec_seq, src_buf, src_file, buf_lines,
---   buf_content, stmt_sql_raw, stmt_lines, first_line, is_visual,
---   visual_sel_end, vis_start, vis_end, set_lines, block_result_line
local state = require("poste-db.state")
local config = require("poste-db.config")
local indicators = require("poste-db.indicators")
local statement = require("poste-db.statement")
local util = require("poste-db.util")
local sql_format = require("poste-db.format")
local dataset = require("poste-db.dataset")
local sql_buffer = require("poste-db.buffer")
local verdict = require("poste-db.verdict")
local schema_cache = require("poste-db.schema_cache")
local notify = require("poste-db.notify")

local M = {}

--- Was this statement failed, and with what text? See `poste-db.verdict`: the
--- flag is the verdict, the message only explains it, and a silent failure is a
--- shape a run can really arrive in.
local classify_result = verdict.classify

--- Compute the indicator line for a statement: the statement's FIRST line
--- (0-based), so the sign-column spinner / ✓ / ✘ sits beside the statement
--- start, aligned with where the user ran it from.
--- @param line_nr number statement start line (inclusive, 1-based)
--- @return number 0-based line index for indicators.set_indicator
function M.stmt_indicator_line(line_nr)
  return line_nr - 1
end

--- DDL classification lives in the dependency-free `poste-db.ddl` module so
--- the AI-chat execution path can share it without loading this render
--- pipeline. Kept as `M.is_ddl` because `sql_runner._test` exposes it.
M.is_ddl = require("poste-db.ddl").is_ddl

--- Handle one executor response: stale-seq guard, DDL cache invalidation,
--- USE handling, SET-prelude filtering, then multi-tab or single-result
--- rendering with per-statement indicator placement.
function M.handle(deps, parsed)
  -- `parsed.dialect` comes from a transport-built envelope and can be a
  -- non-string; this log runs before the protective pcall below, so it must
  -- never concatenate the raw value.
  state.log("DEBUG", "SQL on_response called: latency=" .. tostring(parsed.latency_ms or "?")
    .. " type=" .. (util.named(parsed.dialect) or "?"))
  local ok_cb, err_cb = pcall(function()
    local exec_seq_now = deps.get_exec_seq()
    if deps.current_seq < exec_seq_now then
      state.log("DEBUG", "SQL on_response stale: current=" .. tostring(deps.current_seq) .. " exec=" .. tostring(exec_seq_now))
      return
    end
    state.last_response = parsed
    deps.entry.elapsed_ms = util.finite_number(parsed.latency_ms, 0)

    -- DDL detection: buf_content (and visual blocks) may carry leading
    -- directives (`-- @connection`), `###` section markers, blank and
    -- comment lines, so inspect the first real statement's keyword instead
    -- of anchoring the regex at the start of the whole blob.
    if M.is_ddl(deps.stmt_sql_raw or deps.buf_content) then
      -- Pass the connection the DDL ran on: with no argument clear_cache
      -- resolves "the current connection" from the focused buffer, so a DDL
      -- whose response landed after the user switched files dropped the WRONG
      -- connection's cache and left the DDL'd one stale (the new table never
      -- completed). The line below already uses state.context for exactly
      -- this reason.
      --
      -- Both caches (completion + semantic diagnostics) go through the shared
      -- `schema_cache` helper: the AI-chat and browser DDL paths need the same
      -- pair, and inlining it in three places is how the AI path ended up
      -- missing it entirely.
      schema_cache.invalidate(state.context.connection, state.context.database)
      -- Re-check the open SQL buffer so the new tables are no longer reported
      -- as "not found" (diagnostics is the only consumer that needs a rerun;
      -- completion re-reads on the next keystroke).
      local ok_sem, sem = pcall(require, "poste-db.semantic_diagnostics")
      if ok_sem then
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(deps.src_buf) then
            sem.update(deps.src_buf)
          end
        end)
      end
    end

    require("poste-db.context").handle_use_statement(parsed)

    -- An explicit JSON null decodes to the truthy vim.NIL, which `or {}`
    -- keeps; a scalar `results` and a `[null]` element raise on `#`/field
    -- reads too. Normalize the list and its entries once here: the render
    -- path already wears this armor, but the routing math below reads
    -- `result.row_count`/`result.connection` directly.
    local results = {}
    for i, raw in ipairs(util.list(parsed.results)) do
      results[i] = util.result_entry(raw)
    end
    parsed.results = results
    -- When preceding SET @var statements were pulled in, the first #set_lines
    -- results are SET (affected-rows) responses — skip them since they're
    -- dependencies, not the user-selected statement.
    local prelude_count = (not deps.is_visual and deps.set_lines and #deps.set_lines > 0) and #deps.set_lines or 0
    if prelude_count > 0 and #results > 1 then
      local n = math.min(prelude_count, #results - 1)
      local filtered = {}
      for i = n + 1, #results do filtered[#filtered + 1] = results[i] end
      results = filtered
      parsed.results = results
      -- Re-encode body for consumers that rely on parsed.body
      local decoded = util.decode_dataset_body(parsed)
      if decoded then
        decoded.results = results
        decoded.total_results = #results
        parsed.body = vim.json.encode(decoded)
      end
    end
    local is_multi = #results > 1

    if is_multi then
      local tab_idx = 0
      local hide_empty = config.config.hide_empty_result_tabs ~= false
      for i, result in ipairs(results) do
        local failed, err_text = classify_result(result)
        if failed then
          deps.entry.error = true
          -- get_stmt_sql returns "" (never nil) when the result index has no
          -- statement entry, so an `or deps.buf_content` fallback here would
          -- be dead and last_error.sql would record the empty string — what
          -- the AI ask-about-this-error action then sends as context.
          local err_sql = statement.get_stmt_sql(deps.buf_lines, deps.stmt_lines, i,
            deps.visual_sel_end or deps.stmt_end or #deps.buf_lines)
          if err_sql == "" then err_sql = deps.buf_content end
          state.last_error = {
            message = err_text,
            -- Same max_end fallback as the success branch below: without it a
            -- multi-line statement's error context would run to buffer end.
            sql = err_sql,
            connection = parsed.connection,
            database = parsed.database,
            at = os.time(),
          }
          tab_idx = tab_idx + 1
          local err_line = deps.stmt_lines[i] or deps.first_line
          indicators.set_indicator(deps.src_buf, M.stmt_indicator_line(err_line), "error")
          local lines = sql_format.format_error(err_text, parsed.connection or "")
          sql_buffer.render_dataset(lines, { type = "error" }, { tab_index = tab_idx, exec_seq = deps.current_seq })
        else
          -- `or deps.stmt_end or #deps.buf_lines`: without a visual selection
          -- visual_sel_end is nil, and get_stmt_sql's no-max_end default
          -- (`stop = start`) truncates a multi-line statement to its first
          -- line, losing e.g. the FROM clause for table-name extraction.
          local sql_text = statement.get_stmt_sql(deps.buf_lines, deps.stmt_lines, i,
            deps.visual_sel_end or deps.stmt_end or #deps.buf_lines)
          local table_name = statement.extract_table_name(sql_text)
          local table_schema = statement.extract_table_schema(sql_text)
          local single_data = {
            type = "resultset",
            results = { result },
            total_rows = util.finite_number(result.row_count, 0),
            total_affected = util.finite_number(result.affected_rows, 0),
            total_execution_time_ms = util.finite_number(result.execution_time_ms, 0),
            connection = result.connection or parsed.connection,
            database = parsed.database,
            dialect = parsed.dialect,
            table_name = table_name,
          }
          local layout = sql_format.plan_resultset_layout(single_data)
          if layout then layout.schema = table_schema end
          local lines, meta
          if layout then
            tab_idx = tab_idx + 1
            lines, meta = sql_format.render_page(layout, 1, dataset.default_page_size)
            meta.table_name = table_name
          elseif hide_empty then
            -- Skip statements with no result set (SET, USE, etc.) — they
            -- would otherwise clutter the dataset with empty tabs.
            local line_nr = deps.stmt_lines[i] or deps.first_line
            indicators.set_indicator(deps.src_buf, M.stmt_indicator_line(line_nr),
              "success", util.finite_number(result.execution_time_ms, nil))
            goto continue
          else
            tab_idx = tab_idx + 1
            lines, meta, layout = sql_format.format_resultset(single_data)
            meta.table_name = table_name
          end
          sql_buffer.render_dataset(lines, meta, {
            tab_index = tab_idx,
            exec_seq = deps.current_seq,
            data = single_data,
            layout = layout,
            original_sql = deps.buf_content,
            src_file = deps.src_file,
            src_buf = deps.src_buf,
          })

          local line_nr = deps.stmt_lines[i] or deps.first_line
          indicators.set_indicator(deps.src_buf, M.stmt_indicator_line(line_nr),
            "success", util.finite_number(result.execution_time_ms, nil))
        end
        ::continue::
      end
    else
      -- Single result
      local table_name
      if deps.is_visual then
        local start_ln = math.min(deps.vis_start, deps.vis_end)
        local end_ln = math.max(deps.vis_start, deps.vis_end)
        local vis_lines = {}
        for i = start_ln, end_ln do
          local ln = deps.buf_lines[i]
          if ln then vis_lines[#vis_lines + 1] = ln end
        end
        table_name = statement.extract_table_name(table.concat(vis_lines, " "))
      else
        table_name = statement.extract_table_name(deps.buf_content)
      end
      local lines, meta, layout = sql_format.format_dataset(parsed)
      if table_name then meta.table_name = table_name end
      if layout and not layout.schema then
        layout.schema = statement.extract_table_schema(
          deps.is_visual and table.concat(vim.list_slice(deps.buf_lines, math.min(deps.vis_start, deps.vis_end), math.max(deps.vis_start, deps.vis_end)), " ")
          or deps.buf_content)
      end
      sql_buffer.render_dataset(lines, meta, {
        exec_seq = deps.current_seq,
        layout = layout,
        original_sql = deps.buf_content,
        src_file = deps.src_file,
        src_buf = deps.src_buf,
      })

      -- The envelope verdict counts too: `has_error` is set from each event's
      -- `status`, so a failure whose text arrived empty would still be a
      -- failure. Reading only `results[1].error` is what painted a green ✓
      -- beside a statement the server rejected silently.
      local has_err, err_text = classify_result(results[1])
      if not has_err and parsed.has_error == true then
        has_err, err_text = true, verdict.UNEXPLAINED_FAILURE
      end
      if has_err then
        deps.entry.error = true
        state.last_error = {
          message = err_text,
          sql = deps.buf_content or "",
          connection = parsed.connection,
          database = parsed.database,
          at = os.time(),
        }
      end
      local result_line = deps.first_line
      if has_err then
        indicators.set_indicator(deps.src_buf, result_line - 1, "error")
      else
        indicators.set_indicator(deps.src_buf, result_line - 1, "success",
          util.finite_number(parsed.latency_ms, nil))
      end
    end

    -- Refresh DB browser tree for the connection/database used
    local db_browser = require("poste-db.db_browser.init")
    if db_browser.is_open() and parsed.connection then
      -- The envelope carries the resolved URL; tree nodes are keyed by the
      -- connection NAME, so matching the URL against node.name never hit and
      -- the tree stayed stale after DDL. Prefer the name the runner resolved.
      local conn_name = deps.connection_name
      if not conn_name then
        local ok_c, connections = pcall(require, "poste-db.connections")
        conn_name = ok_c and connections.name_for_url(parsed.connection) or nil
      end
      db_browser.refresh_by_conn(conn_name or parsed.connection, parsed.database)
    end
  end)
  if not ok_cb then
    state.log("ERROR", "SQL on_response error: " .. tostring(err_cb))
    notify.error("SQL execution error: " .. tostring(err_cb))
  end
end

--- Handle an executor-level failure (transport errors, dead sessions):
--- record for the AI chat's "ask about this error", surface, log.
--- @param message string
--- @param parsed table|nil parsed response (session on_sql_error path) — its
---   dialect is the only reliable source here; state.context has no dialect field.
function M.handle_error(deps, message, parsed)
  state.log("ERROR", "SQL execution failed: " .. message)
  vim.schedule(function()
    if deps.current_seq < deps.get_exec_seq() then return end
    deps.entry.error = true
    -- Buffer-independent half first: `last_error` is what the AI chat's
    -- "ask about this error" action sends, and it must survive the buffer
    -- being gone. `resolve_full_context` raises "Invalid buffer id" on a
    -- deleted buffer (the DDL branch above guards the same call), which used
    -- to abort the whole scheduled callback — no last_error, no ✘ indicator,
    -- no error panel, just an "Error executing vim.schedule lua callback".
    local err_ctx = {}
    if deps.src_buf and vim.api.nvim_buf_is_valid(deps.src_buf) then
      err_ctx = require("poste-db.context").resolve_full_context(deps.src_buf, #deps.buf_lines) or {}
    end
    state.last_error = {
      message = tostring(message),
      sql = deps.stmt_sql_raw or deps.buf_content,
      connection = err_ctx.connection,
      database = err_ctx.database,
      at = os.time(),
    }
    if not (deps.src_buf and vim.api.nvim_buf_is_valid(deps.src_buf)) then
      -- Nothing left to paint: the panel and indicator belong to a buffer the
      -- user already closed. The notify is transport-only, so keep it.
      if type(parsed) ~= "table" then
        notify.error(message)
      end
      return
    end
    indicators.set_indicator(deps.src_buf, deps.block_result_line, "error")
    -- A table here is the session transport's per-statement SQL error; nil or
    -- a string is a transport failure (binary missing, refused start, dead
    -- session, non-zero exit). A SQL failure reports through the panel on
    -- either transport — the error tab and ✘ indicator below — so the notify
    -- stays transport-only: the same failure should not behave differently
    -- because of which transport happened to serve it.
    if type(parsed) ~= "table" then
      notify.error(message)
    end
    local lines = sql_format.format_error(message, state.context.connection or "")
    sql_buffer.render_dataset(lines, { type = "error" })
  end)
end

return M
