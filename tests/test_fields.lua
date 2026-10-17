-- The issue view and the `K` preview, character for character, for a tracker
-- that describes no fields of its own (Jira, the fake): what they showed
-- before providers could describe their fields is what they show now.
--
-- The expected text lives in tests/fixtures/snapshots/; a deliberate change
-- of the layout rewrites it:  TRACKER_SNAPSHOT=write nvim -l tests/run.lua test_fields

local h = require("helpers")
local fake = require("fake_provider")

require("tracker.providers").register("fake", "fake_provider")
require("tracker").setup({
  default_provider = "fake",
  providers = { fake = { base_url = "https://fake" } },
})
local messages = {}
require("tracker.notify").set_sink(function(msg) table.insert(messages, msg) end)

local window = require("tracker.ui.window")

local DIR = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))) .. "/fixtures/snapshots"

local function wait_for(pred, what)
  if not vim.wait(3000, pred, 10) then
    error("timed out waiting for " .. (what or "condition") .. "\nmessages: " .. vim.inspect(messages), 2)
  end
end

local function text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
end

---Compare `actual` with the stored snapshot `name` (or store it).
local function snapshot(name, actual)
  local path = DIR .. "/" .. name .. ".txt"
  if vim.env.TRACKER_SNAPSHOT == "write" then
    vim.fn.mkdir(DIR, "p")
    local f = assert(io.open(path, "wb"))
    f:write(actual)
    f:close()
    return
  end
  local f = assert(io.open(path, "rb"), "no snapshot " .. path .. " (TRACKER_SNAPSHOT=write creates it)")
  local expected = f:read("*a")
  f:close()
  h.eq(vim.split(expected, "\n", { plain = true }), vim.split(actual, "\n", { plain = true }), "snapshot " .. name)
end

local TODO = { id = "1", name = "To Do", category = "todo" }
local DONE = { id = "3", name = "Done", category = "done" }
local ANNA = { id = "u2", name = "Anna Nowak" }

---Issues that use every part of the view.
local function seed()
  fake.reset()
  local epic = { key = "FAKE-E", summary = "Stability", type = { id = "ep", name = "Epic", subtask = false, level = 1 } }
  local full = fake.issues[1]
  full.priority, full.priority_id = "High", "2"
  full.reporter = ANNA
  full.labels = { "backend", "urgent" }
  full.story_points = 5
  full.parent = epic
  full.created = "2026-10-01T08:30:00.000+0200"
  full.lossy = { "a table" }
  full.subtasks = {
    { key = "FAKE-7", summary = "Write the tests", status = DONE, type = { id = "st", name = "Sub-task", subtask = true, level = -1 } },
    { key = "FAKE-8", summary = "Update the docs", status = TODO, type = { id = "st", name = "Sub-task", subtask = true, level = -1 } },
  }
  full.links = {
    { id = "L1", type = "Blocks", direction = "outward", label = "blocks",
      issue = { key = "FAKE-2", summary = "Second issue", status = TODO, type = { id = "t", name = "Bug", subtask = false } } },
    { id = "L2", type = "Blocks", direction = "inward", label = "is blocked by",
      issue = { key = "FAKE-9", summary = "Elsewhere", status = DONE, type = { id = "t", name = "Task", subtask = false } } },
    { id = "L3", type = "Blocks", direction = "outward", label = "blocks",
      issue = { key = "FAKE-10", summary = "Another one", status = TODO, type = { id = "t", name = "Story", subtask = false } } },
  }
  table.insert(full.attachments, { id = "12", filename = "notes.pdf", mime = "application/pdf", size = 3 * 1024 * 1024,
    author = ANNA, created = "2026-10-02T08:30:00.000+0200" })
  table.insert(fake.comments["FAKE-1"], { id = "c2", author = ANNA, body = "second\n\ncomment",
    created = "2026-10-16T11:00:00.000+0200", updated = "2026-10-17T12:00:00.000+0200" })
  table.insert(fake.issues, {
    provider = "fake", id = "7", key = "FAKE-7", summary = "Write the tests", url = "https://fake/browse/FAKE-7",
    status = DONE, type = { id = "st", name = "Sub-task", subtask = true, level = -1 }, labels = {}, subtasks = {},
    parent = { key = "FAKE-1", summary = "First issue", type = { id = "t", name = "Task", subtask = false } },
    description = "", lossy = {}, updated = "2026-10-16T09:00:00.000+0200",
  })
  table.insert(fake.issues, {
    provider = "fake", id = "20", key = "FAKE-E", summary = "Stability", url = "https://fake/browse/FAKE-E",
    status = TODO, type = epic.type, labels = {}, subtasks = {},
    description = "The epic", lossy = {}, updated = "2026-10-16T09:00:00.000+0200",
  })
end

---The whole buffer of the issue view of `key`.
local function issue_text(key)
  require("tracker").issue(key)
  wait_for(function() return vim.bo.filetype == "tracker_issue" and text():find("## Comments", 1, true) end, "the issue " .. key)
  local out = text()
  window.close_all()
  return out
end

local T = {}

T["issue view: a standard issue with everything on it"] = function()
  seed()
  snapshot("issue_standard", issue_text("FAKE-1"))
end

T["issue view: a bare issue"] = function()
  seed()
  snapshot("issue_bare", issue_text("FAKE-2"))
end

T["issue view: a sub-task shows its parent"] = function()
  seed()
  snapshot("issue_subtask", issue_text("FAKE-7"))
end

T["issue view: an epic has no epic row"] = function()
  seed()
  snapshot("issue_epic", issue_text("FAKE-E"))
end

T["preview: the fields of a full and of a bare issue"] = function()
  seed()
  local preview = require("tracker.ui.preview")
  for _, key in ipairs({ "FAKE-1", "FAKE-2", "FAKE-7" }) do
    local wins = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do wins[w] = true end
    preview.toggle({ key = key, summary = "x" }, {})
    local buf
    wait_for(function()
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if not wins[w] then
          buf = vim.api.nvim_win_get_buf(w)
          return text(buf):find("Updated", 1, true) ~= nil
        end
      end
    end, "the preview of " .. key)
    snapshot("preview_" .. key:lower(), text(buf))
    preview.close()
  end
end

return T
