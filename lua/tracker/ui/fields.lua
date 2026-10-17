-- The fields of an issue: how each reads (a row of the issue view and of the
-- preview) and how it is edited — shared by the list (`S`, `L`), the issue
-- view (`e` on a section) and the field menu (`E`).
--
-- Which fields an issue has is the provider's to say (api.fields, see
-- providers/init.lua FIELDS); the kinds of field are known here.
--
-- Every editor takes the issue as the caller has it (a list row or a full
-- issue) and `done()` to refresh the view after a successful change.

local M = {}

local api = require("tracker.api")
local notify = require("tracker.notify")
local actions = require("tracker.ui.actions")
local icons = require("tracker.ui.icons")
local editor = require("tracker.ui.editor")
local drafts = require("tracker.ui.drafts")
local view = require("tracker.ui.view")
local hl = require("tracker.ui.highlights")

local WARN = vim.log.levels.WARN

local function project_of(issue) return api.key_project(issue.key) end

local function is_subtask(i) return i.type and (i.type.subtask or (i.type.level or 0) < 0) end
local function is_epic(i) return i.type and (i.type.level or 0) >= 1 end

---The provider an issue is of, for calls that ask about its fields.
local function of(issue)
  return issue.provider and { provider = issue.provider } or nil
end

-- region Descriptors

---The fields of `issue`'s tracker, see providers/init.lua FIELDS.
---@return TrackerField[]
function M.all(issue)
  return api.fields(of(issue))
end

---The descriptor of field `id` on `issue`'s tracker.
---@return TrackerField|nil
function M.descriptor(id, issue)
  local found
  for _, d in ipairs(M.all(issue)) do
    -- two fields can share an id's meaning for different kinds of issue
    -- (none do today); the one this issue has wins
    if d.id == id and (not found or M.applies(d, issue)) then found = d end
  end
  return found
end

---Whether `issue` is of a kind that has field `d` (its `on`).
---@param d TrackerField
function M.applies(d, issue)
  if not d.on then return true end
  local kind = is_subtask(issue) and "subtask" or (is_epic(issue) and "epic" or "standard")
  return vim.tbl_contains(d.on, kind)
end

---The value of field `d` on `issue`.
function M.value(d, issue)
  return issue[d.key or d.id]
end

---Whether `issue` has a value for `d` worth a row.
function M.is_set(d, issue)
  if d.kind == "info" and d.text then return d.text(issue) ~= nil end
  local v = M.value(d, issue)
  if v == nil or v == false or v == "" then return false end
  if d.kind == "duration" then return (v.estimate or 0) > 0 or (v.spent or 0) > 0 end
  if type(v) == "table" and (d.kind == "users" or d.kind == "labels" or d.kind == "reactions") then return #v > 0 end
  return true
end

---Emoji reactions as chunks of a line: "👍 3  🎉 1", mine set apart.
---@param list TrackerReaction[]
---@return table[] chunks
function M.reactions(list)
  local chunks = {}
  for n, r in ipairs(list) do
    table.insert(chunks, { (n > 1 and "  " or "") .. actions.reaction_glyph(r.name) .. " " .. r.count,
      r.mine and "TrackerFilter" or "TrackerMuted" })
  end
  return chunks
end

---Whether the row of `d` shows for `issue`.
function M.shown(d, issue)
  return M.applies(d, issue) and (not d.optional or M.is_set(d, issue))
end

---Seconds as GitLab writes a duration: 12600 → "3h 30m" (8-hour days,
---5-day weeks).
---@param seconds integer
---@return string
function M.duration(seconds)
  local parts, left = {}, math.floor(seconds or 0)
  for _, unit in ipairs({ { "w", 5 * 8 * 3600 }, { "d", 8 * 3600 }, { "h", 3600 }, { "m", 60 } }) do
    local n = math.floor(left / unit[2])
    if n > 0 then
      table.insert(parts, n .. unit[1])
      left = left - n * unit[2]
    end
  end
  return #parts > 0 and table.concat(parts, " ") or "0m"
