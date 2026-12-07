--- poste-db AI integration — registers a "db" context on poste-ai.nvim
--- (optional dependency). Zero coupling: poste-ai is never required at load
--- time; registration is attempted in setup() and on :PosteDbChat.

local notify = require("poste-db.notify")
local M = {}

--- The poste-ai module when it exposes the context API this plugin binds to,
--- nil otherwise. An older poste-ai (or a stub without the registry) has a
--- `require`-able module but no `register_context`/`set_active_context`/
--- `chat`; calling into that half-raised through :PosteDbChat instead of
--- silently skipping, which is the documented optional-dependency contract.
--- @return table|nil
local function available_module()
  local ok, poste_ai = pcall(require, "poste-ai")
  if not ok or type(poste_ai) ~= "table" then return nil end
  for _, fn in ipairs({ "register_context", "set_active_context", "chat" }) do
    if type(poste_ai[fn]) ~= "function" then return nil end
  end
  return poste_ai
end

--- True when a compatible poste-ai.nvim is on the runtimepath.
function M.available()
  return available_module() ~= nil
end

--- Register (or refresh) the "db" context. Returns false when poste-ai is
--- not installed; callers decide whether that is worth telling the user.
--- @return boolean
function M.register()
  local poste_ai = available_module()
  if not poste_ai then return false end
  poste_ai.register_context("db", {
    system_prompt = function(scope)
      return require("poste-db.ai.system_prompt").build(scope)
    end,
    auto_context = function(text, scope, cb)
      require("poste-db.ai.schema").auto_context(text, scope, cb)
    end,
    commands = require("poste-db.ai.commands").list(),
    mention = {
      match = function(token)
        return require("poste-db.ai.mentions").match(token)
      end,
      complete = function(prefix, cb)
        require("poste-db.ai.mentions").complete(prefix, cb)
      end,
      resolve = function(ref, cb)
        require("poste-db.ai.mentions").resolve(ref, cb)
      end,
    },
    codeblock = {
      langs = { "sql" },
      confirm = function(sql)
        return require("poste-db.ai.actions").confirm_sql(sql)
      end,
      execute = function(sql, refs, cb)
        require("poste-db.ai.actions").execute_sql(sql, refs, cb)
      end,
      append_header = function(scope, text)
        return require("poste-db.ai.actions").append_header(scope, text)
      end,
    },
  })
  return true
end

--- Notify and report absence of poste-ai. Returns true when available.
--- Load a poste-ai submodule, nil when the installed version predates it.
--- The plugin contract is silent-skip when poste-ai is absent; a bare
--- submodule require would turn every ask_* entry into a hard "module not
--- found" on an OLDER poste-ai instead.
local function ai_submodule(name)
  local ok, mod = pcall(require, name)
  return ok and mod or nil
end

local function ensure_available()
  if M.available() then return true end
  notify.warn("PosteDb AI chat needs a current poste-ai.nvim (poste-nvim/poste-ai.nvim) on the runtimepath.")
  return false
end

--- Open the AI chat with the db context active.
function M.open_chat()
  if not ensure_available() then return end
  if not M.register() then return end
  local poste_ai = available_module()
  if not poste_ai then return end
  poste_ai.set_active_context("db")
  poste_ai.chat("db")
end

--- Visual-mode entry: "ask the AI about this selection". Builds a
--- "@path(l1-l2)" mention and pre-fills the chat input.
function M.ask_selection()
  if not ensure_available() then return end
  local buf = vim.api.nvim_get_current_buf()
  local l1 = vim.fn.line("'<")
  local l2 = vim.fn.line("'>")
  -- leave visual mode before opening the chat split
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)

  local mention_mod = ai_submodule("poste-ai.chat.mention")
  local window = ai_submodule("poste-ai.chat.window")
  if not mention_mod or not window then return end
  local mention = mention_mod.range_mention(buf, l1, l2)
  if not mention then return end
  M.open_chat()
  window.set_input_text(mention .. " ")
  window.focus_input(true)
end

