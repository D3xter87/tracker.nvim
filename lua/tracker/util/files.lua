-- Local files for uploads: picking them (yazi, or any chooser command, in a
-- floating terminal) and taking what the clipboard holds — an image, or the
-- files copied in a file manager.

local M = {}

local config = require("tracker.config")

local IMAGE_EXT = { png = true, jpg = true, jpeg = true, gif = true, webp = true, bmp = true, svg = true }

---@param path string
---@return boolean
function M.is_image(path)
  return IMAGE_EXT[(path:match("%.([%w]+)$") or ""):lower()] == true
end

---The editor line that uploads `path` on submit: an inline image, or a file
---card for anything else.
---@param path string
---@return string
function M.upload_line(path)
  local name = vim.fs.basename(path)
  path = path:gsub("\\", "/")
  if M.is_image(name) then return ("![%s](upload:%s)"):format(name, path) end
  return ("[attachment: %s](upload:%s)"):format(name, path)
end

-- `![name](upload:<path>)` (an image) / `[attachment: name](upload:<path>)`
-- on a line of its own: a local file the editor put there to be uploaded.
-- Also inside a panel / quote (`> ` before it).
local UPLOAD_LINE = "^([%s>]*)(!?)%[[^%]]*%]%(upload:(.-)%)%s*$"

---The upload lines of `lines`, and the first line holding an `(upload:…)`
---that can't be embedded: not on a line of its own (mid-text, a table cell,
---a list / task item's first line). Code (fenced, `spans`) is skipped.
---@param lines string[]
---@return { n: integer, prefix: string, path: string, image: boolean }[] todo, integer|nil stray
function M.scan_uploads(lines)
  local todo, stray, fenced = {}, nil, false
  for n, l in ipairs(lines) do
    if l:match("^[%s>]*```") then
      fenced = not fenced
    elseif not fenced then
      local prefix, bang, path = l:match(UPLOAD_LINE)
      if path then
        table.insert(todo, { n = n, prefix = prefix, path = path, image = bang == "!" })
      elseif not stray and l:gsub("``.-``", ""):gsub("`[^`]*`", ""):find("](upload:", 1, true) then
        stray = n
      end
    end
  end
  return todo, stray
end

---Why the uploads of `md` can't be embedded (checked before any request),
---or nil. Sent as it is, such a line would show as the text "!name" linking
---to a local path.
---@param md string|nil
---@return string|nil
function M.upload_error(md)
  local lines = vim.split(md or "", "\n", { plain = true })
  local _, stray = M.scan_uploads(lines)
  if not stray then return nil end
  -- the line's text, not its number: a popup may hold more than this field
  -- (the summary above a new issue's description)
  local shown = vim.trim(lines[stray]):gsub("%(upload:.-%)", "(upload:…)")
  if vim.fn.strchars(shown) > 60 then shown = vim.fn.strcharpart(shown, 0, 60) .. "…" end
  return ("tracker: an (upload:…) file must be on a line of its own (a panel's / quote's `> ` may precede it): %s")
    :format(shown)
end

---`args` with every `{key}` replaced (a function replacement: paths may
---contain `%`).
local function expand(args, key, value)
  return vim.tbl_map(function(a) return (a:gsub("{" .. key .. "}", function() return value end)) end, args)
end

local function chooser_cmd()
  local cmd = config.get().ui.file_chooser
  if cmd then return cmd end
  if vim.fn.executable("yazi") == 1 then return { "yazi", "--chooser-file={file}" } end
end

---Pick one or more files. With a chooser (`ui.file_chooser`, else yazi) in a
---floating terminal: select, <CR> confirms, q quits without a choice.
---Without one: a path prompt with file completion.
---@param cb fun(paths: string[])  not called when nothing was picked
function M.choose(cb)
  local cmd = chooser_cmd()
  if not cmd then
    return vim.ui.input({ prompt = "File to upload: ", completion = "file" }, function(p)
      if p and vim.trim(p) ~= "" then cb({ vim.fn.fnamemodify(vim.fn.expand(vim.trim(p)), ":p") }) end
    end)
  end
  local out = vim.fn.tempname()
  local args = expand(cmd, "file", out)
  local buf = vim.api.nvim_create_buf(false, true)
  local w = math.floor(vim.o.columns * 0.85)
  local h = math.floor((vim.o.lines - vim.o.cmdheight) * 0.8)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", style = "minimal", border = config.get().ui.border,
    width = w, height = h, zindex = 70,
    row = math.floor((vim.o.lines - h) / 2) - 1, col = math.floor((vim.o.columns - w) / 2),
    title = " Choose files to upload — <Space> select, <CR> confirm, q cancel ", title_pos = "center",
  })
  local function on_exit()
    vim.schedule(function()
      if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
      if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
      local paths = {}
      local f = io.open(out, "r")
      if f then
        for line in f:lines() do
          line = vim.trim(line)
          if line ~= "" then table.insert(paths, line) end
        end
        f:close()
        os.remove(out)
      end
      if #paths > 0 then cb(paths) end
    end)
  end
  local ok, err = pcall(function()
    if vim.fn.has("nvim-0.11") == 1 then
      vim.fn.jobstart(args, { term = true, on_exit = on_exit })
    else
      vim.fn.termopen(args, { on_exit = on_exit })
    end
  end)
  if not ok then
    pcall(vim.api.nvim_win_close, win, true)
    return require("tracker.notify").error("tracker: can't start " .. args[1] .. ": " .. tostring(err))
  end
  vim.cmd("startinsert")
