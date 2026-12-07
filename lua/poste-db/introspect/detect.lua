--- Introspection --- detect target type from cursor position and SQL context.
local lex = require("poste-db.lex")

local M = {}

--- The `###`-delimited section around `line_num` as (start, end) line numbers,
--- both 1-based and inclusive; see `lex.find_block_bounds`. Callers use this
--- to send only the user's current section to the binary rather than the
--- whole file.
function M.find_block_for_line(all_lines, line_num)
  return lex.find_block_bounds(all_lines, line_num)
end

function M.build_detect_payload(all_lines, line_num, slice_end_col)
  local block_start, block_end = lex.find_block_bounds(all_lines, line_num)
  if block_start > line_num or line_num > block_end then
    return nil
  end

  local line_text = all_lines[line_num] or ""
  local before_parts = {}
  for i = block_start, line_num - 1 do
    before_parts[#before_parts + 1] = all_lines[i] or ""
  end
  before_parts[#before_parts + 1] = line_text:sub(1, slice_end_col)

  -- Byte offset of the cursor inside `sql_text` (the block joined by "\n").
  -- concat(before_parts) is the 1-based offset of the cursor — everything
  -- before it plus its own prefix — so `-1` makes it 0-based, which is what
  -- the binary's byte-range slice expects.
  local offset = #table.concat(before_parts, "\n")
  if offset > 0 then
    offset = offset - 1
  end

  local block_parts = {}
  for i = block_start, block_end do
    block_parts[#block_parts + 1] = all_lines[i] or ""
  end

  return {
    block_start = block_start,
    block_end = block_end,
    sql_text = table.concat(block_parts, "\n"),
    offset = offset,
    line_text = line_text,
  }
end

return M
