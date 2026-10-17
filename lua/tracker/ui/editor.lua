-- Floating Markdown input over the tracker window — same feel as the
-- review.nvim input: submit with <C-s> (normal or insert) or <CR> in normal
-- mode (so <CR> in insert mode still inserts a newline), close with
-- <Esc> / <C-c> / q in normal mode — never asks. `:w` submits too.
--
-- Unlike a fire-and-forget prompt, the popup stays open until the server
-- accepted the text: the caller's `on_submit(text, finish)` reports back with
-- finish(true) (close) or finish(false) (keep it, nothing typed is lost).
-- Closed without submitting, the text goes to `on_close` (a draft, see
-- tracker.ui.drafts) or is dropped.
--
-- NOTE: <C-s> in a terminal can be swallowed by TTY flow control (XOFF)
-- unless `stty -ixon`; <CR> in normal mode always works.

local M = {}

local counter = 0

---@class TrackerEditorOpts
---@field title string
---@field text string|nil
---@field cursor_end boolean|nil   start in insert mode at the end
---@field large boolean|nil        bigger popup (issue description)
---@field hint string|nil          footer instead of the default key hint
---@field attachments TrackerAttachment[]|nil  the issue's, for gx on `(adf:N)` lines
---@field on_submit fun(text: string, finish: fun(ok: boolean))
---@field on_cancel fun()|nil
---@field on_close fun(text: string)|nil  closed without submitting: the text (a draft)

local HINT = "<C-s>/<CR>: submit  <C-v>: paste image / file  <Esc>/q: cancel"
local DRAFT_HINT = "<C-s>/<CR>: submit  <C-v>: paste image / file  <Esc>/q: close, draft kept"

---Put `new` lines at the cursor: on a blank line instead of it, else below
---the cursor's line. The cursor ends on the last of them.
local function put_lines(buf, win, new)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then return end
  local cur = vim.api.nvim_win_get_cursor(win)[1]
  local line = vim.api.nvim_buf_get_lines(buf, cur - 1, cur, false)[1] or ""
  local row
  if line:match("^%s*$") then
    vim.api.nvim_buf_set_lines(buf, cur - 1, cur, false, new)
    row = cur + #new - 1
  else
    vim.api.nvim_buf_set_lines(buf, cur, cur, false, new)
    row = cur + #new
  end
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { row, 0 })
end

---An `(upload:…)` line for each of `paths` at the cursor: uploaded and
---embedded when the text is submitted.
---@param paths string[]
function M.put_uploads(buf, win, paths)
  local new = vim.tbl_map(require("tracker.util.files").upload_line, paths)
  table.insert(new, "")
  put_lines(buf, win, new)
end

---<C-v>: what the clipboard holds — an image, the files copied in a file
---manager, a file's path — as upload lines.
---@param insert boolean|nil  back to insert mode afterwards
function M.paste(buf, win, insert)
  require("tracker.util.files").clipboard(function(paths, err)
    if not paths then return require("tracker.notify").send("actions", err, vim.log.levels.WARN) end
    M.put_uploads(buf, win, paths)
    if insert then vim.cmd("startinsert") end
  end)
end

---Pick files (yazi / ui.file_chooser) and put an upload line for each.
function M.attach_files(buf, win)
  require("tracker.util.files").choose(function(paths) M.put_uploads(buf, win, paths) end)
end

local ZINDEX = 60 -- above the tracker window

