-- Attachments: uploads (multipart), files embedded from the editor's
-- `(upload:…)` lines, the clipboard (image, files), the chooser, the view
-- keys, paste() / attach() from any window.

local h = require("helpers")
local fake = require("fake_provider")
local http = require("tracker.http.client")
local jira = require("tracker.providers.jira")
local files = require("tracker.util.files")

require("tracker.providers").register("fake", "fake_provider")
require("tracker").setup({ default_provider = "fake", providers = { fake = { base_url = "https://fake" } } })
local notes = {}
require("tracker.notify").set_sink(function(msg) table.insert(notes, msg) end)
local config = require("tracker.config")
local window = require("tracker.ui.window")

local PCFG = {
  base_url = "https://example.atlassian.net", login = "me@x.pl", token = "tok",
  fields = { story_points = "customfield_10016", epic_color = "customfield_10013",
             start_date = "customfield_10015", sprint = "customfield_10020" },
}

local function wait_for(pred, what)
  if not vim.wait(5000, pred, 10) then error("timed out waiting for " .. (what or "condition"), 2) end
end
local function lines() return vim.api.nvim_buf_get_lines(0, 0, -1, false) end
local function text() return table.concat(lines(), "\n") end
local function press(lhs)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, "n")) do
    if vim.keycode(m.lhs) == vim.keycode(lhs) then return m.callback() end
  end
  error("no mapping for " .. lhs)
end
local function goto_line(pattern)
  for lnum, l in ipairs(lines()) do
    if l:find(pattern) then
      vim.api.nvim_win_set_cursor(0, { lnum, 0 })
      return lnum, l
    end
  end
  error("no line " .. pattern .. " in\n" .. text())
end
local function calls(kind)
  return vim.tbl_filter(function(c) return c[1] == kind end, fake.calls)
end

---A PNG header claiming w × h (enough for the IHDR reader).
local function write_png(path, w, hgt)
  local function u32(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) end
  local f = assert(io.open(path, "wb"))
  f:write("\137PNG\r\n\26\n" .. u32(13) .. "IHDR" .. u32(w) .. u32(hgt) .. "\8\6\0\0\0")
  f:close()
end

---Stub the transport with responses { status, body?, headers? } in order.
local function stub(list)
  local sent = {}
  http.request = function(opts, cb)
    table.insert(sent, opts)
    local r = table.remove(list, 1) or { status = 200, body = "{}" }
    vim.schedule(function()
      local ok = r.status >= 200 and r.status < 300
      cb({ ok = ok, status = r.status, body = r.body or "", headers = r.headers or {},
           err = not ok and http.describe_error(r.status) or nil })
    end)
  end
  return sent
end
local real_request = http.request

local function run(fn)
  local res, done = {}, false
  fn(function(...)
    res = vim.F.pack_len(...)
    done = true
  end)
  vim.wait(3000, function() return done end, 5)
  assert(done, "callback never ran")
  return vim.F.unpack_len(res)
end

local function ui_test(fn)
  return function()
    local real_select = vim.ui.select
    local ui = vim.deepcopy(config.get().ui)
    notes = {}
    local ok, err = pcall(fn)
    vim.ui.select = real_select
    config.get().ui.paste_image, config.get().ui.file_chooser = ui.paste_image, ui.file_chooser
    config.get().ui.paste_files = ui.paste_files
    pcall(window.close)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then pcall(vim.api.nvim_win_close, win, true) end
    end
    if not ok then error(err, 0) end
  end
end

local T = {}

-- region provider

T["upload: multipart, quoted paths, the XSRF header; results in the paths' order"] = function()
  local sent = stub({ { status = 200, body = vim.json.encode({
    { id = 2, filename = "b;c.txt", mimeType = "text/plain", size = 3 },
    { id = 1, filename = "a.png", mimeType = "image/png", size = 9 },
  }) } })
  local atts = run(function(cb) jira.upload_attachments(PCFG, "ABC-1", { "C:/x/a.png", "C:/x/b;c.txt" }, cb) end)
  http.request = real_request
  h.eq("https://example.atlassian.net/rest/api/3/issue/ABC-1/attachments", sent[1].url)
  h.eq("no-check", sent[1].headers["X-Atlassian-Token"])
  h.eq({ { "file", '@"C:/x/a.png"' }, { "file", '@"C:/x/b;c.txt"' } }, sent[1].form)
  h.eq({ "1", "2" }, vim.tbl_map(function(a) return a.id end, atts))
