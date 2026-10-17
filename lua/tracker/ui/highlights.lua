-- Highlight groups. All are `default` links, so a colorscheme or the user can
-- override any of them; re-applied on ColorScheme because `:hi clear` drops
-- default links.

local M = {}

local LINKS = {
  TrackerKey = "Identifier",
  TrackerTitle = "Title",
  TrackerMuted = "Comment",
  TrackerLabel = "Special",
  TrackerUser = "Constant",
  TrackerType = "Type",
  TrackerField = "Label",
  TrackerStatusTodo = "Comment",
  TrackerStatusProgress = "DiagnosticWarn",
  TrackerStatusDone = "DiagnosticOk",
  TrackerColumn = "Title",
  TrackerSection = "Folded",          -- lists: a section / group header's band
  TrackerSectionTitle = "Title",      -- lists: a section's name
  TrackerSeparator = "FloatBorder",
  TrackerError = "ErrorMsg",
  TrackerFilter = "Search",
  TrackerPoints = "Number",
  TrackerPointsOver = "DiagnosticWarn",
  TrackerMarked = "DiagnosticWarn",
  TrackerToday = "DiagnosticError",   -- timeline: today's column
  TrackerBlocked = "DiagnosticError", -- the "blocked" icon in lists / on cards
  TrackerBarDerived = "NonText",      -- timeline: bar taken from sprints / children
  TrackerWeekend = "CursorLine",      -- timeline (days scale): Sat / Sun header
  TrackerTab = "TabLine",             -- provider tabs in the window title: the others
  TrackerTabActive = "TabLineSel",    -- … and the one shown
}

local STATUS = {
  todo = "TrackerStatusTodo",
  in_progress = "TrackerStatusProgress",
  done = "TrackerStatusDone",
}

---@param status TrackerStatus|nil
---@return string
function M.status(status)
  return STATUS[status and status.category or "todo"] or STATUS.todo
end

---A highlight group that paints text as a chip in a tracker's own colour (a
---GitLab label): `hex` behind it, black or white on top, whichever reads.
---@param hex string|nil  "#rrggbb"
---@return string|nil group
function M.color(hex)
  if type(hex) ~= "string" or not hex:match("^#%x%x%x%x%x%x$") then return nil end
  local r, g, b = tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16)
  local group = "TrackerColor_" .. hex:sub(2):lower()
  vim.api.nvim_set_hl(0, group, { bg = hex, fg = (r * 299 + g * 587 + b * 114) / 1000 > 140 and "#000000" or "#ffffff" })
  return group
end

local done = false

function M.setup()
  for group, link in pairs(LINKS) do
    vim.api.nvim_set_hl(0, group, { link = link, default = true })
  end
  require("tracker.ui.icons").setup_highlights()
  if done then return end
  done = true
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("TrackerHighlights", { clear = true }),
    callback = M.setup,
  })
  -- Issue and editor buffers are Markdown to treesitter (and to
  -- render-markdown, if its file_types include them) without being
  -- `filetype=markdown`, so markdown LSPs / ftplugins stay out.
  pcall(vim.treesitter.language.register, "markdown", { "tracker_issue", "tracker_edit" })
end

return M
