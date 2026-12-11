
local sql_state = require("poste-db.state")
local core_util = require("poste-db.util")

local M = {}

function M.get_dialect(node, root_nodes)
  if node.meta and node.meta.dialect then return node.meta.dialect end
  local conn_name = node.meta and node.meta.connection or sql_state.db_browser.connection
  return M.connection_dialect(conn_name, root_nodes)
end

--- Dialect of the connection named `conn_name` in the current tree, falling
--- back to "postgres". The ONE walk-roots-by-name lookup; start_copy and the
--- yank keymap used to carry private copies (one of which matched a TABLE
--- whose name happened to equal a connection's name and took the wrong
--- root's dialect).
function M.connection_dialect(conn_name, root_nodes)
  for _, root in ipairs(root_nodes or {}) do
    if root.name == conn_name then
      return root.meta and root.meta.dialect or "postgres"
    end
  end
  return "postgres"
end

function M.get_connection(node)
  if node.node_type == "connection" then return node.name end
  return node.meta and node.meta.connection or sql_state.db_browser.connection
end

--- The search root for an operation launched from `source_buf`: same "real
--- file buffer, else cwd" rule as connections.toml discovery, so a browser
--- opened over another project's SQL file looks in that project.
function M.get_search_dir(source_buf)
  return core_util.get_search_dir(source_buf)
end

function M.find_table_node(line_to_node, start_idx)
  for i = start_idx, 1, -1 do
    local n = line_to_node[i]
    if n and n.node_type == "table" then return n end
    if n and (n.node_type == "database" or n.node_type == "schema" or n.node_type == "connection") then break end
  end
  return nil
end

--- First child of `node` with `node_type` and `name`, or nil.
--- @param node table|nil
--- @param node_type string
--- @param name string|nil
--- @return table|nil
function M.find_child(node, node_type, name)
  for _, child in ipairs(node and node.children or {}) do
    if child.node_type == node_type and child.name == name then
      return child
    end
  end
  return nil
end

--- Find a top-level connection node by name in a loaded root list.
--- @param root_nodes table[]
--- @param name string
--- @return table|nil
function M.find_connection(root_nodes, name)
  return M.find_child({ children = root_nodes }, "connection", name)
end

--- Move the browser cursor to `node`'s rendered line. Call after render_tree(),
--- which rebuilds line_to_node.
--- @param node table
--- @param line_to_node table[]
--- @param browser_win number|nil
--- @param header_lines number
--- @return boolean moved
function M.position_node(node, line_to_node, browser_win, header_lines)
  for i, n in ipairs(line_to_node) do
    if n == node then
      if browser_win and vim.api.nvim_win_is_valid(browser_win) then
        vim.api.nvim_set_current_win(browser_win)
        local buf = vim.api.nvim_win_get_buf(browser_win)
        local last = vim.api.nvim_buf_line_count(buf)
        vim.api.nvim_win_set_cursor(browser_win, { math.min(i + header_lines, last), 0 })
      end
      return true
    end
  end
  return false
end

--- Sync line_to_node with a freshly rendered line map, in place so every
--- holder of the table sees the same content. Entries past the new map are
--- dropped: a collapsed tree is shorter than the one it replaced, and the
--- leftover tail kept nodes that are no longer on any line.
function M.set_line_map(line_to_node, new_map)
  for i = 1, math.max(#line_to_node, #(new_map or {})) do
    line_to_node[i] = new_map and new_map[i] or nil
  end
end

--- Re-render the browser tree from `context` and sync the line map.
--- `context.update_statusline`, when the caller provides it, repaints the
--- statusline after every render so refresh_subtree's intermediate paints
--- stay as truthful as the caller's own.
function M.render_tree(context)
  local tree = require("poste-db.db_browser.tree")
  -- multi_select must ride along: without it the ▣ markers vanish while the
  -- selection itself stays active, so the view lies about what `p` will paste.
  local new_map = tree.render_tree(context.browser_buf, context.line_to_node,
    context.root_nodes, context.conn_label, context.multi_select)
  M.set_line_map(context.line_to_node, new_map)
  if context.update_statusline then context.update_statusline() end
end

--- Human-readable byte size ("12.3 kB", "4.00 MB", ...). Non-numbers pass
--- through unchanged.
function M.format_bytes(bytes)
  if type(bytes) ~= "number" then return tostring(bytes or "?") end
  if bytes >= 1073741824 then return string.format("%.2f GB", bytes / 1073741824) end
  if bytes >= 1048576 then return string.format("%.2f MB", bytes / 1048576) end
  if bytes >= 1024 then return string.format("%.2f kB", bytes / 1024) end
  return bytes .. " B"
end

--- Split `text` into chunks of at most `chunk_bytes` bytes without splitting
--- a UTF-8 character (the cut backs up over continuation bytes). Server error
--- text is user- and data-supplied and routinely CJK; the byte-chunk loops it
--- replaced split glyphs and put U+FFFD replacement characters into the copy/
--- drop summary dialogs. Empty text wraps to no chunks, like the byte loop.
function M.wrap_utf8(text, chunk_bytes)
  local chunks = {}
  local pos = 1
  while pos <= #text do
    local chunk = core_util.utf8_safe_cut(text:sub(pos), chunk_bytes)
    if chunk == "" then
      -- A budget smaller than one character: keep that character whole
      -- rather than loop forever on an empty cut.
      chunk = text:sub(pos, pos + core_util.utf8_char_bytes(text:byte(pos)) - 1)
    end
    chunks[#chunks + 1] = chunk
    pos = pos + #chunk
  end
  return chunks
end

--- Invalidate `target_node` up to its `node_type` ancestor, then reload that
--- ancestor's children and re-render. Shared by every tree-refresh dance.
function M.refresh_subtree(target_node, context, node_type, search_dir)
  local parent = target_node
  while parent and parent.node_type ~= node_type do
    parent = parent.parent
  end
  if not parent then return end

  parent.children = nil
  parent.expanded = false
  parent.loading = true

  M.render_tree(context)

  local async = require("poste-db.db_browser.async")
  async.fetch_children(parent, function()
    parent.expanded = true
    vim.schedule(function()
      M.render_tree(context)
    end)
  end, search_dir or vim.fn.getcwd())
end

--- Drop the schema caches after browser-side DDL. The browser executes
--- outside the SQL runner's response hook, so without this completion keeps
--- offering dropped tables (and misses created ones). `conn_name` is the
--- connection the DDL ran on: the browser window is focused during DDL, so
--- letting clear_cache resolve "the current connection" from the live buffer
--- found nothing (or a different connection) and the cache survived.
---
--- Semantic diagnostics caches the same introspected schema, so it is
--- invalidated in the same call (every database of that connection — the
--- browser DDL helpers do not always know the database). Before this, a table
--- dropped from the browser stayed "known" to diagnostics until some later
--- SQL response happened to invalidate it.
function M.invalidate_completion_cache(conn_name)
  pcall(function()
    require("poste-db.schema_cache").invalidate(conn_name, nil)
  end)
end

--- Execute a DDL statement through exec_run, report the outcome, and refresh
--- the affected browser subtree. Shared by the create-schema / create-database
--- dialogs.
---
--- opts: { success_msg, fail_prefix, pending_msg, database?, target_node?, node_type }
function M.run_ddl_and_refresh(sql, conn_name, context, opts)
  local notify = require("poste-db.db_browser.notify")
  notify.info(opts.pending_msg)

  local connections = require("poste-db.connections")
  local url, err = connections.resolve_connection_url(conn_name)
  if not url then
    notify.error(opts.fail_prefix .. " failed: " .. (err or "unknown"))
    return
  end

  local exec_run = require("poste-db.exec_run")
  local job_id = exec_run.run_async(sql, {
    conn_url = url,
    database = opts.database or nil,
    mode = "greedy",
    log_source = "browser",
    log_extra = { connection = conn_name },
  }, {
    on_response = function(resp)
      local ok_body, body = pcall(vim.json.decode, resp.body or "{}")
      if not ok_body or type(body) ~= "table" then
        body = {}
      end
      -- verdict.error_text normalizes the non-string family (JSON null is the
      -- truthy vim.NIL userdata — table.concat would raise on it).
      local verdict = require("poste-db.verdict")
      local errors = {}
      for _, result in ipairs(core_util.list(body.results)) do
        local text = verdict.error_text(core_util.result_entry(result).error)
        if text then
          table.insert(errors, text)
        end
      end
      if resp.has_error or body.has_error or #errors > 0 then
        local msg = table.concat(errors, "\n")
        if msg == "" then msg = "Unknown SQL error" end
        notify.error(opts.fail_prefix .. " failed:\n" .. msg)
      else
        notify.info(opts.success_msg)
        M.invalidate_completion_cache(conn_name)
      end
      M.refresh_subtree(opts.target_node, context, opts.node_type)
    end,
    on_error = function(message)
      notify.error(opts.fail_prefix .. " failed: " .. message)
      -- refresh_subtree already cleared the target's children and set loading:
      -- without a re-fetch here a transport failure (binary gone, spawn
      -- refused — reported once via on_error) leaves the node stuck showing
      -- the loading marker with no children until a manual refresh.
      M.refresh_subtree(opts.target_node, context, opts.node_type)
    end,
  })

  if not job_id or job_id <= 0 then
    notify.error(opts.fail_prefix .. ": failed to start poste process")
  end
end

return M
