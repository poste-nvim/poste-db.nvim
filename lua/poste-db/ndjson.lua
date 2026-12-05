--- NDJSON line framing over jobstart's unbuffered stdout ---
---
--- The Rust CLI writes one JSON event per line, but jobstart hands the reader
--- byte fragments: each read is an array whose elements are split at newline
--- boundaries — every element but the last is a COMPLETE line (newline
--- consumed), and the last is either "" (the previous line was terminated) or
--- the head of a line still being written. The "" between two lines is a real
--- (empty) line, not just a marker. Both wire readers (session_conn,
--- file_exec) used to carry their own copy of this dance; a fix in one (the
--- "" join gluing coalesced events into undecodable text) left the other
--- broken until it was patched the same way. One framer, one place to be
--- wrong.
---
--- No JSON decoding here on purpose: an incomplete line is held as bytes
--- until its newline (or the next fragment) completes it. The old session
--- reader also tried `vim.json.decode` on the held tail of every chunk —
--- quadratic on a multi-megabyte event arriving in pipe-sized fragments
--- (a 4.6 MB event cost ~137 MB of decoding).

local M = {}

--- @param on_line fun(line: string) receives each non-empty complete line
--- @return { feed: fun(chunks: string[]), flush: fun() }
function M.new_framer(on_line)
  local pending = ""
  return {
    feed = function(chunks)
      for idx, chunk in ipairs(chunks) do
        if idx < #chunks then
          local line = pending .. chunk
          pending = ""
          if line ~= "" then on_line(line) end
        elseif chunk == "" then
          -- End-of-read marker: whatever is held is a whole line whose
          -- newline the reader stripped. Flush it now — holding it would
          -- glue the next read's first line onto it.
          if pending ~= "" then
            on_line(pending)
            pending = ""
          end
        else
          pending = pending .. chunk
        end
      end
    end,
    flush = function()
      if pending ~= "" then
        on_line(pending)
        pending = ""
      end
    end,
  }
end

return M
