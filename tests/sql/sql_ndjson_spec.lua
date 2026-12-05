--- The shared NDJSON framer both wire readers (session_conn, file_exec) run
--- on: jobstart's unbuffered reads are newline-split element arrays, and the
--- framer must rebuild whole lines from them without ever decoding partial
--- JSON (the old per-chunk tail decode was O(n²) on multi-MB events).

local ndjson = require("poste-db.ndjson")

describe("ndjson.new_framer", function()
  local function collector()
    local lines = {}
    local framer = ndjson.new_framer(function(line) lines[#lines + 1] = line end)
    return lines, framer
  end

  it("emits complete lines and drops the empty end-of-read marker", function()
    local lines, framer = collector()
    framer.feed({ '{"a":1}', '{"b":2}', "" })
    assert.same({ '{"a":1}', '{"b":2}' }, lines)
  end)

  it("holds an unterminated tail until the next read completes it", function()
    local lines, framer = collector()
    framer.feed({ '{"a":' })
    assert.same({}, lines)
    framer.feed({ "1}", "" })
    assert.same({ '{"a":1}' }, lines)
  end)

  it("delivers a newline-less final line at the end-of-read marker", function()
    local lines, framer = collector()
    framer.feed({ '{"a":1}', "" })
    assert.same({ '{"a":1}' }, lines)
  end)

  it("treats interior empty elements as blank lines, not glue", function()
    local lines, framer = collector()
    framer.feed({ "", '{"a":1}', "" })
    assert.same({ '{"a":1}' }, lines)
  end)

  it("reassembles a line cut mid-read by the pipe buffer", function()
    -- a read boundary in the middle of a line: the head is the last element
    -- of one read, the rest the first element of the next
    local lines, framer = collector()
    framer.feed({ '{"a":1}', '{"b":' })
    framer.feed({ "2}", "" })
    assert.same({ '{"a":1}', '{"b":2}' }, lines)
  end)

  it("flush() delivers a held unterminated tail exactly once", function()
    local lines, framer = collector()
    framer.feed({ '{"a":1}' })
    assert.same({}, lines, "a lone fragment may continue in the next read")
    framer.flush()
    framer.flush()
    assert.same({ '{"a":1}' }, lines)
  end)

  it("never decodes: a huge event in fragments costs linear work", function()
    -- the framer only moves bytes; JSON validity is the consumer's concern
    local lines, framer = collector()
    local piece = string.rep("x", 64 * 1024)
    for _ = 1, 32 do framer.feed({ piece }) end
    framer.feed({ "", "" })
    assert.equals(1, #lines)
    assert.equals(32 * #piece, #lines[1])
  end)
end)
