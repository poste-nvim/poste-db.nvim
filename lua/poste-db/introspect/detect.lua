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
  return lex.block_payload(all_lines, line_num, slice_end_col)
end

return M
