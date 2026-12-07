# SQL Session Persistent Connection Design

## Problem

Every `<CR>` execution spawns a fresh `exec-file` process, each process opens
its own database connection and closes it immediately after. Session variables
(`SET @a=1;`) do not survive across statements:

```
SET @a=1;     → exec-file(process 1) → connection 1 → run → close
SELECT @a;    → exec-file(process 2) → connection 2 → @a does not exist
```

## Design

The Rust side gains a `poste session` subcommand — a long-lived process that
holds one connection open. Lua keeps a session pool keyed by
`connection_url` + selected database, and reuses a session per pair on
`<CR>`: a session holds per-database state (`USE`, temp tables, the current
database), so the same URL under a different `-- @database` needs its own
process.

### Session pool

```
session_conn.pool = {
  -- key = conn_url .. "\0" .. (database or "")
  ["mysql://user@host:3306/db\0"] = {
    job_id = 123,
    conn_url = "mysql://user@host:3306/db",
    bufs = { [bufnr_a] = true, [bufnr_b] = true },
    start_time = 1234567,
    idle_timer = nil,
  },
  ["postgres://user@host:5432/db\0app"] = { ... },
}
```

The key is the resolved `connection_url` plus the selected database (empty
for "the URL's own database"); `<CR>` looks the session up by that pair.

### Lookup flow

```
on <CR>
  → resolve -- @connection name → resolve_connection_url(name) → conn_url
  → pool[conn_url .. "\0" .. database] exists?
    → yes: reuse the session, send the SQL on stdin
    → no: jobstart("poste session --connection <url>"), add to the pool
```

### Lifecycle

| Event | Behavior |
|------|------|
| First `<CR>` on a connection | Start the session process, add to pool |
| Later `<CR>` on the same connection | Reuse the session |
| `<CR>` on a different connection | Start a new session (separate process); the two sessions are independent |
| Buffer closed | Only sessions the buffer actually used (`bufs[bufnr]`): drop the buffer, and close the session when `bufs` empties. Buffer-less sessions (the AI chat) survive any buffer's unload |
| `:PosteDbSessionStop` | Takes a connection_url to stop one, or `--all` for everything |
| Idle timeout (optional) | Close automatically after N seconds without a request |

### Sharing

Sharing is per connection, across buffers. Several buffers with the same
connection_url share one session and see each other's variables (matching real
MySQL/PostgreSQL behavior).

## Rust side: `crates/poste-cli/src/session.rs`

### Subcommand

```
poste session --connection <url> [--database <db>] [--timeout <sec>] [--max-rows <n>]
```

### Protocol

Reads JSON lines from stdin, writes JSON lines to stdout (NDJSON).

**Request shape** (Lua → Rust):

```json
{"seq": 1, "sql": "SET @a = 1"}
{"seq": 2, "sql": "SELECT @a"}
```

**Response shape** (Rust → Lua, same as exec-file's `result` events):

```json
{"type":"result","seq":1,"status":"ok","sql":"SET @a = 1","row_count":0,"affected_rows":0,"execution_time_ms":1,"columns":[],"rows":[]}
{"type":"result","seq":2,"status":"ok","sql":"SELECT @a","row_count":1,"affected_rows":null,"execution_time_ms":1,"columns":[{"name":"@a","type":"INT"}],"rows":[[1]]}
```

**Error response**:

```json
{"type":"result","seq":3,"status":"error","sql":"SELECT * FROM nonexistent","error":"table not found","execution_time_ms":0}
```

### Flow

```
session::execute()
  ├─ 1. Connect to the database (pool → acquire, same logic as exec_file)
  ├─ 2. Loop:
  │    ├─ read one stdin line
  │    ├─ parse the JSON { seq, sql }
  │    ├─ run the SQL (same conn reused)
  │    ├─ write the result JSON to stdout
  │    └─ on error: write an error result and keep looping (do not exit)
  ├─ 3. stdin EOF → close the connection → exit (exit 0)
```

## Lua side: `lua/poste-db/session_conn.lua`

### Interface

```lua
local M = {}

-- Get or start the (conn_url, database) session; nil on a failed start.
-- `start` itself is private — callers go through get/execute, which also
-- register the buffer as a user of the session.
M.get(conn_url, bufnr, database) → session|nil

-- Send SQL to the session; starts one when none is pooled. The result
-- arrives via callbacks (async).
M.execute(conn_url, sql, callbacks, bufnr, database, statements) → status

-- Stop one session
M.stop(conn_url)

-- Stop every session
M.stop_all()

-- Stop every session tied to one buffer (called on buffer close)
M.cleanup_buf(bufnr)
```

### Wiring into `sql_runner.lua`

In `run_sql_request()`, after the context resolves to a conn_url:

1. `session_conn.execute(conn_url, sql, callbacks, bufnr, database)` — it
   looks up the `(conn_url, database)` pair, starting a session on a miss
2. `"dispatched"` → the request is on the wire; `"start_failed"` → fall back
   to `exec_run.run_async`; `"not_running"` only reports (an earlier
   statement of a sequence may already have run, so re-running would
   duplicate it)

`exec_run.run_async` stays unchanged as the fallback when a session is not
available.

### Session process management

```lua
local session = {
  job_id = vim.fn.jobstart({"poste", "session", "--connection", conn_url, ...}, {
    stdin = "pipe",
    stdout_buffered = false,
    on_stdout = function(_, data) ... end,
    on_exit = function() ... end,
  }),
  conn_url = conn_url,
  bufs = { [bufnr] = true },
  pending = {},  -- { [seq] = { on_response, on_error } }
  seq = 0,
}
```

Sending SQL:

```lua
session.seq = session.seq + 1
local seq = session.seq
session.pending[seq] = { on_response = ..., on_error = ... }
vim.fn.chansend(session.job_id, vim.json.encode({ seq = seq, sql = sql }) .. "\n")
```

Receiving responses: unbuffered jobstart reads are byte fragments split at
newline boundaries, NOT one element per event. `session_conn` and
`file_exec` share `ndjson.new_framer(on_line)`: it reassembles whole lines
(holding an unterminated tail as bytes — never decoding partial JSON, which
was O(n²) on multi-MB events) and hands each complete line to the decoder.
`on_session_exit` flushes a final newline-less line, then fails every parked
request through `on_sql_error` — never `on_error`, which the executor reads
as "nothing was dispatched, retry via exec-file" and would re-run statements
a dying session may already have executed.

## Files touched

| File | Change |
|------|---------|
| `crates/poste-cli/src/session.rs` | **New file**: the session daemon |
| `crates/poste-cli/src/main.rs` | Register the `Session` subcommand |
| `lua/poste-db/session_conn.lua` | **New file**: pool management + send/receive |
| `lua/poste-db/sql_runner.lua` | `run_sql_request()` routes to the session path |
| `lua/poste-db/init.lua` | `setup()` registers the BufUnload cleanup |

## Possible extensions

- Automatic close on idle timeout
- `:PosteDbSessionList` to show live sessions
- Transaction-mode sessions (`BEGIN` across `<CR>`)
