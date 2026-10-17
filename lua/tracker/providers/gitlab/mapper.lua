-- GitLab JSON → normalized shapes (see tracker.model). Text is GitLab
-- Flavored Markdown and passes through untouched.

local keys = require("tracker.providers.gitlab.keys")

local M = {}

---@return TrackerUser|nil
function M.user(u)
  if type(u) ~= "table" or not u.id then return nil end
  return { id = tostring(u.id), name = u.name or u.username or "?", username = u.username, email = u.public_email }
end

M.OPEN = { id = "open", name = "Open", category = "todo" }
M.CLOSED = { id = "closed", name = "Closed", category = "done" }

---Status of a label list.
---@param name string  the list's label
---@param pcfg table
---@return TrackerStatus
function M.list_status(name, pcfg)
  local categories = type(pcfg.workflow) == "table" and pcfg.workflow.categories or {}
  return { id = "label:" .. name, name = name, category = categories[name] or "in_progress" }
end

---The status an issue shows: Closed, else the right-most board list whose
---label it carries, else Open. GitLab itself only knows open / closed; the
---lists of the issue board are what a team reads as its workflow.
---@param raw table       issue JSON
---@param lists string[]  labels of the board's lists, left to right
---@param pcfg table
---@return TrackerStatus
function M.status(raw, lists, pcfg)
  if raw.state == "closed" then return M.CLOSED end
  local has = {}
  for _, l in ipairs(raw.labels or {}) do has[type(l) == "table" and l.name or l] = true end
  for n = #(lists or {}), 1, -1 do
    if has[lists[n]] then return M.list_status(lists[n], pcfg) end
  end
  return M.OPEN
end

local TYPE_NAMES = { issue = "Issue", incident = "Incident", test_case = "Test case", task = "Task" }
-- how each is drawn, see tracker.ui.icons
local TYPE_KINDS = { issue = "issue", incident = "incident", test_case = "test", task = "subtask" }

---Where the `n`-th of `priority_labels` sits between 1 (highest) and 5
---(lowest), which is the scale the priority icons are drawn on: three labels
---are 1, 3 and 5.
---@return integer
function M.priority_level(pcfg, n)
  local count = #(pcfg.priority_labels or {})
  if count <= 1 then return 3 end
  return math.floor(1 + (n - 1) * 4 / (count - 1) + 0.5)
end

---@param name string|nil  issue_type of the API
---@return TrackerIssueType
function M.issue_type(name)
  name = (name or "issue"):lower()
  local task = name == "task"
  return { id = name, name = TYPE_NAMES[name] or name, subtask = task, level = task and -1 or 0, kind = TYPE_KINDS[name] }
end

local MIME = {
  png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp",
  svg = "image/svg+xml", bmp = "image/bmp", pdf = "application/pdf", txt = "text/plain",
}

---Files uploaded into a Markdown text: GitLab keeps them with the project
---and the text links them as `/uploads/<secret>/<name>`.
---@param md string|nil
---@param into TrackerAttachment[]
---@param seen table<string, true>
function M.uploads(md, into, seen)
  for secret, name in (md or ""):gmatch("/uploads/(%x+)/([^%s%)\"'>]+)") do
    local id = secret .. "/" .. name
    if not seen[id] then
      seen[id] = true
      local shown = vim.uri_decode and vim.uri_decode(name) or name
      table.insert(into, {
        id = id, filename = shown, ref = "/uploads/" .. id,
        mime = MIME[(shown:match("%.(%w+)$") or ""):lower()],
      })
    end
  end
end

---A milestone / an iteration as a sprint.
---@param raw table
---@param kind "milestone"|"iteration"
---@return TrackerSprint
function M.sprint(raw, kind)
  local state = raw.state
  if kind == "iteration" then
    -- 1 upcoming, 2 current, 3 closed
    state = ({ [1] = "future", [2] = "active", [3] = "closed" })[tonumber(raw.state)] or tostring(raw.state)
  else
    local today = os.date("%Y-%m-%d")
    if raw.state == "closed" then
      state = "closed"
    elseif raw.start_date and raw.start_date > today then
      state = "future"
    else
      state = "active"
    end
  end
  return {
    id = tostring(raw.id),
    name = raw.title or (kind == "iteration" and ((raw.start_date or "?") .. " – " .. (raw.due_date or "?"))) or "?",
    state = state,
    goal = raw.description,
    start_date = raw.start_date,
    end_date = raw.due_date,
    kind = kind,
  }
end

M.HEALTH = { on_track = "On track", needs_attention = "Needs attention", at_risk = "At risk" }

local EPIC = { id = "epic", name = "Epic", subtask = false, level = 1 }

