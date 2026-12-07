--- The two transports (one-shot exec-file and the persistent session) build
--- their response results and totals here. These specs pin the two rules the
--- builders used to carry separately: a caller's error fallback never taints a
--- clean event, and a rejected statement contributes neither rows nor a query
--- verdict.

local envelope = require("poste-db.sql_runner.envelope")

describe("envelope.result_from_event", function()
  it("does not attach the fallback to a clean event", function()
    local res = envelope.result_from_event({ status = "ok", affected_rows = 2 }, "unknown error")
    assert.is_nil(res.error)
    assert.is_nil(res.failed)
    assert.equals(2, res.affected_rows)
  end)

  it("uses the fallback only when a failed event names no error", function()
    local res = envelope.result_from_event({ status = "error" }, "unknown error")
    assert.equals("unknown error", res.error)
    assert.is_true(res.failed)

    local named = envelope.result_from_event({ status = "error", error = "boom" }, "unknown error")
    assert.equals("boom", named.error)
    assert.is_true(named.failed)
  end)

  it("drops a JSON-null echoed sql instead of keeping the userdata", function()
    local res = envelope.result_from_event({ status = "ok", sql = vim.NIL })
    assert.is_nil(res.sql)
  end)

  it("coerces non-finite counts so the body still encodes", function()
    local res = envelope.result_from_event({ status = "ok", row_count = 1e999, execution_time_ms = 1e999 })
    assert.equals(0, res.row_count)
    assert.equals(0, res.execution_time_ms)
  end)
end)

describe("envelope.totals", function()
  it("keeps a rejected statement's rows out of the affected total", function()
    local totals = envelope.totals({
      { affected_rows = 1, row_count = 0 },
      { affected_rows = 5, row_count = 0, failed = true, error = "no such table" },
    })
    assert.equals(1, totals.total_affected)
    assert.equals(1, totals.failed)
    assert.is_false(totals.is_query)
  end)

  it("treats an error-carrying result as not a resultset", function()
    local totals = envelope.totals({
      { columns = { { name = "a" } }, rows = {}, error = "syntax error" },
    })
    assert.is_false(totals.is_query)
    assert.equals(0, totals.total_rows)
  end)

  it("classifies an empty SELECT by its SQL shape", function()
    local totals = envelope.totals({ { row_count = 0, sql = "SELECT 1 WHERE false" } })
    assert.is_true(totals.is_query)
  end)
end)
