--- Regression: the dataset buffer shows one PAGE of the result set, so the row
--- under the cursor (visible 1..meta.row_count) and the row the edit
--- bookkeeping addresses (an index into layout.rows / rows_source) are only the
--- same number on page 1 of an unfiltered, unsorted view. Editor edits, DML
--- generation and edit highlights all speak SOURCE rows, and `meta.row_sources`
--- / `meta.row_numbers` are what translate between the two spaces.

local fmt = require("poste-db.format")
local dml = require("poste-db.dml")
local state = require("poste-db.state")

local function make_layout(n)
  local rows = {}
  for i = 1, n do rows[i] = { i, "v" .. i } end
  return {
    columns = {
      { name = "id", type = "int", ctype = "integer", primary_key = true },
      { name = "name", type = "text", ctype = "varchar" },
    },
    rows = rows,
    -- cell 1 is the row-number column, so widths and numeric flags are
    -- offset by one from `columns` (see plan_resultset_layout)
    col_widths = { 4, 6, 10 },
    numeric_cols = { false, true, false },
    total_rows = n,
    table_name = "users",
    schema = "",
  }
end

--- Split a rendered line into its trimmed cell texts, so the `#` column can be
--- told apart from a data column that happens to hold the same digits.
local function cells_of(line)
  local out = {}
  local sep = line:find("│")
  for cell in line:sub(sep):gmatch("([^│]+)") do
    out[#out + 1] = (cell:gsub("^%s+", ""):gsub("%s+$", ""))
  end
  return out
end

local function identity(n)
  local v = {}
  for i = 1, n do v[i] = i end
  return v
end

describe("format row-index mapping", function()
  local layout, view

  before_each(function()
    layout = make_layout(60)
    view = identity(60)
  end)

  it("maps a paged page-2 row to its source index", function()
    local _, meta = fmt.render_page(layout, 2, 50)
    assert.equals(4, meta.data_start_line)
    assert.equals(10, meta.row_count)
    assert.equals(51, fmt.source_row_of(meta, 1))
    assert.equals(60, fmt.source_row_of(meta, 10))
    assert.equals(1, fmt.visible_row_of(meta, 51))
    assert.is_nil(fmt.visible_row_of(meta, 5), "a row on page 1 is off this page")
    assert.equals(51, fmt.row_number_of(meta, 1))
  end)

  it("maps a sorted view through view_indices", function()
    local sorted = {}
    for i = 1, 60 do sorted[i] = 61 - i end -- descending
    local _, meta = fmt.render_view(layout, sorted, 1, 50)
    assert.equals(60, fmt.source_row_of(meta, 1))
    assert.equals(11, fmt.source_row_of(meta, 50))
    assert.equals(1, fmt.visible_row_of(meta, 60))
    assert.is_nil(fmt.visible_row_of(meta, 10), "not rendered on page 1")
  end)

  it("keeps the displayed # column and the source index separate", function()
    local _, src_meta = fmt.render_view(layout, view, 1, 50, { row_number_mode = "source" })
    assert.equals(1, fmt.source_row_of(src_meta, 1))
    assert.equals(1, fmt.row_number_of(src_meta, 1))

    local _, view_meta = fmt.render_view(layout, { 60, 59 }, 1, 50,
      { row_number_mode = "view" })
    assert.equals(60, fmt.source_row_of(view_meta, 1), "data still comes from row 60")
    assert.equals(1, fmt.row_number_of(view_meta, 1), "but the # column shows its screen position")
  end)

  it("maps identity when the meta carries no bookkeeping", function()
    local meta = { type = "resultset", row_count = 5 }
    assert.equals(3, fmt.source_row_of(meta, 3))
    assert.equals(3, fmt.visible_row_of(meta, 3))
    assert.equals(3, fmt.row_number_of(meta, 3))
  end)
end)

describe("editor edits address source rows", function()
  local dataset, nav
  local buf, tab

  local function install_tab(page, view_indices, row_number_mode, n)
    n = n or 60
    local layout = make_layout(n)
    local lines, meta = fmt.render_view(layout, view_indices, page, 50,
      { row_number_mode = row_number_mode })
    local padded = {}
    for i, line in ipairs(lines) do padded[i] = "  " .. line end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, padded)
    tab = {
      data = { type = "resultset", results = { {
        columns = layout.columns, rows = layout.rows, row_count = #layout.rows,
      } } },
      layout = layout,
      rows_source = layout.rows,
      view_indices = view_indices,
      page = page,
      page_size = 50,
      num_pages = math.ceil(n / 50),
      -- The fixture is a two-page view, so paging is on; leaving this nil made
      -- the tab "pagination off" for every paging decision that reads it.
      pagination_enabled = true,
      padded = padded,
      meta = meta,
      original_sql = "select * from users",
    }
    dataset.tabs = { [1] = tab }
    dataset.active_tab_idx = 1
    return tab
  end

  before_each(function()
    package.loaded["poste-db.editor.column"] = {
      ensure_primary_key = function() return true end,
    }
    dataset = require("poste-db.dataset")
    nav = require("poste-db.editor.nav")
    buf = vim.api.nvim_create_buf(false, true)
    dataset.dataset_buffer = buf
    dataset.dataset_window = nil
  end)

  after_each(function()
    vim.api.nvim_buf_delete(buf, { force = true })
    dataset.dataset_buffer = nil
    dataset.dataset_window = nil
    dataset.tabs = {}
    dataset.active_tab_idx = 1
    state.cell.row, state.cell.col = 1, 1
    vim.ui.input = nil
  end)

  it("records a cell edit against the source row and re-renders its line", function()
    install_tab(2, identity(60))
    local seen
    vim.ui.input = function(_, cb) seen = cb; end
    state.cell.row, state.cell.col = 1, 2 -- visible row 1 of page 2 = source 51
    nav.edit_cell()
    -- the text editor prompts asynchronously; drive the callback
    seen("edited")

    local es = tab.edit_state
    assert.is_true(es.modified_cells["51:2"] ~= nil,
      "edit_state is keyed by source row, which is what dml.generate_dml reads")
    assert.equals("edited", tab.layout.rows[51][2])
    assert.equals("edited", tab.rows_source[51][2])
    assert.equals("v50", tab.layout.rows[50][2], "the row that visible index 1 names on page 1")

    -- the buffer line for the edited row is page 2 / visible 1
    local line = vim.api.nvim_buf_get_lines(buf, tab.meta.data_start_line - 1,
      tab.meta.data_start_line, false)[1]
    local cells = cells_of(line)
    assert.equals("edited", cells[3])
    assert.equals("51", cells[1], "the # column keeps the row number it displayed")

    local stmts = dml.generate_dml(es, tab, "postgres")
    assert.equals(1, #stmts)
    assert.equals('UPDATE "users" SET "name" = \'edited\' WHERE "id" = 51;', stmts[1].sql)
  end)

  it("deletes the row on screen, not the row its page position names", function()
    install_tab(2, identity(60))
    state.cell.row, state.cell.col = 1, 1
    nav.delete_row()

    local es = tab.edit_state
    assert.is_true(es.deleted_rows[51])
    assert.is_nil(es.deleted_rows[1])

    local stmts = dml.generate_dml(es, tab, "postgres")
    assert.equals(1, #stmts)
    assert.equals('DELETE FROM "users" WHERE "id" = 51;', stmts[1].sql)
  end)

  it("deletes the right row through a sorted view", function()
    local sorted = {}
    for i = 1, 60 do sorted[i] = 61 - i end
    install_tab(2, sorted)
    state.cell.row, state.cell.col = 1, 1
    nav.delete_row()

    -- page 2 of a descending view holds view positions 51..60, i.e. source
    -- rows 10..1, so the top row on screen is source row 10
    assert.is_true(tab.edit_state.deleted_rows[10])
    local stmts = dml.generate_dml(tab.edit_state, tab, "postgres")
    assert.equals('DELETE FROM "users" WHERE "id" = 10;', stmts[1].sql)
  end)

  it("highlights edited lines by source row", function()
    local ns_edit = vim.api.nvim_create_namespace("poste_db_dataset_edit")
    install_tab(2, identity(60))
    local es = require("poste-db.editor.cell").create_edit_state()
    es.dirty = true
    es.deleted_rows[51] = true
    es.modified_cells["52:2"] = { col = 2, old_val = "v52", new_val = "x" }
    es.deleted_rows[7] = true -- source row off this page: no line to mark
    tab.edit_state = es

    require("poste-db.highlights").apply_edit_highlights(buf, tab)
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns_edit, 0, -1, {})
    local lines = {}
    for _, mark in ipairs(marks) do lines[mark[2] + 1] = true end
    assert.is_true(lines[tab.meta.data_start_line], "deleted source row 51 is page 2 line 1")
    assert.is_true(lines[tab.meta.data_start_line + 1], "modified source row 52")
    assert.equals(2, #marks, "the off-page source row 7 marks nothing")
  end)

  it("queues an inserted row without touching the sql namespace", function()
    -- the cursor-move block read `state.sql.cell`, a nesting left over from the
    -- old shared state shim; state.cell is the real one, so this used to error
    install_tab(2, identity(60))
    local ok, err = pcall(nav.insert_row)
    assert.is_true(ok, err)
    assert.equals(61, #tab.layout.rows)
    local added = tab.edit_state.added_rows[1]
    assert.equals(61, added.row_idx, "tracked by source index")
    assert.equals(11, state.cell.row, "the new row is visible 11 of page 2")
  end)

  it("jumps to the page that holds the row it appended", function()
    -- The row lands at the END of the table, which is only the page on screen
    -- when the result does not paginate: without the jump the re-render drew
    -- page 1 again, `visible` was nil, and the row was nowhere in sight.
    install_tab(1, identity(60))
    tab.pagination_enabled = true
    nav.insert_row()
    assert.equals(61, #tab.layout.rows)
    assert.equals(2, tab.page, "the appended row lives on page 2")
    assert.equals(11, state.cell.row, "cursor follows it there")
  end)

  it("keeps a pagination-off dataset whole after an insert", function()
    -- `render_page(layout, page, tab.page_size)` cut the view down to the
    -- first page: `o` on a long table left most of it off the screen.
    install_tab(1, identity(60))
    tab.pagination_enabled = false
    nav.insert_row()
    assert.equals(61, #tab.layout.rows)
    assert.equals(61, tab.layout.total_rows, "the paging count follows the row set")
    assert.equals(61, tab.meta.row_count, "the rendered page holds every row")
    assert.equals(61, state.cell.row, "cursor on the appended row")
  end)

  ---------------------------------------------------------------------------
  -- The editor's re-render used to read `layout.rows` directly, ignoring
  -- `view_indices`: `o` or `dd` on a sorted or filtered dataset snapped the
  -- screen back to table order, and the queued row — not in the view — was
  -- drawn nowhere. (Round-5 audit §5, "not done".)
  ---------------------------------------------------------------------------
  local function descending(n)
    local v = {}
    for i = 1, n do v[i] = n + 1 - i end
    return v
  end

  local function first_data_cells()
    local line = vim.api.nvim_buf_get_lines(buf, tab.meta.data_start_line - 1,
      tab.meta.data_start_line, false)[1]
    return cells_of(line)
  end

  it("appends an inserted row at the end of a sorted view and keeps the order", function()
    install_tab(2, descending(60))
    nav.insert_row()

    assert.equals(61, #tab.view_indices, "the queued row joined the view")
    assert.equals(61, tab.view_indices[61], "at its end")
    assert.equals(2, tab.page)
    assert.equals(11, tab.meta.row_count, "page 2 holds view positions 51..61")
    -- page 2 of a descending view starts at source row 10; the old render
    -- drew layout rows 51..60 here, i.e. the table order
    assert.equals("10", first_data_cells()[1])
    assert.equals(11, state.cell.row, "cursor on the appended row")
    local last = vim.api.nvim_buf_get_lines(buf, tab.meta.data_start_line + 9,
      tab.meta.data_start_line + 10, false)[1]
    local cells = cells_of(last)
    assert.equals("61", cells[1], "the # column shows the new row's source index")
    assert.equals("<auto>", cells[2], "and its auto primary key (format spells [Auto] as <auto>)")
  end)

  it("moves num_pages with the row set", function()
    -- A 50-row set fits one page; the appended row opens a second one. The
    -- old re-render never recomputed the count, so the winbar said P:2/1 and
    -- `L` thought there was nowhere to go.
    install_tab(1, identity(50), nil, 50)
    assert.equals(1, tab.num_pages)
    nav.insert_row()
    assert.equals(2, tab.page)
    assert.equals(2, tab.num_pages)
  end)

  it("cancels a queued insert through a sorted view and keeps the view intact", function()
    install_tab(2, descending(60))
    nav.insert_row()
    state.cell.row, state.cell.col = 11, 1 -- the queued row (where insert left the cursor)
    nav.delete_row()

    assert.equals(60, #tab.layout.rows)
    assert.equals(60, #tab.view_indices, "the cancelled row left the view")
    assert.equals(10, tab.view_indices[51])
    assert.equals(1, tab.view_indices[60], "the descending order survived")
    assert.equals(10, tab.meta.row_count)
    assert.equals("10", first_data_cells()[1])
    assert.is_nil(tab.edit_state.deleted_rows[51],
      "no real row was marked deleted in place of the queued one")
    assert.is_false(tab.edit_state.dirty)
  end)

  it("shifts the later view indices when an earlier queued row is cancelled", function()
    install_tab(2, descending(60))
    nav.insert_row() -- source 61, view position 61
    nav.insert_row() -- source 62, view position 62
    -- give the second row a name so the survivor can be told apart
    local answer
    vim.ui.input = function(_, cb) answer = cb end
    state.cell.row, state.cell.col = 12, 2
    nav.edit_cell()
    answer("second")
    assert.equals("second", tab.layout.rows[62][2])

    state.cell.row, state.cell.col = 11, 1 -- the first queued row
    nav.delete_row()

    assert.equals(61, #tab.layout.rows)
    assert.equals("second", tab.layout.rows[61][2], "the survivor moved down one slot")
    assert.equals(61, #tab.view_indices)
    assert.equals(61, tab.view_indices[61], "and so did its view entry")
    assert.equals(1, #tab.edit_state.added_rows)
    assert.equals(61, tab.edit_state.added_rows[1].row_idx)
    assert.equals(11, tab.meta.row_count)
  end)

  it("refuses every edit while the tab's commit is in flight", function()
    -- edit_commit marks the tab for the flight; its completion resets the
    -- tab's edit_state and refreshes the rows, so an edit made meanwhile was
    -- wiped without a word
    install_tab(1, identity(60))
    tab.commit_in_flight = true
    local notified
    local saved_notify = vim.notify
    vim.notify = function(msg) notified = msg end
    local prompted = false
    vim.ui.input = function() prompted = true end

    nav.insert_row()
    assert.equals(60, #tab.layout.rows, "no row queued")
    state.cell.row, state.cell.col = 1, 2
    nav.edit_cell()
    assert.is_false(prompted, "no prompt opened")
    nav.delete_row()
    assert.is_nil(tab.edit_state, "no edit_state was even created")
    assert.matches("commit is in progress", notified)
    vim.notify = saved_notify

    tab.commit_in_flight = nil
    nav.insert_row()
    assert.equals(61, #tab.layout.rows, "released: edits go through again")
  end)

  it("discards a prompt's answer when the dataset was replaced meanwhile", function()
    -- The prompt is async; a slow query's response replaces the active tab
    -- while it is open (the tab is not dirty yet). Reading the tab at
    -- callback time then wrote into whatever result set was current.
    install_tab(1, identity(60))
    local first = tab
    local answer
    vim.ui.input = function(_, cb) answer = cb end
    state.cell.row, state.cell.col = 1, 2
    nav.edit_cell()
    -- the "late response": a whole new tab takes the slot
    local other = install_tab(1, identity(60))
    local notified
    local saved_notify = vim.notify
    vim.notify = function(msg) notified = msg end
    answer("typed")

    assert.not_equals(other, first, "sanity: install_tab replaced the active tab")
    assert.equals("v1", other.layout.rows[1][2], "the replacement dataset is untouched")
    assert.equals("v1", first.layout.rows[1][2], "so is the orphaned original")
    assert.is_nil(other.edit_state, "no edit_state was created on it")
    assert.matches("dataset changed", notified)
    vim.notify = saved_notify
  end)

  ---------------------------------------------------------------------------
  -- The same edit through the live prompt, because the column has to be handed
  -- to the parser at this call site. Dropping the argument there left every
  -- `parse_value` spec green — those call the function directly — while the
  -- varchar cell went back to rejecting its own contents.
  ---------------------------------------------------------------------------
  it("keeps the text of a varchar cell when the input reads as a number", function()
    install_tab(1, identity(60))
    local answer
    vim.ui.input = function(_, cb) answer = cb end
    state.cell.row, state.cell.col = 1, 2 -- source row 1, the varchar column
    nav.edit_cell()
    answer("42")

    assert.equals("42", tab.layout.rows[1][2],
      "the cell holds the characters, not the integer they spell")
    assert.is_true(tab.edit_state.modified_cells["1:2"] ~= nil,
      "a rejected edit records nothing, so a missing key means validation refused it")
    local stmts = dml.generate_dml(tab.edit_state, tab, "postgres")
    assert.equals(1, #stmts)
    assert.equals([[UPDATE "users" SET "name" = '42' WHERE "id" = 1;]], stmts[1].sql)
  end)

  it("keeps the word CURRENT_TIMESTAMP as text in a varchar cell", function()
    -- the datetime prompt means the expression when it reads that word; here it
    -- must stay a string. The two spellings differ only by the column, so the
    -- promotion belongs in the datetime editor — doing it in `parse_value` for
    -- every column would silently un-quote a text column's own contents.
    install_tab(1, identity(60))
    local answer
    vim.ui.input = function(_, cb) answer = cb end
    state.cell.row, state.cell.col = 1, 2
    nav.edit_cell()
    answer("CURRENT_TIMESTAMP")

    assert.equals("CURRENT_TIMESTAMP", tab.layout.rows[1][2])
    local stmts = dml.generate_dml(tab.edit_state, tab, "postgres")
    assert.equals(1, #stmts)
    assert.equals([[UPDATE "users" SET "name" = 'CURRENT_TIMESTAMP' WHERE "id" = 1;]],
      stmts[1].sql)
  end)

  -- `col_meta.name` is wire data on a malformed envelope: a decoded null is
  -- truthy, so `col.name or "value"` kept it and the prompt concatenation
  -- raised before the handler could open — every edit on that dataset failed.
  it("opens the editor with a placeholder name when the column has none", function()
    install_tab(1, identity(60))
    tab.layout.columns[2].name = vim.NIL
    local prompts = {}
    local answer
    vim.ui.input = function(opts, cb)
      prompts[#prompts + 1] = opts.prompt
      answer = cb
    end
    state.cell.row, state.cell.col = 1, 2
    assert.has_no.errors(nav.edit_cell)
    assert.equals("value: ", prompts[1])
    answer("edited")
    assert.equals("edited", tab.layout.rows[1][2])
  end)
end)

---------------------------------------------------------------------------
-- A row without a primary key is addressed by its column values, and those are
-- the values the server holds — not the ones still sitting in the edit queue.
---------------------------------------------------------------------------
describe("a deleted row keeps the values it was addressed by", function()
  local dataset, nav
  local buf, tab

  local function install()
    local columns = {
      { name = "code", type = "int", ctype = "integer" },
      { name = "label", type = "text", ctype = "varchar" },
    }
    local rows = { { 7, "seven" }, { 8, "eight" } }
    local source = { { 7, "seven" }, { 8, "eight" } }
    local lines, meta = fmt.render_page({
      columns = columns, rows = rows, col_widths = { 4, 5, 7 },
      numeric_cols = { false, true, false }, total_rows = 2,
      table_name = "codes", schema = "",
    }, 1, 50)
    local padded = {}
    for i, line in ipairs(lines) do padded[i] = "  " .. line end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, padded)
    tab = {
      data = { type = "resultset", results = { {
        columns = columns, rows = rows, row_count = #rows,
      } } },
      layout = { columns = columns, rows = rows, col_widths = { 4, 5, 7 },
        numeric_cols = { false, true, false }, total_rows = 2,
        table_name = "codes", schema = "" },
      rows_source = source,
      page = 1,
      page_size = 50,
      num_pages = 1,
      padded = padded,
      meta = meta,
      original_sql = "select * from codes",
    }
    dataset.tabs = { [1] = tab }
    dataset.active_tab_idx = 1
  end

  before_each(function()
    package.loaded["poste-db.editor.column"] = {
      ensure_primary_key = function() return true end,
    }
    dataset = require("poste-db.dataset")
    nav = require("poste-db.editor.nav")
    buf = vim.api.nvim_create_buf(false, true)
    dataset.dataset_buffer = buf
    dataset.dataset_window = nil
    install()
  end)

  after_each(function()
    vim.api.nvim_buf_delete(buf, { force = true })
    dataset.dataset_buffer = nil
    dataset.dataset_window = nil
    dataset.tabs = {}
    dataset.active_tab_idx = 1
    state.cell.row, state.cell.col = 1, 1
    vim.ui.input = nil
  end)

  --- Type into the cell under the cursor and take the editor's answer.
  local function type_into(cell_row, cell_col, text)
    local answer
    vim.ui.input = function(_, cb) answer = cb end
    state.cell.row, state.cell.col = cell_row, cell_col
    nav.edit_cell()
    answer(text)
  end

  it("gives the queued delete back the row's original text", function()
    type_into(1, 2, "changed")
    assert.equals("changed", tab.layout.rows[1][2])

    state.cell.row, state.cell.col = 1, 1
    nav.delete_row()

    -- the delete queue drops that row's pending edits, and the WHERE is built
    -- from the row array the edits had overwritten: the statement named a row by
    -- contents no row on the server has, so the commit reported success and
    -- changed nothing
    local stmts = dml.generate_dml(tab.edit_state, tab, "postgres")
    assert.equals(1, #stmts)
    assert.equals('DELETE FROM "codes" WHERE "code" = 7 AND "label" = \'seven\';', stmts[1].sql)
    assert.equals("seven", tab.rows_source[1][2])
    assert.equals("seven", tab.layout.rows[1][2],
      "the struck-through line shows the row being deleted, not the edit that was discarded")
  end)

  it("cancels a queued insert instead of inserting and deleting it", function()
    -- the phantom row has no `rows_source` twin, so its DELETE is refused for
    -- having no WHERE target while the INSERT still went out: `dd` on the row
    -- `o` had just queued looked like a cancel and committed the row anyway
    nav.insert_row() -- leaves the cursor on the row it queued
    state.cell.col = 1
    nav.delete_row()

    local es = tab.edit_state
    assert.equals(0, #es.added_rows)
    assert.is_nil(es.deleted_rows[3], "there is no server row behind it to delete")
    assert.equals(2, #tab.layout.rows, "the panel drops the line it was showing")
    assert.equals(0, #dml.generate_dml(es, tab, "postgres"))
  end)

  it("keeps the edits of the rows that were not deleted", function()
    type_into(1, 2, "changed")
    type_into(2, 2, "also")
    state.cell.row, state.cell.col = 1, 1
    nav.delete_row()

    local stmts = dml.generate_dml(tab.edit_state, tab, "postgres")
    assert.equals(2, #stmts, "row 2's update survives alongside the delete")
    assert.equals("also", tab.layout.rows[2][2])
    assert.equals('UPDATE "codes" SET "label" = \'also\' WHERE "code" = 8 AND "label" = \'eight\';',
      stmts[1].sql)
    assert.equals('DELETE FROM "codes" WHERE "code" = 7 AND "label" = \'seven\';', stmts[2].sql)
  end)
end)

describe("dataset view helpers", function()
  local D = require("poste-db.dataset")

  it("keep view_indices and filtered_indices in step", function()
    local tab = { view_indices = { 3, 1, 2 }, filtered_indices = { 1, 2, 3 } }
    D.view_append_row(tab, 4)
    assert.same({ 3, 1, 2, 4 }, tab.view_indices)
    assert.same({ 1, 2, 3, 4 }, tab.filtered_indices)

    D.view_remove_row(tab, 2)
    assert.same({ 2, 1, 3 }, tab.view_indices, "2 dropped, 3 and 4 pulled down")
    assert.same({ 1, 2, 3 }, tab.filtered_indices)
  end)

  it("tolerate a missing view or filter list", function()
    -- `ipairs({ nil, list })` would have stopped before the second list
    local tab = { view_indices = nil, filtered_indices = { 5, 6 } }
    D.view_remove_row(tab, 5)
    assert.same({ 5 }, tab.filtered_indices)
    assert.is_nil(tab.view_indices)

    local bare = {}
    D.view_append_row(bare, 1)
    D.view_remove_row(bare, 1)
    assert.is_nil(bare.view_indices)
    assert.is_nil(bare.filtered_indices)
  end)
end)
