--- Diagnostics --- the one publisher shared by the three SQL checkers.
---
--- Syntax errors (diagnostics.lua), semantic table/column warnings
--- (semantic_diagnostics.lua) and missing-WHERE hints (dml_guard.lua) each
--- own their namespace and item shape, but all three end the same way: push
--- the vim.diagnostic entries, then mirror each one as an extmark so the
--- squiggle keeps that check's own highlight group. That tail was copied
--- verbatim three times.
local M = {}

--- @param buf number
--- @param ns number  vim.diagnostic namespace
--- @param hl_ns number  extmark namespace for the matching highlights
--- @param diags table[]  vim.diagnostic entries (0-based, with end_lnum/end_col)
--- @param hl_group string  highlight group for the extmark mirror
function M.publish(buf, ns, hl_ns, diags, hl_group)
  vim.diagnostic.set(ns, buf, diags, { priority = 200 })
  vim.api.nvim_buf_clear_namespace(buf, hl_ns, 0, -1)
  for _, d in ipairs(diags) do
    vim.api.nvim_buf_set_extmark(buf, hl_ns, d.lnum, d.col, {
      end_row = d.end_lnum,
      end_col = d.end_col,
      hl_group = hl_group,
      hl_mode = "combine",
      priority = 200,
    })
  end
end

return M