---@param opts TrackerEditorOpts
---@return integer buf, integer win
function M.open(opts)
  counter = counter + 1
  local HINT = opts.hint or (opts.on_close and DRAFT_HINT or HINT)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_name(buf, ("tracker://edit/%d"):format(counter))
  vim.bo[buf].filetype = "tracker_edit"
  pcall(vim.treesitter.start, buf, "markdown")
  local lines = vim.split(opts.text or "", "\n", { plain = true })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false

  -- Back here on close: Neovim would go to `prevwin`, which after any picker
  -- / chooser opened from the popup is gone, so it lands on the first window
  -- (the code under the tracker) instead.
  local origin = vim.api.nvim_get_current_win()
  local function back_to_origin()
    if vim.api.nvim_win_is_valid(origin) then vim.api.nvim_set_current_win(origin) end
  end

  local title = " " .. vim.trim(opts.title) .. " "
  local scale = opts.large and { 0.75, 0.7 } or { 0.6, 0.4 }
  local width = math.floor(vim.o.columns * scale[1])
  local height = math.max(8, math.floor(vim.o.lines * scale[2]))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = require("tracker.config").get().ui.border,
    title = title,
    title_pos = "center",
    footer = " " .. HINT .. " ",
    footer_pos = "center",
    zindex = ZINDEX,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  -- `:thu` → 👍 suggestions (nvim-cmp; <C-x><C-u> without it)
  pcall(require("tracker.ui.emoji_complete").attach, buf)

  local closed, submitting = false, false
  local function close()
    if closed then return end
    closed = true
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    back_to_origin()
  end

  local function set_footer(text)
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, { footer = " " .. text .. " ", footer_pos = "center" })
    end
  end

  local function buf_text()
    if not vim.api.nvim_buf_is_valid(buf) then return "" end
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end

  local function submit()
    if submitting or closed then return end
    submitting = true
    vim.cmd("stopinsert")
    set_footer("submitting…")
    opts.on_submit(buf_text(), function(ok)
      submitting = false
      if ok then
        if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modified = false end
        close()
      else
        set_footer("not saved — " .. HINT)
      end
    end)
  end

  local function cancel()
    if closed then return end
    if opts.on_close then opts.on_close(buf_text()) end
    close()
    if opts.on_cancel then opts.on_cancel() end
  end

  local map = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", submit, map)
  vim.keymap.set("n", "<CR>", submit, map)
  vim.keymap.set("n", "<Esc>", cancel, map)
  vim.keymap.set("n", "<C-c>", cancel, map)
  vim.keymap.set("n", "q", cancel, map)
  -- Q: the tracker window as well (a draft is kept as on q)
  require("tracker.ui.view").map_close(buf, cancel)
  -- gx: the attachment / file / URL of the line, never the raw link target
  vim.keymap.set("n", "gx", function()
    if not require("tracker.ui.images").open_at_cursor(opts.attachments) then
      require("tracker.notify").send("actions", "no attachment or link here", vim.log.levels.WARN)
    end
  end, map)
  -- <C-v>: paste the clipboard's image or files as upload lines (text pastes
  -- as usual with p / the terminal's own paste)
  vim.keymap.set({ "n", "i" }, "<C-v>", function()
    local insert = vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
    vim.cmd("stopinsert")
    M.paste(buf, win, insert)
  end, map)
  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
  -- Closed some other way (:q, <C-w>c): treat as cancel.
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if not closed then
        closed = true
        -- the buffer is still there during WinClosed
        if opts.on_close then opts.on_close(buf_text()) end
        -- the window still exists during WinClosed: switch once it's gone,
        -- unless a float opened meanwhile (it has the focus for a reason)
        vim.schedule(function()
          if vim.api.nvim_win_get_config(0).relative == "" then back_to_origin() end
        end)
        if opts.on_cancel then opts.on_cancel() end
      end
    end,
  })

  if #lines == 1 and lines[1] == "" then
    vim.cmd("startinsert")
  elseif opts.cursor_end then
    vim.api.nvim_win_set_cursor(win, { #lines, #lines[#lines] })
    vim.cmd("startinsert!")
  end
  return buf, win
end

---Split editor text into (summary, description): the first non-blank line is
---the summary (a leading `# ` is dropped), the rest — minus surrounding blank
---lines — the description.
---@param text string
---@return string summary, string description
function M.split_summary(text)
  local lines = vim.split(text, "\n", { plain = true })
  local i = 1
  while i <= #lines and lines[i]:match("^%s*$") do i = i + 1 end
  local summary = vim.trim(((lines[i] or ""):gsub("^#+%s*", "")))
  local rest = vim.list_slice(lines, i + 1)
  while #rest > 0 and rest[1]:match("^%s*$") do table.remove(rest, 1) end
  while #rest > 0 and rest[#rest]:match("^%s*$") do table.remove(rest) end
  return summary, table.concat(rest, "\n")
end

return M
