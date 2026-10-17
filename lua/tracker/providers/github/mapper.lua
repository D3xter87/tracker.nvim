-- GitHub JSON → normalized shapes (see tracker.model). Text is GitHub
-- Flavored Markdown and passes through untouched.

local keys = require("tracker.providers.github.keys")

local M = {}

---A user is known by the login: it is what GitHub's API takes for an
---assignee, and what an issue says of the people on it (their names it
---keeps to their profiles).
---@return TrackerUser|nil
function M.user(u)
  if type(u) ~= "table" or type(u.login) ~= "string" then return nil end
  return { id = u.login, name = type(u.name) == "string" and u.name ~= "" and u.name or u.login, username = u.login,
           email = type(u.email) == "string" and u.email or nil }
end

M.OPEN = { id = "open", name = "Open", category = "todo" }
M.CLOSED = { id = "closed", name = "Closed", category = "done" }
M.NOT_PLANNED = { id = "not_planned", name = "Not planned", category = "done" }
M.DUPLICATE = { id = "duplicate", name = "Duplicate", category = "done" }

---GitHub knows open and closed, and why an issue was closed.
---@param raw table  issue JSON
---@return TrackerStatus
function M.status(raw)
  if raw.state ~= "closed" then return M.OPEN end
  if raw.state_reason == "not_planned" then return M.NOT_PLANNED end
  if raw.state_reason == "duplicate" then return M.DUPLICATE end
  return M.CLOSED
end

---@param raw table|nil  the issue's `type` (an organization's issue types), nil without one
---@return TrackerIssueType
function M.issue_type(raw)
  if type(raw) ~= "table" or type(raw.name) ~= "string" then
    return { id = "issue", name = "Issue", subtask = false, level = 0, kind = "issue" }
  end
  -- how it is drawn its name says (Bug, Feature, Task), see tracker.ui.icons
  return { id = raw.name, name = raw.name, subtask = false, level = 0 }
end

-- GitHub's eight reactions ↔ the emoji names the views use.
local REACTION = {
  ["+1"] = "thumbsup", ["-1"] = "thumbsdown", laugh = "smile", hooray = "tada",
  confused = "confused", heart = "heart", rocket = "rocket", eyes = "eyes",
}
local CONTENT = { ["+1"] = "+1", ["-1"] = "-1", laughing = "laugh", grinning = "laugh" }
for content, name in pairs(REACTION) do CONTENT[name], CONTENT[content] = content, content end

M.REACTION_ORDER = { "+1", "-1", "laugh", "hooray", "confused", "heart", "rocket", "eyes" }

---The emoji name of a GitHub reaction ("+1" → "thumbsup").
---@return string
function M.reaction_name(content) return REACTION[content] or content end

---GitHub's word for an emoji name ("tada" → "hooray"); nil for an emoji
---GitHub has no reaction for.
---@return string|nil
function M.reaction_content(name) return CONTENT[name] end

---The reactions an issue / a comment counts itself (`reactions` in its
---JSON): how many of each, not whose.
---@param summary table|nil
---@return TrackerReaction[]|nil
function M.reaction_counts(summary)
  if type(summary) ~= "table" then return nil end
  local out = {}
  for _, content in ipairs(M.REACTION_ORDER) do
    local n = tonumber(summary[content]) or 0
    if n > 0 then table.insert(out, { name = REACTION[content], count = n, mine = false }) end
  end
  return #out > 0 and out or nil
end

---Reactions listed one by one, counted by name, mine told apart.
---@param list table[]  reaction JSON ({ content, user })
---@param me string|nil  my login
---@return TrackerReaction[]
function M.reactions(list, me)
  local by_name = {}
  for _, r in ipairs(list) do
    local name = M.reaction_name(r.content)
    local e = by_name[name] or { name = name, count = 0, mine = false }
    by_name[name] = e
    e.count = e.count + 1
    if me and type(r.user) == "table" and r.user.login == me then e.mine = true end
  end
  -- in the order GitHub shows them
  local out = {}
  for _, content in ipairs(M.REACTION_ORDER) do
    if by_name[REACTION[content]] then table.insert(out, by_name[REACTION[content]]) end
  end
  return out
end

