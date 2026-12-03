local sort = require("poste-db.buffer.nav_sort")
local D = require("poste-db.dataset")

describe("buffer_nav_sort", function()
  it("cycles sort state and reset", function()
    local tab = { sort = nil }
    local next_sort, is_reset = sort.next_sort_state(tab, 2)
    assert.same({ col = 2, ascending = true }, next_sort)
    assert.is_false(is_reset)

    tab.sort = next_sort
    next_sort, is_reset = sort.next_sort_state(tab, 2)
    assert.same({ col = 2, ascending = false }, next_sort)
    assert.is_false(is_reset)

    tab.sort = next_sort
    next_sort, is_reset = sort.next_sort_state(tab, 2)
    assert.is_nil(next_sort)
    assert.is_true(is_reset)
  end)

  it("prepares current column sort payload", function()
    local saved_compute = D.compute_view_indices
    local saved_builder = sort.build_sort_render_payload
    local computed = false

    D.compute_view_indices = function(tab)
      computed = true
    end
    sort.build_sort_render_payload = function(tab, active_idx)
      return { "x" }, { type = "resultset" }, { keep_tabs = true, tab_index = active_idx }
    end

    local ok, err = pcall(function()
      local tab = { sort = nil }
      local data = { results = { { rows = { { 1 }, { 2 } } } } }
      local lines, meta, opts = sort.prepare_current_col_sort(tab, data, 3, 2)

      assert.is_true(computed)
      assert.same({ col = 2, ascending = true }, tab.sort)
      assert.same(data.results[1].rows, tab.rows_source)
      assert.same({ "x" }, lines)
      assert.same({ type = "resultset" }, meta)
      assert.same({ keep_tabs = true, tab_index = 3 }, opts)
    end)

    D.compute_view_indices = saved_compute
    sort.build_sort_render_payload = saved_builder
    assert.is_true(ok, err)
  end)

  it("renders the whole view when pagination is off", function()
    -- build_sort_render_payload used to pass tab.page_size (10) regardless of
    -- pagination, so sorting a 40-row result with paging off showed 10 rows.
    local format = require("poste-db.format")
    local rows = {}
    for i = 1, 40 do rows[i] = { i } end
    local data = {
      type = "resultset",
      results = { { columns = { { name = "id", type = "INT" } }, rows = rows } },
    }
    local _, _, layout = format.format_resultset(data)
    local tab = {
      data = data, layout = layout, rows_source = rows, page = 1, page_size = 10,
      pagination_enabled = false, sort = nil, row_number_mode = "source",
    }
    tab.view_indices = {}
    for i = 1, 40 do tab.view_indices[i] = i end

    local _, meta = sort.build_sort_render_payload(tab, 1)
    assert.equals(40, meta.row_count)
  end)
end)