end

T["comment with an upload line: uploaded, media id from the redirect, embedded inline"] = function()
  local png = vim.fn.tempname() .. ".png"
  write_png(png, 640, 480)
  local name = vim.fs.basename(png)
  local sent = stub({
    { status = 200, body = vim.json.encode({ { id = 500, filename = name } }) },
    { status = 303, headers = { location = "https://api.media.atlassian.com/file/abcd-1234-ef/binary?token=x" } },
    { status = 201, body = vim.json.encode({ id = "c1", body = { type = "doc", version = 1, content = {} } }) },
  })
  local c, err = run(function(cb) jira.add_comment(PCFG, "ABC-1", "see:\n\n" .. files.upload_line(png) .. "\n\nend", cb) end)
  http.request = real_request
  h.eq(nil, err)
  h.truthy(c)
  h.eq("GET", sent[2].method)
  h.eq("https://example.atlassian.net/rest/api/3/attachment/content/500", sent[2].url)
  local doc = vim.json.decode(sent[3].body).body
  local single = doc.content[2]
  h.eq("mediaSingle", single.type)
  h.eq({ type = "file", id = "abcd-1234-ef", collection = "", alt = name, width = 640, height = 480 }, single.content[1].attrs)
  h.eq("end", doc.content[3].content[1].text)
end

