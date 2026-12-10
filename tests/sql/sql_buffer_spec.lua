local buffer = require("poste-db.buffer")
local D = require("poste-db.dataset")

describe("buffer header test helpers", function()
  before_each(function()
    buffer._test.reset()
  end)

  it("stores header text and header index", function()
    buffer._test.set_header("│ id │ name │")
    local tab = D.tabs[1]
    assert.is_not_nil(tab)
    assert.equals("│ id │ name │", tab.header_text)
    assert.same({ 3, 10, 19 }, vim.tbl_map(function(entry) return entry.bs end,
      vim.tbl_filter(function(entry) return entry.sep end, tab.header_index)))
  end)

  it("clears tab state on reset", function()
    buffer._test.create_tab(1, { header_text = "header", header_index = { 1 } })
    buffer._test.reset()

    assert.equals(0, buffer._test.tab_count())
    assert.equals(0, buffer._test.active_tab_idx())
    assert.is_nil(D.T())
  end)

  it("normalizes resultset header and padding", function()
    local tab = buffer._test.create_tab(1)
    local padded, out_meta = buffer._test.normalize_rendered_page(tab, {
      "┌────┐",
      "│ id │",
      "├────┤",
      "│ 1  │",
      "└────┘",
    }, {
      type = "resultset",
      header_line = 2,
      data_start_line = 4,
      data_end_line = 4,
      row_count = 1,
    })

    assert.equals("", padded[1])
    assert.equals("  │ 1  │", padded[#padded])
    assert.equals(2, out_meta.data_start_line)
    assert.equals(2, out_meta.data_end_line)
    assert.equals("│ id │", tab.header_text)
  end)

  it("normalizes non-resultset lines without inserting header padding", function()
    local tab = buffer._test.create_tab(1)
    tab.header_text = "│ stale │"
    tab.header_index = { 1 }
    local padded, out_meta = buffer._test.normalize_rendered_page(tab, {
      "hello",
      "world",
    }, { type = "raw" })

    assert.same({ "  hello", "  world" }, padded)
    assert.equals("raw", out_meta.type)
    assert.is_nil(tab.header_text, "an error/affected page must drop the old header float")
    assert.is_nil(tab.header_index)
  end)
end)

describe("buffer error rendering", function()
  before_each(function()
    buffer._test.reset()
    if D.dataset_window and vim.api.nvim_win_is_valid(D.dataset_window) then
      pcall(vim.api.nvim_win_close, D.dataset_window, true)
    end
    D.dataset_window = nil
    D.dataset_tabpage = nil
  end)

  it("keeps the error buffer displayed after the BufLeave guard fires", function()
    -- Render a resultset first so the dataset window + BufLeave autocmd exist
    buffer.render_dataset({ "id", "1" }, {
      type = "resultset",
      row_count = 1,
      columns = { { name = "id" } },
      data_start_line = 1,
    }, { layout = { rows = {}, columns = { { name = "id" } } } })
    assert.equals("poste://dataset", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(D.dataset_window)))

    -- Render an error; the BufLeave guard must NOT yank the window back
    -- to the dataset buffer and hide the error.
    buffer.render_dataset({ "", "  ✗ SQL Error", "" }, { type = "error" })
    assert.equals("poste://error", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(D.dataset_window)))

    -- Let the scheduled BufLeave callback run
    vim.wait(50, function() return false end)
    assert.equals("poste://error", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(D.dataset_window)))
  end)

  it("replaces the row source when a tab is reused for a new result", function()
    -- an edit-commit refresh re-renders the same tab; keeping the first
    -- result's rows made sort/filter/preview and the DML WHERE clause read
    -- the previous result
    local first = { { 1 }, { 2 } }
    local second = { { 10 }, { 20 }, { 30 } }
    buffer.render_dataset({ "n", "1", "2" }, {
      type = "resultset",
      row_count = 2,
      columns = { { name = "n" } },
      data_start_line = 1,
    }, { layout = { rows = first, columns = { { name = "n" } } } })
    assert.equals(first, D.T().rows_source)

    buffer.render_dataset({ "n", "10", "20", "30" }, {
      type = "resultset",
      row_count = 3,
      columns = { { name = "n" } },
      data_start_line = 1,
    }, {
      keep_tabs = true,
      layout = { rows = second, columns = { { name = "n" } } },
      data = { type = "resultset", results = { { columns = { { name = "n" } }, rows = second } } },
    })

    assert.equals(second, D.T().rows_source)
  end)

  it("counts pages over the rows it fetched, not just the first page", function()
    -- meta.row_count is the first rendered page (50): paging from it made a
    -- 250-row result advertise a single page
    local rows = {}
    for i = 1, 250 do rows[i] = { i } end
    local fmt = require("poste-db.format")
    local lines, meta, layout = fmt.format_dataset({
      body = vim.json.encode({
        type = "resultset", total_rows = 250,
        results = { { columns = { { name = "n", type = "int" } }, rows = rows } },
      }),
    })
    buffer.render_dataset(lines, meta, { layout = layout })
    assert.equals(5, D.T().num_pages)
    assert.equals(50, D.T().page_size)
  end)

  it("renders an error tab into the error buffer when switching to it", function()
    -- Two tabs on one request: a resultset and an error. Tab 1 must stay a
    -- resultset so the switch has something to come back to.
    buffer.render_dataset({ "id", "1" }, {
      type = "resultset",
      row_count = 1,
      columns = { { name = "id" } },
      data_start_line = 1,
    }, { layout = { rows = {}, columns = { { name = "id" } } } })
    buffer.render_dataset({ "", "  ✗ SQL Error", "" }, { type = "error" }, {
      tab_index = 2,
      keep_tabs = true,
    })
    assert.equals("poste://error", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(D.dataset_window)))

    -- Switch back to the resultset, then forward onto the error tab. The
    -- switch path used to write the error text into the dataset buffer and
    -- point the window at it, so the error never became visible.
    buffer.prev_tab()
    assert.equals("poste://dataset", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(D.dataset_window)))

    buffer.next_tab()
    assert.equals("poste://error", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(D.dataset_window)))
    -- Match on content, not indentation: normalize_rendered_page re-indents.
    local function shows_error(buf)
      for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find("SQL Error", 1, true) then return true end
      end
      return false
    end
    assert.is_true(shows_error(buffer.get_error_buffer()))
    -- The resultset buffer must not have been overwritten by the error text.
    assert.is_false(shows_error(buffer.get_dataset_buffer()))
  end)