end

local NO_IMAGE = "no image in the clipboard"
local NOTHING = "clipboard holds no image or file"

---Built-in clipboard → PNG commands. They write to $TRACKER_PASTE_PATH (no
---quoting trouble) and exit non-zero when the clipboard holds no image.
local function default_paste_cmd()
  if vim.fn.has("win32") == 1 then
    -- Windows PowerShell 5.1 (always there); -STA: the clipboard needs it
    return { "powershell.exe", "-NoProfile", "-NonInteractive", "-STA", "-Command",
      "Add-Type -AssemblyName System.Windows.Forms, System.Drawing; "
        .. "$i = [System.Windows.Forms.Clipboard]::GetImage(); if ($i -eq $null) { exit 1 }; "
        .. "$i.Save($env:TRACKER_PASTE_PATH, [System.Drawing.Imaging.ImageFormat]::Png)" }
  elseif vim.fn.has("mac") == 1 then
    if vim.fn.executable("pngpaste") == 1 then return { "pngpaste", "{path}" } end
  elseif vim.env.WAYLAND_DISPLAY and vim.fn.executable("wl-paste") == 1 then
    return { "sh", "-c", 'wl-paste --no-newline --type image/png > "$TRACKER_PASTE_PATH"' }
  elseif vim.fn.executable("xclip") == 1 then
    return { "sh", "-c", 'xclip -selection clipboard -t image/png -o > "$TRACKER_PASTE_PATH"' }
  end
end

---Save the clipboard's image as a PNG under stdpath("cache")/tracker/paste,
---named like Jira names pasted images (image-20261017-120000.png).
---@param cb fun(path: string|nil, err: string|nil)
function M.paste_image(cb)
  local cmd = config.get().ui.paste_image or default_paste_cmd()
  if not cmd then
    return vim.schedule(function() cb(nil, "tracker: no clipboard-image command here — set ui.paste_image") end)
  end
  local dir = vim.fn.stdpath("cache") .. "/tracker/paste"
  vim.fn.mkdir(dir, "p")
  local path = vim.fs.normalize(dir .. "/" .. os.date("image-%Y%m%d-%H%M%S.png"))
  local ok, err = pcall(vim.system, expand(cmd, "path", path), { text = true, env = { TRACKER_PASTE_PATH = path } },
    function(res)
      vim.schedule(function()
        local st = vim.uv.fs_stat(path)
        if res.code ~= 0 or not st or st.size == 0 then
          if st then os.remove(path) end
          return cb(nil, NO_IMAGE)
        end
        cb(path)
      end)
    end)
  if not ok then vim.schedule(function() cb(nil, "tracker: " .. tostring(err)) end) end
end