T["upload lines inside a panel: uploaded and embedded in the panel, not sent as text"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local pngs, body = {}, {}
  for n = 1, 3 do
    pngs[n] = ("%s/image-%d.png"):format(dir, n)
    write_png(pngs[n], 100 * n, 50)
    table.insert(body, { id = 500 + n, filename = vim.fs.basename(pngs[n]) })
  end
  local sent = stub({
    { status = 200, body = vim.json.encode(body) },
    { status = 303, headers = { location = "https://api.media.atlassian.com/file/aaaa-1/binary" } },
    { status = 303, headers = { location = "https://api.media.atlassian.com/file/aaaa-2/binary" } },
    { status = 303, headers = { location = "https://api.media.atlassian.com/file/aaaa-3/binary" } },
    { status = 201, body = vim.json.encode({ id = "c1", body = { type = "doc", version = 1, content = {} } }) },
  })
  -- as written in the editor: three pasted screenshots in an Info panel,
  -- then a second panel
  local md = table.concat({
    "> [!INFO]",
    "> " .. files.upload_line(pngs[1]),
    "> " .. files.upload_line(pngs[2]),
    "> " .. files.upload_line(pngs[3]),
    "",
    "> [!SUCCESS]",
    "> **Commit:** abc",
  }, "\n")
  local c, err = run(function(cb) jira.add_comment(PCFG, "ABC-1", md, cb) end)
  http.request = real_request
  h.eq(nil, err)
  h.truthy(c)
  h.eq({ "POST", "GET", "GET", "GET", "POST" }, vim.tbl_map(function(s) return s.method end, sent))
  h.eq(3, #sent[1].form) -- one multipart request with the three files
  local raw = sent[5].body
  h.truthy(not raw:find("upload:", 1, true), raw)
  local doc = vim.json.decode(raw).body
  h.eq({ "panel", "panel" }, vim.tbl_map(function(n) return n.type end, doc.content))
  local info = doc.content[1]
  h.eq("info", info.attrs.panelType)
  h.eq({ "mediaSingle", "mediaSingle", "mediaSingle" }, vim.tbl_map(function(n) return n.type end, info.content))
  h.eq({ "aaaa-1", "aaaa-2", "aaaa-3" }, vim.tbl_map(function(n) return n.content[1].attrs.id end, info.content))
  h.eq(300, info.content[3].content[1].attrs.width)
  h.eq("success", doc.content[2].attrs.panelType)

  -- read back, such a line is an image line of the view (drawn, <CR> opens it)
  local images = require("tracker.ui.images")
  h.eq({ "image-1.png" }, images.placeholder_names("> [attachment: image-1.png](adf:1)"))
end

T["an upload that can't be embedded (table cell, mid-text, task item) fails before any request"] = function()
  local png = vim.fn.tempname() .. ".png"
  write_png(png, 10, 10)
  local line = files.upload_line(png)
  for _, md in ipairs({
    "| a | b |\n| --- | --- |\n| " .. line .. " | x |",
    "see " .. line,
    "- [ ] " .. line,
  }) do
    local sent = stub({})
    local c, err = run(function(cb) jira.add_comment(PCFG, "ABC-1", md, cb) end)
    h.eq(nil, c)
    h.truthy(err and err:find("line of its own", 1, true), tostring(err))
    local created, cerr = run(function(cb)
      jira.create_issue(PCFG, { project = "ABC", type_id = "1", summary = "S", description = md }, cb)
    end)
    h.eq(nil, created)
    h.truthy(cerr and cerr:find("line of its own", 1, true), tostring(cerr))
    h.eq(0, #sent)
  end
  http.request = real_request
  -- code only shows the syntax: sent as it is
  h.eq(false, jira.has_uploads("`" .. line .. "`\n\n```\n" .. line .. "\n```"))
  h.eq(nil, jira.upload_error("`![a.png](upload:C:/a.png)` on a line"))
end

T["create with an upload line: created first, then uploaded and the description set"] = function()
  local png = vim.fn.tempname() .. ".png"
  write_png(png, 10, 10)
  local sent = stub({
    { status = 201, body = vim.json.encode({ id = "9", key = "ABC-9" }) },
    { status = 200, body = vim.json.encode({ { id = 7, filename = vim.fs.basename(png) } }) },
    { status = 303, headers = { location = "https://api.media.atlassian.com/file/feed-1/binary" } },
    { status = 204 },
  })
  local issue = run(function(cb)
    jira.create_issue(PCFG, { project = "ABC", type_id = "1", summary = "S", description = "x\n\n" .. files.upload_line(png) }, cb)
  end)
  http.request = real_request
  h.eq("ABC-9", issue.key)
  h.eq(nil, issue.warning)
  h.eq(nil, vim.json.decode(sent[1].body).fields.description) -- no files yet
  h.eq({ "POST", "POST", "GET", "PUT" }, vim.tbl_map(function(s) return s.method end, sent))
  h.eq("https://example.atlassian.net/rest/api/3/issue/ABC-9/attachments", sent[2].url)
  local desc = vim.json.decode(sent[4].body).fields.description
  h.eq("feed-1", desc.content[2].content[1].attrs.id)
end

T["a non-image upload becomes a file card; a missing file fails before any request"] = function()
  local txt = vim.fn.tempname() .. ".log"
  vim.fn.writefile({ "x" }, txt)
  h.truthy(files.upload_line(txt):match("^%[attachment: "), files.upload_line(txt))
  local sent = stub({
    { status = 200, body = vim.json.encode({ { id = 8, filename = vim.fs.basename(txt) } }) },
    { status = 303, headers = { location = "https://api.media.atlassian.com/file/f00d/binary" } },
  })
  local md, stash = run(function(cb) jira.resolve_uploads(PCFG, "ABC-1", files.upload_line(txt), nil, cb) end)
  h.eq("mediaGroup", stash[1].type)
  h.truthy(md:find("(adf:1)", 1, true), md)
  sent = stub({})
  local res, _, err = run(function(cb) jira.resolve_uploads(PCFG, "ABC-1", "![x.png](upload:C:/nope/x.png)", nil, cb) end)
  http.request = real_request
  h.eq(nil, res)
  h.truthy(err:find("not found", 1, true), err)
  h.eq(0, #sent)
end

-- endregion

-- region UI

---A command that runs this nvim on a tiny Lua script (cross-platform stand-in
---for PowerShell / wl-paste / yazi).
local function nvim_script(body)
  local script = vim.fn.tempname() .. ".lua"
  vim.fn.writefile(vim.split(body, "\n"), script)
  return { vim.v.progpath, "--clean", "--headless", "-l", script }
end

---The clipboard for a test — never the machine's: `text` is what it holds
---as text (nil: none), `image` whether it holds an image.
local function clipboard(text, image)
  if text then
    local out = vim.fn.tempname()
    vim.fn.writefile(vim.split(text, "\n"), out, "b")
    config.get().ui.paste_files = nvim_script(("io.stdout:write(table.concat(vim.fn.readfile(%q, 'b'), '\\n'))"):format(out))
  else
    config.get().ui.paste_files = nvim_script("os.exit(1)")
  end
  if image then
    local cmd = nvim_script([[local f = io.open(arg[1], "wb") f:write("\137PNG\r\n\26\n0000IHDR") f:close()]])
    table.insert(cmd, "{path}")
    config.get().ui.paste_image = cmd
  else
    config.get().ui.paste_image = nvim_script("os.exit(1)")
  end
end

---An existing file (its content doesn't matter).
local function touch(name)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local path = vim.fs.normalize(dir .. "/" .. name)
  vim.fn.writefile({ "x" }, path)
  return path
end

---`path` as the path of a `file://` URI: a drive path gets the slash it
---has there (file:///C:/x).
local function uri_path(path)
  return (path:match("^%a:") and "/" or "") .. path
end

---`fn` with `name` as the current git branch.
local function on_branch(name, fn)
  local git = require("tracker.util.git")
  local real = git.current_branch
  git.current_branch = function() return name end
  local ok, err = pcall(fn)
  git.current_branch = real
  if not ok then error(err, 0) end
end

local function noted(part)
  return vim.iter(notes):any(function(n) return n:find(part, 1, true) ~= nil end)
end

T["clipboard text → files: a uri-list (percent-encoded, comments, CRLF), paths, quoted; prose names none"] = function()
  local a, b = touch("a b.png"), touch("zażółć.pdf")
  local dir = vim.fs.dirname(a)
  local function uri(path)
    return "file://" .. uri_path(path):gsub("[^%w/._-]", function(c) return ("%%%02X"):format(c:byte()) end)
  end
  -- what a file manager copies; the directory is no file to upload
  h.eq({ a, b }, files.clipboard_files("# copied\r\n" .. uri(a) .. "\r\n" .. uri(dir) .. "\r\n" .. uri(b) .. "\r\n"))
  h.eq({ a }, files.clipboard_files("file://localhost" .. uri_path(a):gsub(" ", "%%20")))
  -- a path as text, also quoted ("Copy as path") and with a trailing newline
  h.eq({ b }, files.clipboard_files(b .. "\n"))
  h.eq({ a }, files.clipboard_files('"' .. a .. '"'))
  h.eq({ a, b }, files.clipboard_files(a .. "\n" .. b))
  -- text: a missing file, a directory, a line that is no path next to one that is
  h.eq({}, files.clipboard_files(a .. ".missing"))
  h.eq({}, files.clipboard_files(dir))
  h.eq({}, files.clipboard_files("see\n" .. a))
  h.eq({}, files.clipboard_files("https://example.com/a.png"))
  h.eq({}, files.clipboard_files(""))
  -- a relative path is text too: a copied word never uploads the file of
  -- that name in the current directory
  local cwd = vim.fn.getcwd()
  vim.fn.chdir(dir)
  local rel = files.clipboard_files(vim.fs.basename(a))
  vim.fn.chdir(cwd)
  h.eq({}, rel)
  -- a BOM before the first path (PowerShell)
  h.eq({ b }, files.clipboard_files("\239\187\191" .. b .. "\r\n"))
end

T["clipboard(): copied files win over an image; else the image as a PNG; else an error"] = ui_test(function()
  local a = touch("report.pdf")
  clipboard("file://" .. uri_path(a), true)
  h.eq({ { a } }, { (run(files.clipboard)) })
  clipboard("just some text", true)
  local paths = run(files.clipboard)
  h.truthy(#paths == 1 and paths[1]:match("image%-%d+%-%d+%.png$"), vim.inspect(paths))
  clipboard(nil, true)
  h.truthy(run(files.clipboard)[1]:match("%.png$"))
  clipboard("just some text", false)
  h.eq({ nil, "clipboard holds no image or file" }, { run(files.clipboard) })
  clipboard(nil, false)
  h.eq({ nil, "clipboard holds no image or file" }, { run(files.clipboard) })
end)

T["editor <C-v>: the clipboard image becomes an upload line at the cursor"] = ui_test(function()
  clipboard(nil, true)
  require("tracker.ui.editor").open({ title = "t", text = "before", on_submit = function() end })
  press("<C-v>")
  wait_for(function() return text():find("upload:", 1, true) end, "pasted")
  local l = lines()
  h.eq("before", l[1])
  h.truthy(l[2]:match("^!%[image%-%d+%-%d+%.png%]%(upload:.+%.png%)$"), l[2])
  h.eq("", l[3])
end)

T["editor <C-v>: files copied in a file manager become upload lines, an image inline"] = ui_test(function()
  local a, b = touch("shot.png"), touch("report.pdf")
  clipboard("file://" .. uri_path(a) .. "\r\nfile://" .. uri_path(b) .. "\r\n", true)
  require("tracker.ui.editor").open({ title = "t", text = "before", on_submit = function() end })
  press("<C-v>")
  wait_for(function() return text():find("upload:", 1, true) end, "pasted")
  h.eq({ "before", ("![shot.png](upload:%s)"):format(a), ("[attachment: report.pdf](upload:%s)"):format(b), "" }, lines())
end)

T["editor <C-v> without an image or a file in the clipboard: a note, nothing inserted"] = ui_test(function()
  clipboard("text, not a path", false)
  require("tracker.ui.editor").open({ title = "t", text = "before", on_submit = function() end })
  press("<C-v>")
  wait_for(function() return vim.tbl_contains(notes, "clipboard holds no image or file") end, "note")
  h.eq({ "before" }, lines())
end)

T["editor: no <C-/> menu any more — panels and code blocks are the user's own keys"] = ui_test(function()
  local buf = require("tracker.ui.editor").open({ title = "t", text = "x", on_submit = function() end })
  for _, mode in ipairs({ "n", "i", "x" }) do
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
      h.truthy(vim.keycode(m.lhs) ~= vim.keycode("<C-/>") and vim.keycode(m.lhs) ~= vim.keycode("<C-_>"), mode .. " " .. m.lhs)
    end
  end
  h.eq(nil, require("tracker.ui.editor").insert_block)
end)

T["paste() in the editor: upload lines at the cursor, nothing uploaded yet"] = ui_test(function()
  fake.reset()
  local a = touch("report.pdf")
  clipboard(a, false)
  require("tracker.ui.editor").open({ title = "t", text = "before", on_submit = function() end })
  vim.cmd("stopinsert")
  require("tracker").paste()
  wait_for(function() return text():find("upload:", 1, true) end, "pasted")
  h.eq({ "before", ("[attachment: report.pdf](upload:%s)"):format(a), "" }, lines())
  h.eq(0, #calls("upload"))
end)

T["attach() in the editor: the chooser's files as upload lines"] = ui_test(function()
  fake.reset()
  local a = touch("shot.png")
  local cmd = nvim_script(([[local f = io.open(arg[1], "w") f:write(%q) f:close()]]):format(a))
  table.insert(cmd, "{file}")
  config.get().ui.file_chooser = cmd
  local buf = require("tracker.ui.editor").open({ title = "t", text = "", on_submit = function() end })
  vim.cmd("stopinsert")
  require("tracker").attach()
  wait_for(function() return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("upload:", 1, true) end, "chosen")
  h.eq({ ("![shot.png](upload:%s)"):format(a), "" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  h.eq(0, #calls("upload"))
end)

T["paste() in an issue view uploads to that issue and reloads it"] = ui_test(function()
  fake.reset()
  clipboard(nil, true)
  require("tracker").issue("FAKE-2")
  wait_for(function() return text():find("## Attachments (0)", 1, true) end, "issue")
  require("tracker").paste()
  wait_for(function() return #calls("upload") == 1 end, "upload")
  h.eq("FAKE-2", calls("upload")[1][2])
  h.truthy(calls("upload")[1][3][1]:match("image%-%d+%-%d+%.png$"), vim.inspect(calls("upload")[1]))
  wait_for(function() return text():find("## Attachments (1)", 1, true) end, "reloaded")
end)

T["paste() / attach() in a list: the issue under the cursor; none there: a note"] = ui_test(function()
  fake.reset()
  local a, b = touch("a.txt"), touch("b.txt")
  clipboard(a, false)
  local cmd = nvim_script(([[local f = io.open(arg[1], "w") f:write(%q) f:close()]]):format(b))
  table.insert(cmd, "{file}")
  config.get().ui.file_chooser = cmd
  require("tracker").search("all")
  wait_for(function() return text():find("FAKE-2", 1, true) end, "list")
  goto_line("FAKE%-1 ")
  require("tracker").paste()
  wait_for(function() return #calls("upload") == 1 end, "upload")
  h.eq({ "upload", "FAKE-1", { a } }, calls("upload")[1])
  goto_line("FAKE%-2 ")
  require("tracker").attach()
  wait_for(function() return #calls("upload") == 2 end, "upload of the chosen file")
  h.eq({ "upload", "FAKE-2", { b } }, calls("upload")[2])
end)

T["paste() on a board: the card under the cursor; attach() on the sprints view: no issue there"] = ui_test(function()
  fake.reset()
  local a = touch("a.txt")
  clipboard(a, false)
  require("tracker").board()
  wait_for(function() return text():find("DOING (1)", 1, true) end, "board")
  goto_line("FAKE%-1")
  require("tracker").paste()
  wait_for(function() return #calls("upload") == 1 end, "upload")
  h.eq({ "upload", "FAKE-1", { a } }, calls("upload")[1])
  -- a view that lists no issues: a note — never the branch's issue instead
  press("S")
  wait_for(function() return text():find("#60 Now", 1, true) end, "sprints")
  on_branch("fake-2-fix", function()
    require("tracker").paste()
    vim.wait(200)
  end)
  h.truthy(noted("no issue under the cursor"), vim.inspect(notes))
  h.eq(1, #calls("upload"))
end)

T["paste() in any other window: the branch's issue, after a yes naming the files and the key"] = ui_test(function()
  fake.reset()
  local a = touch("report.pdf")
  clipboard(a, false)
  local asked = {}
  on_branch("fake-2-login-form", function()
    -- Cancel: nothing goes up
    vim.ui.select = function(items, o, cb)
      table.insert(asked, { items, o.prompt })
      cb("Cancel")
    end
    require("tracker").paste()
    wait_for(function() return #asked == 1 end, "asked")
    h.eq({ { "Attach", "Cancel" }, "Attach report.pdf to FAKE-2?" }, asked[1])
    h.eq(0, #calls("upload"))
    -- dismissed (<Esc>): the same
    vim.ui.select = function(_, _, cb) table.insert(asked, true) cb(nil) end
    require("tracker").paste()
    wait_for(function() return #asked == 2 end, "asked again")
    h.eq(0, #calls("upload"))
    vim.ui.select = function(_, _, cb) cb("Attach") end
    require("tracker").paste()
    wait_for(function() return #calls("upload") == 1 end, "upload")
    h.eq({ "upload", "FAKE-2", { a } }, calls("upload")[1])
    wait_for(function() return noted("FAKE-2: attached") end, "note")
  end)
  -- no tracker window was opened for it
  h.eq(0, window.depth())
end)

T["paste() / attach() on a branch without an issue: a warning, the clipboard isn't even read"] = ui_test(function()
  fake.reset()
  local read = vim.fn.tempname()
  config.get().ui.paste_files = nvim_script(("io.open(%q, 'w'):close()"):format(read))
  config.get().ui.paste_image = nvim_script("os.exit(1)")
  config.get().ui.file_chooser = nvim_script(("io.open(%q, 'w'):close()"):format(read))
  vim.ui.select = function() error("asked") end
  on_branch("main", function()
    require("tracker").paste()
    require("tracker").attach()
    vim.wait(300)
  end)
  h.truthy(noted("no issue in the branch name"), vim.inspect(notes))
  h.eq(0, vim.fn.filereadable(read))
  h.eq(0, #calls("upload"))
end)

T["issue view: e on Attachments → chooser → upload; D on an attachment deletes it"] = ui_test(function()
  fake.reset()
  local a = vim.fn.tempname() .. ".png"
  local b = vim.fn.tempname() .. ".pdf"
  local cmd = nvim_script(([[local f = io.open(arg[1], "w") f:write(%q .. "\n" .. %q .. "\n") f:close()]]):format(a, b))
  table.insert(cmd, "{file}")
  config.get().ui.file_chooser = cmd
  require("tracker").issue("FAKE-2")
  wait_for(function() return text():find("## Attachments (0)", 1, true) end, "issue")
  goto_line("## Attachments")
  press("e")
  wait_for(function() return #calls("upload") == 1 end, "upload")
  h.eq({ "upload", "FAKE-2", { a, b } }, calls("upload")[1])
  wait_for(function() return text():find("## Attachments (2)", 1, true) end, "reloaded")
  vim.ui.select = function(items, _, cb) cb(items[1]) end
  goto_line(vim.pesc(vim.fs.basename(b)))
  press("D")
  wait_for(function() return #calls("delete_attachment") == 1 end, "delete")
  wait_for(function() return text():find("## Attachments (1)", 1, true) end, "one left")
  h.eq(0, #calls("delete"))
end)

T["list U uploads to the issue under the cursor"] = ui_test(function()
  fake.reset()
  local a = vim.fn.tempname() .. ".txt"
  local cmd = nvim_script(([[local f = io.open(arg[1], "w") f:write(%q) f:close()]]):format(a))
  table.insert(cmd, "{file}")
  config.get().ui.file_chooser = cmd
  require("tracker").search("all")
  wait_for(function() return text():find("FAKE-2", 1, true) end, "list")
  goto_line("FAKE%-1 ")
  press("U")
  wait_for(function() return #calls("upload") == 1 end, "upload")
  h.eq({ "upload", "FAKE-1", { a } }, calls("upload")[1])
end)

-- endregion


-- region gx never hands the OS a pseudo-URL

local function capture_open(fn)
  local real, opened = vim.ui.open, {}
  vim.ui.open = function(p) table.insert(opened, p) return nil end
  local ok, err = pcall(fn, opened)
  vim.ui.open = real
  if not ok then error(err, 0) end
end

T["gx on an (adf:N) image line opens the attachment file — in section and free mode"] = ui_test(function()
  capture_open(function(opened)
    fake.reset()
    require("tracker").issue("FAKE-1")
    wait_for(function() return text():find("(adf:1)", 1, true) end, "issue")
    goto_line("%(adf:1%)")
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_win_get_cursor(0)[1], 5 })
    press("gx")
    wait_for(function() return #opened == 1 end, "opened")
    h.truthy(opened[1]:match("shot%.png$"), opened[1])
    -- free mode: the view keys step aside, gx stays ours
    press("v")
    press("gx")
    wait_for(function() return #opened == 2 end, "opened in free mode")
    h.truthy(opened[2]:match("shot%.png$"), opened[2])
    for _, p in ipairs(opened) do h.truthy(not p:find("adf:", 1, true), p) end
    press("<Esc>")
    -- back in section mode gx is the section-mode one again
    h.truthy(vim.iter(vim.api.nvim_buf_get_keymap(0, "n")):any(function(m) return m.lhs == "j" end), "keys restored")
  end)
end)

T["gx in the editor: an upload line opens the local file, never 'upload:'"] = ui_test(function()
  capture_open(function(opened)
    require("tracker.ui.editor").open({ title = "t", text = "![a.png](upload:C:/tmp/a.png)", on_submit = function() end })
    vim.cmd("stopinsert")
    press("gx")
    h.eq({ "C:/tmp/a.png" }, opened)
  end)
end)

T["a tracker that takes no files and has no links: said before anything is picked, no Links section"] = ui_test(function()
  fake.reset()
  local caps = fake.capabilities
  fake.capabilities = vim.tbl_extend("force", {}, caps, { upload = false, links = false, boards = false, move = false })
  local ok, err = pcall(function()
    clipboard(nil, true)
    require("tracker").issue("FAKE-2")
    wait_for(function() return text():find("## Attachments (0)", 1, true) end, "issue")
    h.eq(nil, text():find("## Links", 1, true))
    h.truthy(text():find("## Comments", 1, true), text())
    -- `e` on the Attachments header, paste() and attach(): a note, no chooser, no upload
    for n, l in ipairs(lines()) do
      if l:find("^## Attachments") then vim.api.nvim_win_set_cursor(0, { n, 0 }) end
    end
    for _, act in ipairs({ function() press("e") end, require("tracker").paste, require("tracker").attach }) do
      notes = {}
      require("tracker.notify").set_sink(function(msg) table.insert(notes, msg) end)
      act()
      vim.wait(100)
      h.truthy(#notes == 1 and notes[1]:find("takes no files", 1, true), vim.inspect(notes))
    end
    h.eq(0, #calls("upload"))
  end)
  fake.capabilities = caps
  if not ok then error(err, 0) end
end)

-- endregion


return T