end

---The value of field `d` as chunks of a view line.
---@param d TrackerField
---@param i TrackerIssue
---@return table[] chunks  { text, hl? }
function M.render(d, i)
  local v = M.value(d, i)
  local empty = { { d.empty or "-", "TrackerMuted" } }
  if d.kind == "status" then
    return { { view.status_name(i.status and i.status.name), hl.status(i.status) } }
  elseif d.kind == "type" then
    local icon, icon_hl = icons.type(i.type)
    return { { icon .. " ", icon_hl }, { i.type and i.type.name or "?", "TrackerType" } }
  elseif d.kind == "priority" then
    local icon, icon_hl = icons.priority(i)
    return { { icon .. " ", icon_hl }, { i.priority or "-" } }
  elseif d.kind == "user" then
    return v and { { v.name or "?", "TrackerUser" } } or empty
  elseif d.kind == "users" then
    if type(v) ~= "table" or #v == 0 then return empty end
    return { { table.concat(vim.tbl_map(function(u) return u.name or "?" end, v), ", "), "TrackerUser" } }
  elseif d.kind == "labels" then
    return { { type(v) == "table" and #v > 0 and table.concat(v, ", ") or "-", "TrackerLabel" } }
  elseif d.kind == "number" then
    return { { type(v) == "number" and tostring(v) or "-", "TrackerPoints" } }
  elseif d.kind == "issue" then
    return v and { { v.key, "TrackerKey" }, { "  " .. (v.summary or "") } } or empty
  elseif d.kind == "option" then
    if type(v) == "table" then return { { v.name or tostring(v.id) } } end
    return v and { { tostring(v) } } or empty
  elseif d.kind == "date" then
    return type(v) == "string" and v ~= "" and { { v } } or empty
  elseif d.kind == "toggle" then
    return { { v and "yes" or "no", not v and "TrackerMuted" or nil } }
  elseif d.kind == "reactions" then
    return type(v) == "table" and #v > 0 and M.reactions(v) or empty
  elseif d.kind == "duration" then
    if type(v) ~= "table" or not M.is_set(d, i) then return empty end
    local parts = {}
    if (v.spent or 0) > 0 then table.insert(parts, "spent " .. (v.human_spent or M.duration(v.spent))) end
    if (v.estimate or 0) > 0 then table.insert(parts, "estimate " .. (v.human_estimate or M.duration(v.estimate))) end
    return { { table.concat(parts, " · ") } }
  end
  local text = d.text and d.text(i)
  if text == nil and v ~= nil and type(v) ~= "table" then text = tostring(v) end
  return text and { { text } } or empty
end

-- endregion

-- region Editors

---Run api.update and report.
local function update(issue, fields, what, done)
  api.update(issue.key, fields, function(ok, err)
    if not ok then return notify.error(err) end
    notify.send("actions", ("%s: %s updated"):format(issue.key, what))
    if done then done() end
  end)
end

function M.summary(issue, done)
  vim.ui.input({ prompt = issue.key .. " summary: ", default = issue.summary }, function(text)
    if not text then return end
    text = vim.trim(text)
    if text == "" then return notify.send("actions", "summary can't be empty", WARN) end
    if text == issue.summary then return end
    update(issue, { summary = text }, "summary", done)
  end)
end

---Description in the Markdown popup. A list row has no description: fetch
---the issue first.
function M.description(issue, done)
  local function open(full)
    local lossy = full.lossy or {}
    local function go()
      local dkey = "description:" .. full.key
      local draft = drafts.get(dkey)
      local text = draft or full.description or ""
      editor.open({
        title = " Description of " .. full.key .. (draft and " (draft) " or " "),
        text = text,
        attachments = full.attachments,
        large = true,
        on_close = drafts.keeper(dkey, full.description, text),
        on_submit = function(body, finish)
          if vim.trim(body) == vim.trim(full.description or "") then
            drafts.clear(dkey)
            return finish(true)
          end
          api.update(full.key, { description = body }, function(ok, err)
            if not ok then
              notify.error(err)
              return finish(false)
            end
            notify.send("actions", full.key .. ": description updated")
            drafts.clear(dkey)
            finish(true)
            if done then done() end
          end)
        end,
      })
    end
    if #lossy == 0 then return go() end
    vim.ui.select({ "Edit anyway", "Cancel" }, {
      prompt = ("The description contains %s — saving from Markdown drops them"):format(table.concat(lossy, ", ")),
    }, function(choice)
      if choice == "Edit anyway" then go() end
    end)
  end
  if issue.description ~= nil then return open(issue) end
  api.get_issue(issue.key, function(full, err)
    if not full then return notify.error(err) end
    open(full)
  end)
end

function M.priority(issue, done)
  api.priorities(function(list, err)
    if not list then return notify.error(err) end
    vim.ui.select(list, {
      prompt = issue.key .. " priority",
      format_item = function(p)
        local glyph = icons.priority({ priority_id = p.id, priority = p.name, priority_level = p.level })
        return glyph .. "  " .. p.name .. (p.id == issue.priority_id and "  (current)" or "")
      end,
    }, function(p)
      if p and p.id ~= issue.priority_id then update(issue, { priority_id = p.id }, "priority", done) end
    end)
  end)
end

---A number typed in: story points, a weight, … (`d` names it).
---@param d TrackerField|nil
function M.points(issue, done, d)
  local what = (d and d.label or api.terms(of(issue)).points):lower()
  local field, key = d and (d.set or d.id) or "points", d and (d.key or d.id) or "story_points"
  if field == "points" then field = "story_points" end
  local current = type(issue[key]) == "number" and tostring(issue[key]) or ""
  vim.ui.input({ prompt = ("%s %s (empty clears): "):format(issue.key, what), default = current }, function(text)
    if text == nil then return end
    text = vim.trim(text):gsub(",", ".")
    if text == current then return end
    if text == "" then return update(issue, { [field] = false }, what, done) end
    local n = tonumber(text)
    if not n or n < 0 then return notify.send("actions", "not a number: " .. text, WARN) end
    update(issue, { [field] = n }, what, done)
  end)
end

---Labels out of the tracker's own list (a checkbox picker). What changes is
---sent as what is added and what is removed, so labels the picker doesn't
---offer — the ones that are the status or the priority there — stay.
local function pick_labels(issue, done)
  api.field_options(issue.key, "labels", function(list, err)
    if not list then return notify.error(err) end
    if #list == 0 then return notify.send("actions", "there are no labels to pick from", WARN) end
    local has = {}
    for _, l in ipairs(issue.labels or {}) do has[l] = true end
    local items = {}
    for _, o in ipairs(list) do
      table.insert(items, { label = o.name, value = o.name, selected = has[o.name] == true, hl = hl.color(o.color) or "TrackerLabel" })
    end
    -- the issue's own first: what is on it is what gets taken off
    local sorted = vim.tbl_filter(function(it) return it.selected end, items)
    vim.list_extend(sorted, vim.tbl_filter(function(it) return not it.selected end, items))
    require("tracker.ui.multiselect").open(sorted, { prompt = issue.key .. " labels" }, function(values)
      if not values then return end
      local want, add, drop = {}, {}, {}
      for _, v in ipairs(values) do
        want[v] = true
        if not has[v] then table.insert(add, v) end
      end
      for _, o in ipairs(list) do
        if has[o.name] and not want[o.name] then table.insert(drop, o.name) end
      end
      if #add == 0 and #drop == 0 then return end
      update(issue, { labels_add = add, labels_remove = drop }, "labels", done)
    end)
  end, of(issue))
end

---@param d TrackerField|nil
function M.labels(issue, done, d)
  d = d or M.descriptor("labels", issue)
  if d and d.options then return pick_labels(issue, done) end
  local current = table.concat(issue.labels or {}, ", ")
  vim.ui.input({ prompt = issue.key .. " labels (comma separated): ", default = current }, function(text)
    if text == nil or vim.trim(text) == current then return end
    local labels = {}
    for l in text:gmatch("[^,%s]+") do table.insert(labels, l) end
    update(issue, { labels = labels }, "labels", done)
  end)
end

function M.reporter(issue, done)
  api.assignable_users(issue.key, nil, function(users, err)
    if not users then return notify.error(err) end
    vim.ui.select(users, {
      prompt = issue.key .. " reporter",
      format_item = function(u) return u.name .. (u.email and (" <" .. u.email .. ">") or "") end,
    }, function(u)
      if u then update(issue, { reporter_id = u.id }, "reporter", done) end
    end)
  end)
end

---Create an epic (popup: first line = summary) and hand its key to `cb`.
function M.new_epic(project, cb)
  api.issue_types(project, function(types, err)
    if not types then return notify.error(err) end
    local epic_type
    for _, t in ipairs(types) do
      if (t.level or 0) >= 1 then epic_type = t break end
    end
    if not epic_type then return notify.error("tracker: project " .. project .. " has no epic type") end
    editor.open({
      title = (" New %s in %s — first line is the summary "):format(epic_type.name, project),
      text = "",
      large = true,
      on_submit = function(text, finish)
        local summary, description = editor.split_summary(text)
        if summary == "" then
          notify.error("tracker: the first line (summary) is empty")
          return finish(false)
        end
        api.create({ project = project, type_id = epic_type.id, summary = summary, description = description },
          function(created, cerr)
            if not created then
              notify.error(cerr)
              return finish(false)
            end
            notify.send("actions", "created epic " .. created.key)
            finish(true)
            cb(created.key)
          end)
      end,
    })
  end)
end

---Epic of a standard issue: pick an open epic, "no epic", or create one.
function M.epic(issue, done)
  if is_subtask(issue) then
    return notify.send("actions", issue.key .. " is a sub-task: its epic comes from its parent", WARN)
  end
  if is_epic(issue) then
    return notify.send("actions", issue.key .. " is an epic itself", WARN)
  end
  local project = project_of(issue)
  api.epic_list(project, function(epics, err)
    if not epics then return notify.error(err) end
    local current = issue.parent and issue.parent.key
    local items = { { label = "+ New epic…", new = true }, { label = "No epic", none = true } }
    for _, e in ipairs(epics) do
      table.insert(items, { label = ("%s  %s%s"):format(e.key, e.summary, e.key == current and "  (current)" or ""), epic = e })
    end
    vim.ui.select(items, { prompt = issue.key .. " epic", format_item = function(i) return i.label end }, function(choice)
      if not choice then return end
      if choice.none then
        if current then update(issue, { parent = false }, "epic", done) end
      elseif choice.new then
        M.new_epic(project, function(key) update(issue, { parent = key }, "epic", done) end)
      elseif choice.epic.key ~= current then
        update(issue, { parent = choice.epic.key }, "epic", done)
      end
    end)
  end)
end

-- The fields with an editor of their own, by id.
M.EDITORS = {
  summary = { label = "Summary", fn = M.summary },
  description = { label = "Description", fn = M.description },
  status = { label = "Status", fn = function(i, done) actions.transition(i.key, done) end },
  assignee = { label = "Assignee", fn = function(i, done) actions.assign(i.key, done) end },
  priority = { label = "Priority", fn = M.priority, cap = "priority" },
  points = { label = "Story points", fn = M.points, cap = "story_points" },
  epic = { label = "Epic", fn = M.epic, cap = "epic_link" },
  labels = { label = "Labels", fn = M.labels, cap = "labels" },
  reporter = { label = "Reporter", fn = M.reporter, cap = "reporter" },
}
local MENU_ORDER = { "summary", "description", "status", "assignee", "priority", "points", "epic", "labels", "reporter" }

-- Editors of the other fields, by the kind of value: what a provider's own
-- fields (a milestone, a due date, a flag) are edited with.
local GENERIC = {}

---One out of the provider's list (field_options), or none.
---@param d TrackerField
function GENERIC.option(issue, d, done)
  local what = d.label:lower()
  local v = M.value(d, issue)
  local current = type(v) == "table" and tostring(v.id) or (v ~= nil and tostring(v) or nil)
  api.field_options(issue.key, d.id, function(list, err)
    if not list then return notify.error(err) end
    local items = {}
    -- a type is always one of them; anything else can be none
    if d.kind ~= "type" then table.insert(items, { label = "None", none = true }) end
    for _, o in ipairs(list) do
      table.insert(items, { label = o.name .. (tostring(o.id) == current and "  (current)" or ""), option = o })
    end
    vim.ui.select(items, { prompt = ("%s %s"):format(issue.key, what), format_item = function(it) return it.label end },
      function(choice)
        if not choice then return end
        local id = not choice.none and tostring(choice.option.id) or nil
        if id == current then return end
        update(issue, { [d.set or d.id] = id or false }, what, done)
      end)
  end, of(issue))
end
GENERIC.type = GENERIC.option

---Another issue by its key (a task's parent), or none.
---@param d TrackerField
function GENERIC.issue(issue, d, done)
  local what = d.label:lower()
  local v = M.value(d, issue)
  local current = type(v) == "table" and v.key or ""
  vim.ui.input({ prompt = ("%s %s (a key, empty: none): "):format(issue.key, what), default = current }, function(text)
    if text == nil then return end
    text = vim.trim(text)
    if text == current then return end
    if text == "" then return update(issue, { [d.set or d.key or d.id] = false }, what, done) end
    local key = api.normalize_key(text)
    if not key then return notify.send("actions", "not an issue key: " .. text, WARN) end
    if key == issue.key then return notify.send("actions", issue.key .. " can't be its own " .. what, WARN) end
    update(issue, { [d.set or d.key or d.id] = key }, what, done)
  end)
end

---@param d TrackerField
function GENERIC.date(issue, d, done)
  local what = d.label:lower()
  local current = M.value(d, issue) or ""
  vim.ui.input({ prompt = ("%s %s (YYYY-MM-DD, empty clears): "):format(issue.key, what), default = current }, function(text)
    if text == nil then return end
    text = vim.trim(text)
    if text == current then return end
    if text == "" then return update(issue, { [d.set or d.id] = false }, what, done) end
    local t = text:match("^%d%d%d%d%-%d%d?%-%d%d?$") and require("tracker.util.date").parse(text)
    if not t then return notify.send("actions", "not a date (YYYY-MM-DD): " .. text, WARN) end
    update(issue, { [d.set or d.id] = os.date("%Y-%m-%d", t) }, what, done)
  end)
end

---@param d TrackerField
function GENERIC.toggle(issue, d, done)
  local what = d.label:lower()
  local function pick(on) ---@param on boolean|nil  nil: the tracker didn't say
    local items = { { label = "Yes", value = true }, { label = "No", value = false } }
    vim.ui.select(items, {
      prompt = ("%s %s"):format(issue.key, what),
      format_item = function(it) return it.label .. (it.value == on and "  (current)" or "") end,
    }, function(choice)
      if choice and choice.value ~= on then update(issue, { [d.set or d.id] = choice.value }, what, done) end
    end)
  end
  local v = M.value(d, issue)
  if v ~= nil or issue.description ~= nil then return pick(v) end
  -- a list row needn't carry it (whether I am subscribed): ask for the issue
  api.get_issue(issue.key, function(full, err)
    if not full then return notify.error(err) end
    pick(M.value(d, full))
  end)
end

---@param d TrackerField
function GENERIC.number(issue, d, done)
  M.points(issue, done, d)
end

---Time tracking: update_issue takes `<id>_estimate` (a duration as the
---tracker writes it, "3h 30m"; false clears) and `<id>_spent` (added to
---what is logged; false resets it).
---@param d TrackerField
function GENERIC.duration(issue, d, done)
  local v = M.value(d, issue) or {}
  local id = d.set or d.id
  local items = {
    { label = "Set the estimate…", ask = "estimate (e.g. 3h 30m): ", field = id .. "_estimate", what = "estimate" },
    { label = "Add time spent…", ask = "time spent (e.g. 1h 15m, -30m takes back): ", field = id .. "_spent", what = "time spent" },
  }
  if (v.estimate or 0) > 0 then table.insert(items, { label = "Clear the estimate", field = id .. "_estimate", what = "estimate" }) end
  if (v.spent or 0) > 0 then table.insert(items, { label = "Reset the time spent", field = id .. "_spent", what = "time spent" }) end
  vim.ui.select(items, { prompt = ("%s %s"):format(issue.key, d.label:lower()), format_item = function(it) return it.label end },
    function(choice)
      if not choice then return end
      if not choice.ask then return update(issue, { [choice.field] = false }, choice.what, done) end
      vim.ui.input({ prompt = issue.key .. " " .. choice.ask }, function(text)
        text = text and vim.trim(text) or ""
        if text == "" then return end
        update(issue, { [choice.field] = text }, choice.what, done)
      end)
    end)
end

---@param d TrackerField
function GENERIC.reactions(issue, d, done)
  actions.react(issue.key, nil, M.value(d, issue), done)
end

---Whether field `d` can be edited here at all.
---@param d TrackerField
local function editable(d, issue)
  if d.readonly or d.kind == "info" then return false end
  local e = M.EDITORS[d.id]
  if e then return not e.cap or api.has(e.cap, of(issue)) end
  return GENERIC[d.kind] ~= nil
end

---Edit `field` of `issue`; false when there is no such field.
---@param field string|TrackerField  a field id or its descriptor
---@return boolean
function M.edit(issue, field, done)
  local d = type(field) == "table" and field or M.descriptor(field, issue)
  local id = d and d.id or field
  if d and d.readonly then
    notify.send("actions", d.note or (d.label .. " can't be changed here"), WARN)
    return true
  end
  local e = M.EDITORS[id]
  if e then
    if e.cap and not api.has(e.cap, of(issue)) then
      notify.send("actions", (d and d.label or e.label) .. " can't be edited on this tracker", WARN)
      return true
    end
    e.fn(issue, done, d)
    return true
  end
  if not d then return false end
  local generic = GENERIC[d.kind]
  if not generic then
    notify.send("actions", d.label .. " can't be edited here", WARN)
    return true
  end
  generic(issue, d, done)
  return true
end

---Pick a field, then edit it: the summary and the description, then the
---fields of the issue's tracker that can be edited.
function M.menu(issue, done)
  local by_id, order = {}, {}
  for _, d in ipairs(M.all(issue)) do
    if M.applies(d, issue) and editable(d, issue) and not by_id[d.id] then
      by_id[d.id] = d
      table.insert(order, d.id)
    end
  end
  local items, seen = {}, {} ---@type string[], table<string, true>  field ids
  local function add(id)
    if seen[id] then return end
    seen[id] = true
    table.insert(items, id)
  end
  -- the familiar ones in their familiar order, then what else there is
  for _, id in ipairs(MENU_ORDER) do
    if id == "summary" or id == "description" or by_id[id] then add(id) end
  end
  for _, id in ipairs(order) do add(id) end
  vim.ui.select(items, {
    prompt = "Edit " .. issue.key,
    format_item = function(id) return by_id[id] and by_id[id].label or M.EDITORS[id].label end,
  }, function(id)
    if id then M.edit(issue, by_id[id] or id, done) end
  end)
end

-- endregion

return M
