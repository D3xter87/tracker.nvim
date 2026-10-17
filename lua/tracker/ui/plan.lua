-- Planning actions on one or more issues (the list's marked rows, or the
-- issue under the cursor): move to a sprint / the backlog / another parent,
-- make them sub-tasks of an issue, archive, delete. Everything destructive
-- asks first.

local M = {}

local api = require("tracker.api")
local notify = require("tracker.notify")
local fields = require("tracker.ui.fields")

local WARN = vim.log.levels.WARN

local function is_subtask(i) return i.type and (i.type.subtask or (i.type.level or 0) < 0) end
local function is_epic(i) return i.type and (i.type.level or 0) >= 1 end

local function keys_of(issues) return vim.tbl_map(function(i) return i.key end, issues) end

local function label(issues)
  if #issues == 1 then return issues[1].key end
  return ("%d issues (%s)"):format(#issues, table.concat(keys_of(issues), ", "))
end

---Yes / no through vim.ui.select (so pickers and tests handle it alike).
local function confirm(prompt, yes, fn)
  vim.ui.select({ yes, "Cancel" }, { prompt = prompt }, function(choice)
    if choice == yes then fn() end
  end)
end

---Run `step(issue, cb)` for each issue in turn; report once.
local function each(issues, step, what, done)
  local i, failed = 0, {}
  local function next_one()
    i = i + 1
    local issue = issues[i]
    if not issue then
      if #failed > 0 then
        notify.error(("%s failed for %s"):format(what, table.concat(failed, "; ")))
      else
        notify.send("actions", ("%s: %s"):format(what, label(issues)))
      end
      if done then done() end
      return
    end
    step(issue, function(ok, err)
      if not ok then table.insert(failed, issue.key .. ": " .. tostring(err)) end
      next_one()
    end)
  end
  next_one()
end

-- region Move

local function to_sprint(issues, done)
  api.open_sprints(function(sprints, err)
    if not sprints then return notify.error(err) end
    if #sprints == 0 then return notify.send("actions", "no active or future sprint on the board", WARN) end
    vim.ui.select(sprints, {
      prompt = "Move " .. label(issues) .. " to sprint",
      format_item = function(s) return ("%s  (%s)"):format(s.name, s.state or "?") end,
    }, function(s)
      if not s then return end
      api.move_to_sprint(s, keys_of(issues), function(ok, merr)
        if not ok then return notify.error(merr) end
        notify.send("actions", ("moved %s to %s"):format(label(issues), s.name))
        if done then done() end
      end)
    end)
  end)
end

local function to_backlog(issues, done)
  api.move_to_backlog(keys_of(issues), function(ok, err)
    if not ok then return notify.error(err) end
    notify.send("actions", "moved " .. label(issues) .. " to the backlog")
    if done then done() end
  end)
end

---Standard issues → an epic (or none, or a new one).
local function to_epic(issues, done)
  local project = api.key_project(issues[1].key)
  api.epic_list(project, function(epics, err)
    if not epics then return notify.error(err) end
    local items = { { label = "+ New epic…", new = true }, { label = "No epic", none = true } }
    for _, e in ipairs(epics) do table.insert(items, { label = e.key .. "  " .. e.summary, epic = e }) end
    vim.ui.select(items, { prompt = "Epic for " .. label(issues), format_item = function(i) return i.label end },
      function(choice)
        if not choice then return end
        local function apply(key)
          each(issues, function(issue, cb) api.update(issue.key, { parent = key }, cb) end,
            key and ("epic → " .. key) or "epic removed", done)
        end
        if choice.none then return apply(false) end
        if choice.new then return fields.new_epic(project, apply) end
        apply(choice.epic.key)
      end)
  end)
end

---A parent for `issues`: a story / task from `candidates` (none of the
---issues themselves), or a key typed in. `cb(key)`.
local function pick_parent(issues, candidates, prompt, cb)
  local moving, items = {}, {}
  for _, i in ipairs(issues) do moving[i.key] = true end
  for _, c in ipairs(candidates or {}) do
    if not is_subtask(c) and not is_epic(c) and not moving[c.key] then
      table.insert(items, { label = c.key .. "  " .. c.summary, key = c.key })
    end
  end
  table.insert(items, { label = "Other key…", other = true })
  vim.ui.select(items, { prompt = prompt, format_item = function(i) return i.label end }, function(choice)
    if not choice then return end
    if not choice.other then return cb(choice.key) end
    vim.ui.input({ prompt = "Parent key: " }, function(k)
      if k and vim.trim(k) ~= "" then cb(api.normalize_key(k)) end
    end)
  end)
end

---Sub-tasks → another parent: a story / task from `candidates`, or a key.
local function to_parent(issues, candidates, done)
  pick_parent(issues, candidates, "New parent for " .. label(issues), function(key)
    each(issues, function(issue, cb) api.update(issue.key, { parent = key }, cb) end, "parent → " .. key, done)
  end)
end

---Standard issues → sub-tasks of a story / task of their project. Their
---type changes (the tracker moves them: Jira's bulk move), so it asks first.
local function to_subtask(issues, candidates, done)
  local terms = api.terms()
  for _, i in ipairs(issues) do
    if #(i.subtasks or {}) > 0 then
      return notify.send("actions",
        ("%s has %s of its own: give them another parent first"):format(i.key, terms.subtasks:lower()), WARN)
    end
  end
  pick_parent(issues, candidates, ("Make %s a %s of"):format(label(issues), terms.subtask), function(parent)
    local project = api.key_project(parent)
    for _, i in ipairs(issues) do
      if i.key == parent then return notify.send("actions", i.key .. " can't be under itself", WARN) end
      if api.key_project(i.key) ~= project then
        return notify.send("actions", ("%s and %s are in different projects"):format(i.key, parent), WARN)
      end
    end
    api.issue_types(project, function(types, err)
      if not types then return notify.error(err) end
      local choices = vim.tbl_filter(function(t) return t.subtask end, types)
      if #choices == 0 then return notify.error(("tracker: no %s issue types in %s"):format(terms.subtask, project)) end
      local function with_type(t)
        confirm(("Make %s a %s of %s? (the type changes, an epic is left; not undone from here)")
          :format(label(issues), t.name, parent), "Convert", function()
          api.to_subtask(keys_of(issues), parent, { type_id = t.id }, function(ok, cerr)
            if ok then
              notify.send("actions", ("%s: now %s of %s"):format(label(issues), t.name, parent))
            else
              notify.error(cerr)
            end
            -- after an error too: some of several may have moved
            if done then done() end
          end)
        end)
      end
      if #choices == 1 then return with_type(choices[1]) end
      vim.ui.select(choices, { prompt = "Type", format_item = function(t) return t.name end }, function(t)
        if t then with_type(t) end
      end)
    end)
  end)
end

---Issues → another project of their tracker. They get new keys there:
---`done(moved)` says which (old key → new key).
local function to_project(issues, done)
  vim.ui.input({ prompt = ("Move %s to project: "):format(label(issues)) }, function(text)
    local project = text and vim.trim(text) or ""
    if project == "" then return end
    confirm(("Move %s to %s? (closed here, a new key there)"):format(label(issues), project), "Move", function()
      local moved, n = {}, 0
      local function next_one()
        n = n + 1
        local issue = issues[n]
        if not issue then
          local keys = vim.tbl_map(function(i) return moved[i.key] end, issues)
          notify.send("actions", ("moved %s to %s: %s"):format(label(issues), project, table.concat(keys, ", ")))
          if done then done(moved) end
          return
        end
        api.move_issue(issue.key, project, function(there, err)
          if not there then
            notify.error(err)
            -- the ones before it are where they went: say so
            if next(moved) and done then done(moved) end
            return
          end
          moved[issue.key] = there.key
          next_one()
        end)
      end
      next_one()
    end)
  end)
end

-- shared with the field edits on several issues (ui/bulk.lua)
M.each, M.label, M.confirm, M.epic = each, label, confirm, to_epic

---The move menu. `candidates` = issues visible in the view (parent picks).
---`done(moved)`: `moved` (old key → new key) only after a move to another
---project, which gives the issues new keys.
---@param issues TrackerIssue[]
---@param candidates TrackerIssue[]|nil
function M.move(issues, candidates, done)
  if #issues == 0 then return end
  local subtasks, standard = 0, 0
  for _, i in ipairs(issues) do
    if is_subtask(i) then subtasks = subtasks + 1 elseif not is_epic(i) then standard = standard + 1 end
  end
  local items = {}
  local info = api.provider_info()
  if api.has("sprint_move") and info and info.board then
    table.insert(items, { label = "Sprint…", fn = function() to_sprint(issues, done) end })
    table.insert(items, { label = "Backlog", fn = function() to_backlog(issues, done) end })
  end
  if standard == #issues and api.has("epic_link") then
    table.insert(items, { label = "Epic…", fn = function() to_epic(issues, done) end })
  end
  if subtasks == #issues and api.has("subtasks") then
    table.insert(items, { label = "Parent…", fn = function() to_parent(issues, candidates, done) end })
  end
  if standard == #issues and api.has("to_subtask") then
    local term = api.terms().subtask
    table.insert(items, { label = term:sub(1, 1):upper() .. term:sub(2) .. " of…",
                          fn = function() to_subtask(issues, candidates, done) end })
  end
  if api.has("move") then
    table.insert(items, { label = "Project…", fn = function() to_project(issues, done) end })
  end
  if #items == 0 then
    return notify.send("actions", ("there is nowhere to move %s to"):format(label(issues)), vim.log.levels.WARN)
  end
  vim.ui.select(items, { prompt = "Move " .. label(issues), format_item = function(i) return i.label end },
    function(choice)
      if choice then choice.fn() end
    end)
end

-- endregion

---Archive (where the tracker has it; Jira Cloud: Premium / Enterprise).
function M.archive(issues, done)
  if #issues == 0 then return end
  confirm(("Archive %s?"):format(label(issues)), "Archive", function()
    api.archive(keys_of(issues), function(ok, err)
      if not ok then return notify.error(err) end
      notify.send("actions", "archived " .. label(issues))
      if done then done() end
    end)
  end)
end

---Delete for good — the question says what happens to an issue's
---sub-tasks, in its tracker's words (Jira: they go with it).
function M.delete(issues, done)
  if #issues == 0 then return end
  local subs = 0
  for _, i in ipairs(issues) do subs = subs + #(i.subtasks or {}) end
  local what = #issues == 1 and (issues[1].key .. " " .. issues[1].summary) or label(issues)
  local prompt = ("DELETE %s for good?%s This can't be undone."):format(what,
    subs > 0 and (" " .. api.terms(issues[1].provider and { provider = issues[1].provider } or nil).subtasks_on_delete):format(subs) or "")
  confirm(prompt, "Delete", function()
    each(issues, function(issue, cb) api.delete(issue.key, #(issue.subtasks or {}) > 0, cb) end, "deleted", done)
  end)
end

return M
