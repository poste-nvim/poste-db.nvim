-- set_indicator places a sign AND an end-of-line extmark. The sign column
-- dedupes itself per line (place_sign unplaces first), but an extmark is
-- additive, so a second call for the same buffer line stacked a second
-- latency on top of the first.
--
-- Two statements written on ONE line (`select 1; select 2;`) both map to the
-- same indicator line through response.stmt_indicator_line, so response.lua
-- really does call set_indicator twice for one line.
local indicators = require("poste-db.indicators")
local ns = vim.api.nvim_create_namespace(require("poste-db.constants").INDICATOR_NS_NAME)

local function virt_marks(buf)
  return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

describe("indicators.set_indicator placement", function()
  it("replaces the line's previous virtual text instead of stacking it", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "select 1; select 2;" })

    indicators.set_indicator(buf, 0, "success", 1500, nil)
    indicators.set_indicator(buf, 0, "success", 1500, nil)

    local marks = virt_marks(buf)
    assert.equals(1, #marks, "the second placement must replace the first")
    assert.same({ { " 1.50 s", "PosteLatency" } }, marks[1][4].virt_text)
    indicators.clear_all(buf)
  end)

  it("leaves neighbouring lines' virtual text intact", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "select 1;", "select 2;" })

    indicators.set_indicator(buf, 0, "success", 100, nil)
    indicators.set_indicator(buf, 1, "success", 200, nil)
    indicators.set_indicator(buf, 0, "success", 300, nil)

    local marks = virt_marks(buf)
    assert.equals(2, #marks)
    local by_line = {}
    for _, m in ipairs(marks) do by_line[m[2]] = m[4].virt_text end
    assert.same({ { " 300.00 ms", "PosteLatency" } }, by_line[0], "line 0 replaced")
    assert.same({ { " 200.00 ms", "PosteLatency" } }, by_line[1], "line 1 untouched")
    indicators.clear_all(buf)
  end)

  it("drops the virtual text when a later placement has no latency", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "select 1; select 2;" })

    indicators.set_indicator(buf, 0, "success", 1500, nil)
    indicators.set_indicator(buf, 0, "error", nil, nil)

    assert.equals(0, #virt_marks(buf), "an error with no latency leaves no stale latency")
    indicators.clear_all(buf)
  end)
end)