---Built-in commands printing the clipboard as text: the files copied in a
---file manager (a `text/uri-list`, or paths one per line), else its plain
---text — which may be a path. They exit non-zero when it holds neither.
local function default_files_cmd()
  if vim.fn.has("win32") == 1 then
    -- Windows PowerShell 5.1, as for the image; UTF-8 out: paths aren't ASCII
    return { "powershell.exe", "-NoProfile", "-NonInteractive", "-STA", "-Command",
      "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; "
        .. "$f = Get-Clipboard -Format FileDropList; "
        .. "if ($f) { $f | ForEach-Object { $_.FullName } } else { Get-Clipboard -Raw }" }
  elseif vim.fn.has("mac") == 1 then
    if vim.fn.executable("pbpaste") == 1 then return { "pbpaste" } end
  elseif vim.env.WAYLAND_DISPLAY and vim.fn.executable("wl-paste") == 1 then
    return { "sh", "-c", [[t=$(wl-paste --list-types 2>/dev/null) || exit 1
for m in text/uri-list 'text/plain;charset=utf-8' text/plain UTF8_STRING; do
  if printf '%s\n' "$t" | grep -qxF "$m"; then exec wl-paste --no-newline --type "$m"; fi
done
exit 1]] }
  elseif vim.fn.executable("xclip") == 1 then
    return { "sh", "-c", [[t=$(xclip -selection clipboard -t TARGETS -o 2>/dev/null) || exit 1
for m in text/uri-list UTF8_STRING STRING; do
  if printf '%s\n' "$t" | grep -qxF "$m"; then exec xclip -selection clipboard -t "$m" -o; fi
done
exit 1]] }
  end
end

---A `file://` URI's local path (percent-decoded), nil for any other text.
---@param uri string
---@return string|nil
local function uri_path(uri)
  local host, path = uri:match("^file://([^/]*)(/.*)$")
  if not path then return nil end
  path = path:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  -- file:///C:/x → C:/x
  if vim.fn.has("win32") == 1 and path:match("^/%a:") then path = path:sub(2) end
  if host ~= "" and host ~= "localhost" then path = "//" .. host .. path end
  return path
end

---The files a clipboard text names: a `text/uri-list` (what a file manager
---copies: `file://` URIs, `#` comments) or absolute paths, one per line (`~`
---for the home directory; a quoted one too, as Windows' "Copy as path"
---makes it). Only existing files count: a URI of something else (a
---directory) is left out, and a text with a line that is no file's path
---names none — it is just text. A relative path is text as well: a copied
---word mustn't upload the file of that name in the current directory.
---@param text string
---@return string[]
function M.clipboard_files(text)
  if #text > 65536 then return {} end
  text = text:gsub("^\239\187\191", "") -- a BOM (PowerShell)
  local paths = {}
  for line in vim.gsplit(text, "\r?\n") do
    line = vim.trim(line)
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local path = uri_path(line)
      local uri = path ~= nil
      if not uri then
        if #line > 4096 then return {} end
        line = line:match('^"(.*)"$') or line:match("^'(.*)'$") or line
        path = vim.fs.normalize(line)
        if not (path:match("^/") or path:match("^%a:/")) then return {} end
      end
      local st = vim.uv.fs_stat(path)
      if st and st.type == "file" then
        table.insert(paths, vim.fs.normalize(path))
      elseif not uri then
        return {}
      end
    end
  end
  return paths
end

---What the clipboard holds, as local files: the files copied in a file
---manager, a text that is a file's path, or its image — saved as a PNG
---(see paste_image). `ui.paste_files` / `ui.paste_image` replace the
---built-in commands.
---@param cb fun(paths: string[]|nil, err: string|nil)
function M.clipboard(cb)
  local function image()
    M.paste_image(function(path, err)
      if path then return cb({ path }) end
      cb(nil, err == NO_IMAGE and NOTHING or err)
    end)
  end
  local cmd = config.get().ui.paste_files or default_files_cmd()
  if not cmd then return image() end
  local ok = pcall(vim.system, cmd, { text = true }, function(res)
    vim.schedule(function()
      local paths = res.code == 0 and M.clipboard_files(res.stdout or "") or {}
      if #paths > 0 then return cb(paths) end
      image()
    end)
  end)
  if not ok then image() end
end

return M