---"owner/repo" of an issue: from the repository's API address, else the
---issue's own page.
local function project_of(raw, pcfg)
  local project = type(raw.repository_url) == "string" and raw.repository_url:match("/repos/([^/]+/[^/]+)$") or nil
  if not project and type(raw.html_url) == "string" then
    local base = (pcfg.base_url or ""):gsub("/+$", "")
    project = raw.html_url:sub(#base + 2):match("^([^/]+/[^/]+)/issues/") or nil
  end
  return project
end

---@param raw table   GitHub issue JSON
---@param pcfg table  provider config (project, base_url)
---@return TrackerIssue
function M.issue(raw, pcfg)
  local project = project_of(raw, pcfg)
  local labels = {}
  for _, l in ipairs(raw.labels or {}) do table.insert(labels, type(l) == "table" and l.name or l) end
  local assignees = {}
  for _, u in ipairs(raw.assignees or {}) do table.insert(assignees, M.user(u)) end
  if #assignees == 0 then table.insert(assignees, M.user(raw.assignee)) end
  local issue = {
    provider = pcfg.name or "github",
    id = tostring(raw.id or ""),
    key = keys.make(pcfg, project, raw.number),
    project = project or pcfg.project,
    summary = raw.title or "",
    url = raw.html_url or "",
    status = M.status(raw),
    type = M.issue_type(raw.type),
    assignee = assignees[1],
    assignees = assignees,
    reporter = M.user(raw.user),
    labels = labels,
    created = raw.created_at,
    updated = raw.updated_at,
    subtasks = {},
    lossy = {},
  }
  if type(raw.milestone) == "table" then
    issue.milestone = { id = tostring(raw.milestone.number), name = raw.milestone.title or "?",
                        due_date = type(raw.milestone.due_on) == "string" and raw.milestone.due_on:sub(1, 10) or nil }
  end
  issue.locked = raw.locked == true
  if type(raw.closed_at) == "string" then issue.closed = raw.closed_at end
  issue.reactions = M.reaction_counts(raw.reactions)
  -- the sub-issues under it, as far as the issue counts them itself
  local sub = raw.sub_issues_summary
  if type(sub) == "table" and (tonumber(sub.total) or 0) > 0 then
    issue.sub_issues = { done = tonumber(sub.completed) or 0, total = tonumber(sub.total) }
  end
  if raw.body ~= nil or raw.title then
    issue.description = type(raw.body) == "string" and raw.body or ""
    issue.attachments = {}
  end
  return issue
end

---@param raw table  GitHub issue-comment JSON
---@return TrackerComment
function M.comment(raw)
  return {
    id = tostring(raw.id),
    author = M.user(raw.user),
    body = type(raw.body) == "string" and raw.body or "",
    lossy = {},
    created = raw.created_at,
    updated = raw.updated_at ~= raw.created_at and raw.updated_at or nil,
    reactions = M.reaction_counts(raw.reactions),
  }
end

-- timeline events that aren't the issue's history: the comments (read on
-- their own) and who follows it
local QUIET = { commented = true, subscribed = true, unsubscribed = true, mentioned = true }

---One event of an issue's timeline as a line of its history; nil for what
---isn't one.
---@param raw table  timeline event JSON
---@return TrackerActivity|nil
function M.activity(raw)
  local event = raw.event
  if type(event) ~= "string" or QUIET[event] then return nil end
  local function name_of(t, field) return type(t) == "table" and t[field] or "?" end
  local text
  if event == "labeled" or event == "unlabeled" then
    text = (event == "labeled" and "added label " or "removed label ") .. name_of(raw.label, "name")
  elseif event == "assigned" or event == "unassigned" then
    text = (event == "assigned" and "assigned " or "unassigned ") .. name_of(raw.assignee, "login")
  elseif event == "milestoned" or event == "demilestoned" then
    text = (event == "milestoned" and "added to milestone " or "removed from milestone ") .. name_of(raw.milestone, "title")
  elseif event == "renamed" then
    text = ('changed the title from "%s" to "%s"'):format(name_of(raw.rename, "from"), name_of(raw.rename, "to"))
  elseif event == "closed" then
    text = raw.state_reason == "not_planned" and "closed as not planned"
      or (raw.state_reason == "duplicate" and "closed as a duplicate" or "closed")
  elseif event == "cross-referenced" then
    local src = type(raw.source) == "table" and raw.source.issue or nil
    if type(src) ~= "table" then return nil end
    local repo = type(src.repository) == "table" and src.repository.full_name or nil
    text = ("mentioned in %s %s#%s"):format(src.pull_request and "pull request" or "issue", repo or "", tostring(src.number))
  elseif event == "referenced" then
    text = "referenced in commit " .. tostring(raw.commit_id or "?"):sub(1, 7)
  else
    text = event:gsub("_", " ") -- reopened, locked, pinned, transferred, …
  end
  return {
    id = tostring(raw.id or raw.node_id or (event .. ":" .. tostring(raw.created_at))),
    author = M.user(raw.actor),
    text = text,
    created = raw.created_at,
  }
end

return M