---A work item as GraphQL names it (id, iid, title, state, webUrl,
---workItemType { name }), as much of an issue as a parent / child row
---shows. An epic lives in a group: no issue the views can open
---(`external`: its page in the browser).
---@param raw table
---@param pcfg table  provider config (project, base_url)
---@return TrackerIssue
function M.work_item(raw, pcfg)
  local base = (pcfg.base_url or ""):gsub("/+$", "")
  local url = type(raw.webUrl) == "string" and raw.webUrl or ""
  local rest = url:sub(1, #base) == base and url:sub(#base + 2) or ""
  local kind = (type(raw.workItemType) == "table" and raw.workItemType.name or "Issue"):lower():gsub("%s+", "_")
  local group = rest:match("^groups/(.-)/%-/")
  local iid = tostring(raw.iid or "?")
  local item = {
    provider = pcfg.name or "gitlab",
    id = type(raw.id) == "string" and raw.id:match("(%d+)$") or "",
    summary = raw.title or "",
    url = url,
    status = tostring(raw.state):upper() == "CLOSED" and M.CLOSED or M.OPEN,
    subtasks = {},
  }
  if kind == "epic" or group then
    item.key, item.type, item.external = "&" .. iid, EPIC, true
  else
    local project = rest:match("^(.-)/%-/")
    item.key, item.project, item.type = keys.make(pcfg, project, iid), project or pcfg.project, M.issue_type(kind)
  end
  return item
end

---@param raw table       GitLab issue JSON
---@param pcfg table      provider config (project, base_url, workflow)
---@param lists string[]|nil  labels of the board's lists
---@return TrackerIssue
function M.issue(raw, pcfg, lists)
  local project = raw.references and raw.references.full and raw.references.full:match("^(.-)#%d+$") or nil
  if not project and raw.web_url then
    local base = (pcfg.base_url or ""):gsub("/+$", "")
    project = raw.web_url:sub(#base + 2):match("^(.-)/%-/") or nil
  end
  local labels = {}
  for _, l in ipairs(raw.labels or {}) do table.insert(labels, type(l) == "table" and l.name or l) end
  local assignees = {}
  for _, u in ipairs(raw.assignees or {}) do table.insert(assignees, M.user(u)) end
  if #assignees == 0 then table.insert(assignees, M.user(raw.assignee)) end
  local issue = {
    provider = pcfg.name or "gitlab",
    id = tostring(raw.id or ""),
    key = keys.make(pcfg, project, raw.iid),
    project = project or pcfg.project,
    summary = raw.title or "",
    url = raw.web_url or "",
    status = M.status(raw, lists, pcfg),
    type = M.issue_type(raw.issue_type),
    assignee = assignees[1],
    assignees = assignees,
    reporter = M.user(raw.author),
    labels = labels,
    created = raw.created_at,
    updated = raw.updated_at,
    subtasks = {},
    lossy = {},
  }
  if type(raw.weight) == "number" then issue.story_points = raw.weight end
  if type(raw.due_date) == "string" then issue.due_date = raw.due_date end
  if type(raw.start_date) == "string" then issue.start_date = raw.start_date end
  if type(raw.epic) == "table" and raw.epic.iid then
    -- an epic is a group's, not an issue the views can open: `external`, with its page
    local page = type(raw.epic.web_url) == "string" and raw.epic.web_url
      or (type(raw.epic.url) == "string" and raw.epic.url:sub(1, 1) == "/"
        and (pcfg.base_url or ""):gsub("/+$", "") .. raw.epic.url) or nil
    issue.parent = { key = "&" .. raw.epic.iid, summary = raw.epic.title or "", url = page, external = true, type = EPIC }
  end
  local sprints = {}
  if type(raw.iteration) == "table" then
    local it = M.sprint(raw.iteration, "iteration")
    table.insert(sprints, it)
    issue.iteration = { id = it.id, name = it.name }
  end
  if type(raw.milestone) == "table" then
    table.insert(sprints, M.sprint(raw.milestone, "milestone"))
    issue.milestone = { id = tostring(raw.milestone.id), name = raw.milestone.title or "?", due_date = raw.milestone.due_date }
  end
  if #sprints > 0 then issue.sprints = sprints end
  issue.confidential = raw.confidential == true
  issue.locked = raw.discussion_locked == true
  if raw.subscribed ~= nil then issue.subscribed = raw.subscribed == true end
  if type(raw.closed_at) == "string" then issue.closed = raw.closed_at end
  local ts = raw.time_stats
  if type(ts) == "table" then
    issue.time = { estimate = tonumber(ts.time_estimate) or 0, spent = tonumber(ts.total_time_spent) or 0,
                   human_estimate = ts.human_time_estimate, human_spent = ts.human_total_time_spent }
  end
  if type(raw.health_status) == "string" then
    issue.health = { id = raw.health_status, name = M.HEALTH[raw.health_status] or raw.health_status }
  end
  -- the two reactions an issue's own JSON counts; get_issue asks for them all
  local votes = {}
  for _, v in ipairs({ { "thumbsup", raw.upvotes }, { "thumbsdown", raw.downvotes } }) do
    if (tonumber(v[2]) or 0) > 0 then table.insert(votes, { name = v[1], count = tonumber(v[2]), mine = false }) end
  end
  if #votes > 0 then issue.reactions = votes end
  local tasks = raw.task_completion_status
  if type(tasks) == "table" and (tonumber(tasks.count) or 0) > 0 then
    issue.checklist = { done = tonumber(tasks.completed_count) or 0, total = tonumber(tasks.count) }
  end
  -- priority: the first of `priority_labels` the issue carries ("1" = the first one)
  for n, name in ipairs(pcfg.priority_labels or {}) do
    if vim.tbl_contains(labels, name) then
      issue.priority, issue.priority_id = name, tostring(n)
      issue.priority_level = M.priority_level(pcfg, n)
      break
    end
  end
  if raw.description ~= nil or raw.title then
    issue.description = raw.description or ""
    issue.attachments = {}
    M.uploads(issue.description, issue.attachments, {})
  end
  return issue
end

---@param note table  GitLab note JSON
---@param thread string|nil  the discussion it is in
---@param reply boolean|nil  it answers the discussion's first note
---@return TrackerComment
function M.comment(note, thread, reply)
  return {
    id = tostring(note.id),
    author = M.user(note.author),
    body = note.body or "",
    lossy = {},
    created = note.created_at,
    updated = note.updated_at ~= note.created_at and note.updated_at or nil,
    thread = thread,
    reply = reply or nil,
  }
end

---@param raw table      GitLab merge request JSON
---@param pcfg table     provider config (project)
---@param closes boolean|nil  merging it closes the issue it is listed on
---@return TrackerMergeRequest
function M.merge_request(raw, pcfg, closes)
  local full = type(raw.references) == "table" and raw.references.full or nil
  local project = full and full:match("^(.-)!%d+$") or nil
  if not project and raw.web_url then
    local base = (pcfg.base_url or ""):gsub("/+$", "")
    project = raw.web_url:sub(#base + 2):match("^(.-)/%-/") or nil
  end
  local own = not project or project == pcfg.project
  local pipeline = type(raw.head_pipeline) == "table" and raw.head_pipeline or raw.pipeline
  return {
    id = tostring(raw.iid or ""),
    key = (own and "" or project) .. "!" .. tostring(raw.iid or "?"),
    project = project or pcfg.project,
    title = raw.title or "",
    state = raw.state or "opened", -- opened | merged | closed | locked
    draft = raw.draft == true or raw.work_in_progress == true,
    url = raw.web_url or "",
    branch = raw.source_branch or "",
    target = raw.target_branch or "",
    author = M.user(raw.author),
    pipeline = type(pipeline) == "table" and pipeline.status or nil,
    closes = closes == true,
    description = raw.description,
  }
end

---Emoji reactions counted by name, in the order they were first given.
---@param awards { name: string, user: string|nil }[]  one per reaction; `user` = who gave it (an id)
---@param me string|nil  my user id
---@return TrackerReaction[]
function M.reactions(awards, me)
  local out, by_name = {}, {}
  for _, a in ipairs(awards) do
    local r = by_name[a.name]
    if not r then
      r = { name = a.name, count = 0, mine = false }
      by_name[a.name] = r
      table.insert(out, r)
    end
    r.count = r.count + 1
    if me and a.user == me then r.mine = true end
  end
  return out
end

---What happened to an issue besides its comments, as one line each.
---@param kind "note"|"label"|"state"|"milestone"  where GitLab keeps it
---@return TrackerActivity|nil
function M.activity(kind, raw)
  local text
  if kind == "note" then
    if not raw.system then return nil end
    text = raw.body
  elseif kind == "label" then
    if type(raw.label) ~= "table" then return nil end -- the label is gone
    text = (raw.action == "remove" and "removed label " or "added label ") .. (raw.label.name or "?")
  elseif kind == "state" then
    text = raw.state
  elseif kind == "milestone" then
    local title = type(raw.milestone) == "table" and raw.milestone.title or "?"
    text = (raw.action == "remove" and "removed milestone " or "changed milestone to ") .. title
  end
  if type(text) ~= "string" or text == "" then return nil end
  return {
    id = kind .. ":" .. tostring(raw.id),
    author = M.user(kind == "note" and raw.author or raw.user),
    -- one line: a system note can carry a list ("marked the checklist item …")
    text = vim.trim((text:gsub("%s*\n%s*", " "))),
    created = raw.created_at,
  }
end

---A linked issue, as the links endpoint lists it.
---@return TrackerLink
function M.link(raw, pcfg, lists)
  local other = M.issue(raw, pcfg, lists)
  local kind = raw.link_type or "relates_to"
  local label = ({ relates_to = "relates to", blocks = "blocks", is_blocked_by = "is blocked by" })[kind] or kind
  return {
    id = tostring(raw.issue_link_id),
    type = kind == "relates_to" and "relates_to" or "blocks",
    direction = kind == "is_blocked_by" and "inward" or "outward",
    label = label,
    issue = { key = other.key, summary = other.summary, status = other.status, type = other.type },
  }
end

return M
