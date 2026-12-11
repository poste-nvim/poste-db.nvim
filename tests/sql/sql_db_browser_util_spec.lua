--- db_browser/util.run_ddl_and_refresh: refresh_subtree clears the target's
--- children and sets its loading marker BEFORE the job starts, so a transport
--- failure reported once via on_error must re-fetch the subtree too — a
--- notify-only failure used to leave the node stuck on the loading marker
--- with no children until a manual refresh.
local exec_cbs = nil
package.loaded["poste-db.connections"] = {
  resolve_connection_url = function() return "pg://u:pw@h/db", nil end,
}
package.loaded["poste-db.exec_run"] = {
  run_async = function(_sql, _opts, cbs)
    exec_cbs = cbs
    return 42
  end,
}

package.loaded["poste-db.db_browser.util"] = nil
local util = require("poste-db.db_browser.util")

describe("db_browser util run_ddl_and_refresh", function()
  local saved_notify, saved_refresh, refresh_calls

  before_each(function()
    exec_cbs = nil
    refresh_calls = 0
    saved_notify = vim.notify
    vim.notify = function() end
    saved_refresh = util.refresh_subtree
    util.refresh_subtree = function() refresh_calls = refresh_calls + 1 end
  end)

  after_each(function()
    vim.notify = saved_notify
    util.refresh_subtree = saved_refresh
  end)

  local context = { source_buf = 1 }

  it("refreshes the subtree on a transport failure, not only on a response", function()
    util.run_ddl_and_refresh("CREATE TABLE t (id INT)", "pg-main", context, {
      success_msg = "created",
      fail_prefix = "Create table",
    })
    assert.is_not_nil(exec_cbs, "the DDL job must have been started")

    exec_cbs.on_error("poste binary vanished")
    assert.equals(1, refresh_calls, "on_error must re-fetch the cleared subtree")
  end)

  it("refreshes the subtree exactly once on an SQL failure", function()
    util.run_ddl_and_refresh("CREATE TABLE t (id INT)", "pg-main", context, {
      success_msg = "created",
      fail_prefix = "Create table",
    })
    exec_cbs.on_response({ has_error = true, body = "{}" })
    assert.equals(1, refresh_calls, "an SQL failure refreshes once via on_response")
  end)

  it("reads a null or non-table results list without raising", function()
    local notified = {}
    vim.notify = function(msg) notified[#notified + 1] = msg end
    util.run_ddl_and_refresh("CREATE TABLE t (id INT)", "pg-main", context, {
      success_msg = "created",
      fail_prefix = "Create table",
    })
    assert.has_no.errors(function()
      exec_cbs.on_response({ has_error = true, body = vim.json.encode({
        results = { vim.NIL, 42, { error = "boom" } },
      }) })
    end)
    assert.truthy(table.concat(notified, "\n"):find("boom", 1, true))
  end)
end)

describe("db_browser util navigation helpers", function()
  it("find_child matches both node type and name", function()
    local conn = { node_type = "connection", name = "c" }
    local table_node = { node_type = "table", name = "c" }
    local node = { children = { table_node, conn } }
    assert.equals(conn, util.find_child(node, "connection", "c"))
    assert.equals(table_node, util.find_child(node, "table", "c"))
    assert.is_nil(util.find_child(node, "table", "missing"))
    assert.is_nil(util.find_child(nil, "table", "c"))
  end)

  it("find_connection ignores a child whose name matches", function()
    local child = { node_type = "table", name = "pg" }
    local conn = { node_type = "connection", name = "pg" }
    assert.equals(conn, util.find_connection({ { children = { child } }, conn }, "pg"))
  end)

  it("position_node moves the browser cursor to the matched line", function()
    local target = { node_type = "table", name = "t" }
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "", "", "row", "target" })
    local win = vim.api.nvim_open_win(buf, true, {
      relative = "editor", width = 20, height = 4, row = 0, col = 0,
    })
    local ok = util.position_node(target, { {}, {}, {}, {}, target }, win, 3)
    assert.is_true(ok)
    assert.same({ 4, 0 }, vim.api.nvim_win_get_cursor(win))
    vim.api.nvim_win_close(win, true)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