--- Scope the chat to a connection/database pair (icons follow the browser's).
--- A failed execution carries its target in `state.last_error`, and the response
--- envelope spells an unknown connection or database as `""` — binding that would
--- scope the chat to a target with no name, which the prompt then announced and
--- every later read of the scope inherited. Only a real name is worth binding.
local function scope_chat_target(connection, database)
  local ok_s, scope = pcall(require, "poste-ai.chat.scope")
  if not ok_s then return end
  local util = require("poste-db.util")
  local conn = util.named(connection)
  if not conn then return end
  local ok_i, icons = pcall(require, "poste-db.db_browser.icons")
  local conn_icon = ok_i and icons.ICONS.connection or nil
  local db_icon = ok_i and icons.ICONS.database or nil
  scope.set("connection", conn, conn_icon)
  local db = util.named(database)
  if db then scope.set("database", db, db_icon) end
end

--- `a` on an error view: prefill the chat with the failed SQL + error
--- message and scope the chat to the failing target.
function M.ask_last_error()
  if not ensure_available() then return end
  local err = require("poste-db.state").last_error
  if not err or not err.message then
    notify.info("no failed execution to ask about")
    return
  end
  local text = table.concat({
    "This SQL failed — help me fix it:",
    "```sql",
    err.sql or "",
    "```",
    "Error:",
    "```",
    tostring(err.message),
    "```",
  }, "\n")
  -- scope AFTER open_chat: open_chat restores the session's scope, which
  -- must not override the failing target
  M.open_chat()
  scope_chat_target(err.connection, err.database)
  local window = ai_submodule("poste-ai.chat.window")
  if not window then return end
  window.set_input_text(text)
  window.focus_input(true)
end

--- `a` on a resultset view: send the last result set (truncated to 20 rows)
--- as a markdown table into the chat, with the query that produced it.
function M.ask_resultset()
  if not ensure_available() then return end
  local data = require("poste-db.state").last_dataset
  local util = require("poste-db.util")
  local results = util.list(data and data.results)
  if not data or data.type ~= "resultset" or #results == 0 then
    notify.info("no resultset to ask about")
    return
  end
  local res = util.result_entry(results[1])
  local raw_columns = util.list(res.columns)
  local raw_rows = util.list(res.rows)
  local cols = {}
  for _, c in ipairs(raw_columns) do
    -- `c.name or "?"` kept a JSON null (vim.NIL is truthy): table.concat
    -- then raised "invalid value (userdata)" and pressing `a` threw
    cols[#cols + 1] = (type(c) == "table" and util.named(c.name)) or "?"
  end
  if #cols == 0 or #raw_rows == 0 then
    notify.info("the result set is empty")
    return
  end

  local MAX_ROWS = 20
  local fmt = require("poste-db.format")
  local function row_line(cells) return "| " .. table.concat(cells, " | ") .. " |" end
  local out = { row_line(cols) }
  local seps = {}
  for _ in ipairs(cols) do seps[#seps + 1] = "---" end
  out[#out + 1] = row_line(seps)
  for i = 1, math.min(#raw_rows, MAX_ROWS) do
    local cells = {}
    local row = util.result_entry(raw_rows[i])
    for j = 1, #cols do
      -- The renderer's own cell rule: a NULL spelled `vim.NIL` and a JSONB
      -- cell spelled `table: 0x…` are the two shapes tostring gets wrong.
      local col = type(raw_columns[j]) == "table" and raw_columns[j] or nil
      local s = (fmt.cell_to_string(row[j], col)):gsub("[|\n]", " ")
      if #s > 60 then
        -- char-safe cut at the byte budget: a plain sub split multibyte cell
        -- values (CJK schemas are first-class) and sent invalid UTF-8
        s = util.utf8_safe_cut(s, 57) .. "..."
      end
      cells[#cells + 1] = s
    end
    out[#out + 1] = row_line(cells)
  end
  if #raw_rows > MAX_ROWS then
    out[#out + 1] = ("(%d of %d rows shown)"):format(MAX_ROWS, #raw_rows)
  end

  local text = "Help me interpret this result set:\n\n" .. table.concat(out, "\n")
  -- `or` would keep a decoded null (vim.NIL is truthy) and the later `..`
  -- would raise; accept only a non-empty string at both hops.
  local sql = util.named(res.original_sql) or util.named(res.translated_sql)
  if not sql then
    local ok_nav, nav_state = pcall(require, "poste-db.buffer.nav_state")
    local tab = ok_nav and nav_state.get_resultset_data_tab() or nil
    sql = tab and util.named(tab.original_sql) or nil
  end
  if sql then
    text = text .. "\n\nThe query was:\n```sql\n" .. sql .. "\n```"
  end
  M.open_chat()
  local window = ai_submodule("poste-ai.chat.window")
  if not window then return end
  window.set_input_text(text)
  window.focus_input(true)
end

--- `a` in the dataset/error view: ask the AI about what is shown — the last
--- failure when the error view is up (or one exists), otherwise the result set.
function M.ask_view()
  local state_sql = require("poste-db.state")
  local D = require("poste-db.dataset")
  if D.error_buffer and vim.api.nvim_get_current_buf() == D.error_buffer then
    return M.ask_last_error()
  end
  if state_sql.last_dataset and state_sql.last_dataset.type == "resultset" then
    return M.ask_resultset()
  end
  if state_sql.last_error then return M.ask_last_error() end
  notify.info("nothing to ask about — run a query first")
end

--- `a` in the db browser: ask the AI about the node's table/database via an
--- @mention, pre-filling the chat input.
--- @param node table|nil browser node ({ node_type, name, meta })
function M.ask_node(node)
  if not ensure_available() then return end
  if not node then return end
  local meta = node.meta or {}
  local conn = meta.connection or (node.node_type == "connection" and node.name)
  local db = meta.database
  if node.node_type == "table" and not db then
    local config = require("poste-db.connections").get_connection_config(conn)
    if config then
      -- A @mention's database segment is `[%w%-_]+`, so a sqlite file path
      -- (`/tmp/app.db`) never matched and the chat silently fell back to a
      -- file mention. SQLite's built-in database is `main`.
      if config.dialect == "sqlite" then
        db = "main"
      else
        db = config.database
      end
    end
  end
  local mention = nil
  if node.node_type == "table" and conn and db then
    mention = conn .. "/" .. db .. "/" .. node.name
  elseif node.node_type == "database" and conn then
    mention = conn .. "/" .. node.name
  elseif node.node_type == "schema" and conn and db then
    mention = conn .. "/" .. db
  elseif node.node_type == "connection" and conn and db then
    mention = conn .. "/" .. db
  end
  if not mention then
    notify.info("put the cursor on a table or database node to ask the AI")
    return
  end
  M.open_chat()
  local window = ai_submodule("poste-ai.chat.window")
  if not window then return end
  window.set_input_text("@" .. mention .. " ")
  window.focus_input(true)
end

M._test = { available = M.available }

return M