end)

describe("buffer autocmd lifecycle", function()
  before_each(function()
    buffer._test.reset()
    if D.dataset_window and vim.api.nvim_win_is_valid(D.dataset_window) then
      pcall(vim.api.nvim_win_close, D.dataset_window, true)
    end
    D.dataset_window = nil
    D.dataset_tabpage = nil
  end)

  after_each(function()
    buffer.close()
    buffer._test.reset()
  end)

  local function render_resultset()
    buffer.render_dataset({ "id", "1" }, {
      type = "resultset",
      row_count = 1,
      columns = { { name = "id" } },
      data_start_line = 1,
    }, { layout = { rows = {}, columns = { { name = "id" } } } })
  end

  it("rotates global autocmds instead of accumulating them per render", function()
    render_resultset()
    local resized_after_first = #vim.api.nvim_get_autocmds({ event = "VimResized" })
    local winclose_after_first = #vim.api.nvim_get_autocmds({ event = "WinClosed" })
    assert.is_true(resized_after_first > 0, "render registers a VimResized autocmd")

    render_resultset()
    render_resultset()
    assert.equals(resized_after_first, #vim.api.nvim_get_autocmds({ event = "VimResized" }),
      "VimResized must be deleted before re-registration")
    assert.equals(winclose_after_first, #vim.api.nvim_get_autocmds({ event = "WinClosed" }),
      "WinClosed must be deleted before re-registration")
  end)

  it("deletes the global autocmds on close", function()
    render_resultset()
    local resized_before = #vim.api.nvim_get_autocmds({ event = "VimResized" })
    local winclose_before = #vim.api.nvim_get_autocmds({ event = "WinClosed" })

    buffer.close()
    assert.equals(resized_before - 1, #vim.api.nvim_get_autocmds({ event = "VimResized" }))
    assert.equals(winclose_before - 1, #vim.api.nvim_get_autocmds({ event = "WinClosed" }))
  end)
end)

describe("buffer dataset store normalization", function()
  before_each(function()
    buffer._test.reset()
  end)

  after_each(function()
    buffer.close()
    buffer._test.reset()
  end)

  it("normalizes results, columns, rows and row elements at the store", function()
    -- The store is the one seam every nav/sort/filter reader shares, so the
    -- armor belongs here: a decoded `"results": [null]`, `"rows": 42` or a
    -- `rows: [null]` element otherwise raised as `#rows` / `res.rows[i][j]`.
    local state = require("poste-db.state")
    state.last_response = { body = vim.json.encode({
      type = "resultset",
      results = {
        vim.NIL,
        { columns = vim.NIL, rows = 42 },
        { columns = { { name = "id" } }, rows = { vim.NIL, { 1 } } },
      },
    }) }
    buffer.render_dataset({ "id", "1" }, {
      type = "resultset", row_count = 1, columns = { { name = "id" } }, data_start_line = 1,
    }, { layout = { rows = {}, columns = { { name = "id" } } } })

    local data = D.T().data
    assert.are.equal(3, #data.results)
    for _, res in ipairs(data.results) do
      assert.is_table(res)
      assert.is_table(res.columns)
      assert.is_table(res.rows)
      for _, row in ipairs(res.rows) do assert.is_table(row) end
    end
    assert.same({}, data.results[1].rows)
    assert.are.equal("id", data.results[3].columns[1].name)
    state.last_response = nil
  end)
end)
