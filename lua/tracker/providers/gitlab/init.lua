-- GitLab provider: REST API v4 (gitlab.com and self-managed, Free and
-- Premium / Ultimate).
--
-- How GitLab's model lands on the tracker's:
--   project    the repository's own (`group/sub/project`, read from the git
--              remote — see `detect`), unless `project` names one
--   key        `#123` in that project, `group/project#123` elsewhere
--   status     GitLab only knows open / closed; the lists of the issue board
--              are the workflow: Open → the board's label lists → Closed. An
--              issue shows the right-most list whose label it carries, and a
--              transition swaps that label (and closes / reopens)
--   sprints    iterations (Premium, read-only through REST) or milestones,
--              see `sprints`
--   points     the issue weight (Premium)
--   text       GitLab Flavored Markdown, as it is
--
-- What a licence adds (weights, iterations, "blocks" links) is found out once
-- per project (`prepare`) and shows up in `capabilities`; `tier` skips the
-- probe.

local client = require("tracker.providers.gitlab.client")
local mapper = require("tracker.providers.gitlab.mapper")
local keys = require("tracker.providers.gitlab.keys")
local query = require("tracker.providers.gitlab.query")
local cache = require("tracker.state")
local files = require("tracker.util.files")

local M = { name = "gitlab", label = "GitLab", query_label = "Filter", keys = keys }

-- What GitLab calls things.
M.terms = {
  subtasks = "Tasks", subtask = "task", points = "Weight",
  -- deleting an issue isn't asked to take its tasks along (Jira's is)
  subtasks_on_delete = "It has %d task(s); what becomes of them is GitLab's to decide.",
}

M.defaults = {
  base_url = nil,      -- "https://gitlab.com" or a self-managed instance
  hosts = nil,         -- more hosts its git remotes use (an ssh alias), e.g. { "git.corp.example" }
  token = nil,         -- default: netrc `password` / $TRACKER_<NAME>_TOKEN (scope: api) / `glab`
  netrc_machine = nil, -- default: the base_url host
  auth = "bearer",     -- personal / project / group access tokens
  -- Without a token anywhere: the one GitLab's CLI is logged in with
  -- (`glab config get token --host <host>`). false: never ask it; a string:
  -- the program's path.
  glab = true,
  project = nil,       -- "group/project"; default: the repository's, from its git remote
  -- What the licence offers: "auto" finds out once per project, "free" /
  -- "premium" say so (no probe).
  tier = "auto",
  -- The issue board whose lists are the statuses and the board view's
  -- columns: its id, or "default" for the project's first board.
  board = "default",
  default_query = nil, -- a saved query's name or a raw filter; nil = the first of `queries`
  -- What plays the sprint: "iteration" (Premium; listed and filtered, but
  -- GitLab's REST API can't move issues between them), "milestone" (create,
  -- edit, close, move issues), "auto" (iterations when the licence has them,
  -- else milestones) or false (no sprint views: milestones are releases here).
  sprints = "auto",
  -- Branches of an issue. `patterns`: Lua patterns over the lower-cased
  -- branch, one capture = the issue number, first match wins (default:
  -- 123-fix, issue-123-fix, feature/123-fix, …); `ignore`: branches that never
  -- name an issue (release-2, 17-0-stable); `template`: the name `gb` creates
  -- ({id} {slug} {slug_camel} {type}). Set here it beats `git.branch`; the
  -- default below gives way to a `git.branch` of the user's.
  branch = { patterns = nil, ignore = nil, template = "{id}-{slug}" },
  workflow = {
    categories = {},   -- board list (label) → "todo" | "in_progress" | "done"; default "in_progress"
    closed_limit = 50, -- closed issues a board shows (the most recently updated)
  },
  -- Labels that mean a priority, highest first, e.g. { "priority::high",
  -- "priority::medium", "priority::low" }: shown and edited as the priority.
  priority_labels = nil,
  -- The merge request `gm` opens for an issue's branch. `draft`: as a draft;
  -- `closes`: its description says "Closes #n" (merging then closes the
  -- issue — not what a team wants that verifies after the merge, see
  -- git.verify) instead of "Related to #n"; `target`: the branch it goes
  -- into (default: the project's default branch).
  merge_request = { draft = true, closes = false, target = nil },
  -- Tasks under an issue, a task's parent, an issue's iteration and health
  -- go through GitLab's GraphQL API (work items), asked once a day what it
  -- offers; false = never ask it: issues are what the REST API says.
  work_items = "auto",
  -- Saved filters (see query.lua for the syntax). `sections`: saved queries
  -- one under another, each with its header; `limit`: at most that many;
  -- `sprint = true` / `backlog = true`: the active sprint / what is in none.
  queries = {
    { name = "all", sections = { "mine", "open", "closed" } },
    { name = "mine", query = "assignee=@me order=updated_at" },
    { name = "open", query = "order=updated_at" },
    { name = "closed", query = "state=closed order=updated_at", limit = 50 },
    { name = "created", query = "author=@me order=updated_at" },
    { name = "sprint", sprint = true },
    { name = "backlog", backlog = true },
  },
}

local function fail(cb, err) cb(nil, err) end

local function base(pcfg) return client.base_url(pcfg) end

---Project path and issue number of `key`, or an error for the callback.
---@return string|nil project, string|nil iid, string|nil err
local function locate(pcfg, key)
  local project, iid = keys.split(pcfg, key)
  if not iid then return nil, nil, ("gitlab: %s is no issue key (expected #123 or group/project#123)"):format(tostring(key)) end
  if not project then
    return nil, nil, ("gitlab: no project for %s — not in a repository of %s, and providers.%s.project is unset")
      :format(key, base(pcfg), pcfg.name or "gitlab")
  end
  return project, iid
end

---API path of an issue.
local function issue_path(project, iid)
  return client.project_path(project) .. "/issues/" .. iid
end

-- region Licence tier and capabilities

local TIER_TTL = 24 * 60 * 60 * 1000

local function tier_key(pcfg)
  return ("gitlab:tier:%s:%s"):format(base(pcfg), tostring(pcfg.project))
end

---@return "free"|"premium"
local function tier(pcfg)
  if pcfg.tier == "free" or pcfg.tier == "premium" then return pcfg.tier end
  return cache.get(tier_key(pcfg)) or "free"
end

---What plays the sprint for this instance, see `defaults.sprints`.
---@return "iteration"|"milestone"|nil
local function sprint_mode(pcfg)
  local mode = pcfg.sprints
  if mode == false then return nil end
  if mode == "milestone" then return "milestone" end
  local premium = tier(pcfg) == "premium"
  if mode == "iteration" then return premium and "iteration" or nil end
  return premium and "iteration" or "milestone"
end

local function work_items_key(pcfg) return "gitlab:workitems:" .. base(pcfg) end

---What the instance's GraphQL API offers, see `probe_work_items`; {} while
---that isn't known, and with `work_items = false`.
---  graphql  it answers at all (mutations: an issue's iteration)
---  shape    how a work item says what it has: "features" | "widgets"
---  root     where one is found by its number: "project" | "namespace"
---@return { graphql: boolean?, shape: string?, root: string? }
local function work_items(pcfg)
  if pcfg.work_items == false then return {} end
  return cache.get(work_items_key(pcfg)) or {}
end

M._work_items = work_items

local BASE = {
  comments = true, edit_comments = true, delete_comments = true, transitions = true, assign = true,
  edit = true, create = true, labels = true, attachments = true, upload = true, links = true,
  clone = true, delete = true, dates = true, boards = true, rank = true,
  threads = true, activity = true, reactions = true, merge_requests = true, move = true,
}

function M.capabilities(pcfg)
  local caps = vim.deepcopy(BASE)
  local premium, wi = tier(pcfg) == "premium", work_items(pcfg)
  if premium then caps.story_points, caps.multi_assign = true, true end
  local mode = sprint_mode(pcfg)
  if mode then caps.sprints, caps.backlog = true, true end
  -- REST can set an issue's milestone; its iteration takes GraphQL
  if mode == "milestone" then caps.sprint_move, caps.sprint_manage = true, true end
  if mode == "iteration" and wi.graphql then caps.sprint_move = true end
  if pcfg.priority_labels and #pcfg.priority_labels > 0 then caps.priority = true end
  -- tasks under an issue: only where the hierarchy can be read and written
  if wi.shape then caps.subtasks = true end
  return caps
end

local probing = {} ---@type table<string, function[]>  cache key → waiting callbacks

---Run `ask(done)` once for everyone waiting on `ck`; `done()` lets them go.
---@return boolean asked  false: the question is out already, `cb` waits for it
local function once(ck, cb, ask)
  if probing[ck] then
    table.insert(probing[ck], cb)
    return false
  end
  probing[ck] = { cb }
  ask(function()
    local waiting = probing[ck]
    probing[ck] = nil
    for _, w in ipairs(waiting) do w() end
  end)
  return true
end

local function instance_key(pcfg) return "gitlab:instance:" .. base(pcfg) end

---What is known about the instance itself (not a project of it): its
---version, see `probe_instance`.
---@return { version: integer[]?, enterprise: boolean? }
local function instance(pcfg)
  return cache.get(instance_key(pcfg)) or {}
end

---Whether the instance runs GitLab `major.minor` or later; false while its
---version isn't known.
local function at_least(pcfg, major, minor)
  local v = instance(pcfg).version
  if not v then return false end
  return v[1] > major or (v[1] == major and v[2] >= minor)
end

M._instance = instance

---Ask the instance for its version, once a day (per instance: the projects
---of one share it). One that doesn't say is asked again after a while.
local function probe_instance(pcfg, cb)
  local ck = instance_key(pcfg)
  if cache.get(ck) or base(pcfg) == "" then return cb() end
  once(ck, cb, function(done)
    client.request(pcfg, "GET", "/metadata", nil, function(data)
      local major, minor = tostring(type(data) == "table" and data.version or ""):match("^(%d+)%.(%d+)")
      if major then
        cache.set(ck, { version = { tonumber(major), tonumber(minor) }, enterprise = data.enterprise == true }, TIER_TTL)
      else
        cache.set(ck, {}, 10 * 60 * 1000)
      end
      done()
    end)
  end)
end

---Find out the licence tier of the project, once a day: a Premium instance
---answers issues with a `weight` field (Free leaves it out); a project
---without issues is asked for its iterations, which only Premium has.
local function probe_tier(pcfg, cb)
  if pcfg.tier ~= "auto" or not pcfg.project then return cb() end
  local ck = tier_key(pcfg)
  if cache.get(ck) then return cb() end
  once(ck, cb, function(finish)
    local function done(found)
      if found then cache.set(ck, found, TIER_TTL) end
      finish()
    end
    local path = client.project_path(pcfg.project)
    client.request(pcfg, "GET", path .. "/issues", { query = { per_page = 1, state = "all" } }, function(data, _, _, _, raw)
      if not data then return done(nil) end -- no answer: ask again next time
      if raw and raw:find('"weight":', 1, true) then return done("premium") end
      if #data > 0 then return done("free") end
      client.request(pcfg, "GET", path .. "/iterations", { query = { per_page = 1 } }, function(iterations)
        done(iterations and "premium" or "free")
      end)
    end)
  end)
end

-- Work items in GraphQL: what a parent / child row needs of one.
local ITEM = "id iid title state webUrl workItemType { name }"

---A query named `name` for work item `$iid` of `$path`, selecting `fields`
---on it, in the words of schema `wi` (see probe_work_items).
---@param marker boolean|nil  also ask for the root's `__typename` (an answer that is one for sure)
local function work_item_query(wi, name, fields, marker)
  local head = ("query %s($path: ID!, $iid: String!) { %s"):format(name, marker and "__typename " or "")
  if wi.root == "namespace" then
    return ("%snamespace(fullPath: $path) { workItem(iid: $iid) { %s } } }"):format(head, fields)
  end
  return ("%sproject(fullPath: $path) { workItems(iid: $iid) { nodes { %s } } } }"):format(head, fields)
end

---What is asked of a work item to learn what it is under and what is under it.
local function hierarchy_fields(wi)
  local tree = ("parent { %s } children(first: 100) { nodes { %s } }"):format(ITEM, ITEM)
  if wi.shape == "features" then return ("id features { hierarchy { %s } }"):format(tree) end
  return ("id widgets { type ... on WorkItemWidgetHierarchy { %s } }"):format(tree)
end

-- How GitLab's schema has said it over the years, newest first: a work
-- item's parts are its `features` (before: `widgets`), and it is found
-- among its project's `workItems` (for a while: the namespace's `workItem`).
local SCHEMAS = {
  { root = "project", shape = "features" }, { root = "project", shape = "widgets" },
  { root = "namespace", shape = "features" }, { root = "namespace", shape = "widgets" },
}

---Find out how the instance's GraphQL API reads a work item's hierarchy,
---once a day (per instance), by asking for it: the first of SCHEMAS it
---accepts is the one. (Not by introspection: GitLab answers any such
---question with its whole schema, megabytes of it.) One that doesn't answer
---is asked again after a while; until then, and where it knows none of
---them, issues are what REST says they are.
local function probe_work_items(pcfg, cb)
  local ck = work_items_key(pcfg)
  if pcfg.work_items == false or cache.get(ck) or base(pcfg) == "" then return cb() end
  once(ck, cb, function(done)
    local function try(n)
      local wi = SCHEMAS[n]
      if not wi then
        cache.set(ck, { graphql = true }, TIER_TTL) -- it answers, in none of these words
        return done()
      end
      local query = work_item_query(wi, "trackerWorkItemProbe", hierarchy_fields(wi), true)
      -- no such issue: the question only has to be one the schema takes
      client.graphql(pcfg, query, { path = pcfg.project or "-", iid = "0" }, function(data, _, refused)
        if type(data) == "table" and data.__typename == "Query" then
          cache.set(ck, { graphql = true, root = wi.root, shape = wi.shape }, TIER_TTL)
          return done()
        end
        if refused then return try(n + 1) end
        cache.set(ck, {}, 10 * 60 * 1000) -- no GraphQL to talk to (now)
        done()
      end)
    end
    try(1)
  end)
end

---What `capabilities` and `fields` need to know: the instance's version,
---the licence of the project, what its GraphQL API offers.
function M.prepare(pcfg, cb)
  probe_instance(pcfg, function()
    probe_tier(pcfg, function() probe_work_items(pcfg, cb) end)
  end)
end

-- endregion

-- region Fields

---The fields of a GitLab issue: what its sidebar shows. The licence adds the
---weight and the iteration; the rows a team rarely fills (`optional`) only
---show once they are set.
---@return TrackerField[]
function M.fields(pcfg)
  local premium = tier(pcfg) == "premium"
  local out = {
    { id = "status", label = "Status", kind = "status" },
    { id = "type", label = "Type", kind = "type", set = "type_id", options = true },
    { id = "priority", label = "Priority", kind = "priority", cap = "priority" },
    premium and { id = "assignee", key = "assignees", label = "Assignees", kind = "users", empty = "Unassigned" }
      or { id = "assignee", label = "Assignee", kind = "user", empty = "Unassigned" },
    { id = "reporter", label = "Author", kind = "user", readonly = true, note = "the author of an issue can't be changed" },
    { id = "labels", label = "Labels", kind = "labels", options = true },
    { id = "milestone", label = "Milestone", kind = "option" },
  }
  local wi = work_items(pcfg)
  if premium then
    table.insert(out, { id = "iteration", label = "Iteration", kind = "option", readonly = not wi.graphql,
      note = "an issue's iteration is set through GitLab's GraphQL API, which didn't answer" })
    table.insert(out, { id = "epic", key = "parent", label = "Epic", kind = "issue", on = { "standard" }, optional = true,
      readonly = true, note = "the epic of an issue is changed in GitLab (gp opens it there)" })
  end
  -- a task's parent: the issue it is under
  if wi.shape then
    table.insert(out, { id = "parent", label = "Parent", kind = "issue", on = { "subtask" } })
  end
  vim.list_extend(out, {
    { id = "points", key = "story_points", label = "Weight", kind = "number", cap = "story_points" },
    { id = "due_date", label = "Due date", kind = "date" },
  })
  -- REST reads and writes the start date since GitLab 19.1
  if at_least(pcfg, 19, 1) then
    table.insert(out, { id = "start_date", label = "Start date", kind = "date", optional = true })
  end
  if premium then
    table.insert(out, { id = "health", label = "Health", kind = "option", optional = true, readonly = not wi.shape,
      note = "the health status is set through GitLab's GraphQL API, which didn't answer" })
  end
  vim.list_extend(out, {
    { id = "time", label = "Time", kind = "duration", detail = true },
    { id = "confidential", label = "Confidential", kind = "toggle" },
    { id = "locked", label = "Locked", kind = "toggle", optional = true, detail = true },
    { id = "subscribed", label = "Subscribed", kind = "toggle", optional = true, detail = true },
    { id = "checklist", label = "Checklist", kind = "info", optional = true,
      text = function(i) return i.checklist and ("%d/%d done"):format(i.checklist.done, i.checklist.total) or nil end },
    { id = "reactions", label = "Reactions", kind = "reactions", optional = true, detail = true },
  })
  return out
end

-- endregion

-- region Repository → project

local function host_of(url)
  local host = url and url:match("^%a[%w+.-]*://[^/]-@?([^/@:]+)") or nil
  return host and host:lower() or nil
end

---The repository lives on this instance when its remote's host is the
---base_url's (or one of `hosts`); its path there is the project.
---@param repo TrackerRepo
---@return { project: string }|nil
function M.detect(pcfg, repo)
  if not repo.host or not repo.path then return nil end
  local known = {}
  local own = host_of(pcfg.base_url)
  if own then known[own] = true end
  for _, h in ipairs(pcfg.hosts or {}) do known[h:lower()] = true end
  if not known[repo.host] then return nil end
  local path = repo.path
  -- an instance under a sub-path (https://host/gitlab): the path starts with it
  local sub = base(pcfg):match("^%a[%w+.-]*://[^/]+/(.+)$")
  if sub and path:sub(1, #sub + 1) == sub .. "/" then path = path:sub(#sub + 2) end
  return { project = path }
end

-- endregion

-- region Board lists (the workflow)

local BOARD_TTL = 5 * 60 * 1000

---@class TrackerGitlabBoard
---@field id string|nil
---@field name string|nil
---@field lists string[]        labels of its label lists, left to right
---@field skipped string[]      lists that aren't label lists (assignee, milestone, …)
---@field hide_open boolean
---@field hide_closed boolean

---@return TrackerGitlabBoard
local function board_of(raw)
  local out = { id = raw and tostring(raw.id) or nil, name = raw and raw.name or nil, lists = {}, skipped = {},
                hide_open = raw and raw.hide_backlog_list == true, hide_closed = raw and raw.hide_closed_list == true }
  local lists = vim.deepcopy(raw and raw.lists or {})
  table.sort(lists, function(a, b) return (a.position or 0) < (b.position or 0) end)
  for _, l in ipairs(lists) do
    if type(l.label) == "table" and l.label.name then
      table.insert(out.lists, l.label.name)
    else
      table.insert(out.skipped, l.list_type or "?")
    end
  end
  return out
end

---The board `board_id` ("default" / nil: the project's first), cached a few
---minutes. Never fails: a project without boards (or without access to
---them) has no lists, so issues are just open or closed.
---@param cb fun(board: TrackerGitlabBoard)
local function board_info(pcfg, board_id, cb)
  if not pcfg.project then return vim.schedule(function() cb(board_of(nil)) end) end
  board_id = board_id and tostring(board_id) or "default"
  local ck = ("gitlab:board:%s:%s:%s"):format(base(pcfg), pcfg.project, board_id)
  local hit = cache.get(ck)
  if hit then return vim.schedule(function() cb(hit) end) end
  local function done(raw)
    local board = board_of(raw)
    cache.set(ck, board, BOARD_TTL)
    cb(board)
  end
  local path = client.project_path(pcfg.project) .. "/boards"
  if board_id == "default" then
    client.request(pcfg, "GET", path, { query = { per_page = 1 } }, function(data) done(data and data[1] or nil) end)
  else
    client.request(pcfg, "GET", path .. "/" .. board_id, nil, function(data) done(data) end)
  end
end

---The lists of the provider's board: what statuses are read from.
---@param cb fun(lists: string[], board: TrackerGitlabBoard)
local function with_lists(pcfg, cb)
  board_info(pcfg, pcfg.board, function(board) cb(board.lists, board) end)
end

M._board_info = board_info

-- endregion

-- region Reads

function M.web_url(pcfg, key)
  local project, iid = keys.split(pcfg, key)
  if not project or not iid then return base(pcfg) end
  return ("%s/%s/-/issues/%s"):format(base(pcfg), project, iid)
end

---Where the token comes from (:checkhealth): the config, netrc, the
---environment, GitLab's CLI.
function M.credentials(pcfg) return client.credentials(pcfg) end

function M.myself(pcfg, cb)
  local ck = "gitlab:myself:" .. base(pcfg) .. ":" .. tostring(pcfg.name)
  local hit = cache.get(ck)
  if hit then return vim.schedule(function() cb(hit) end) end
  client.request(pcfg, "GET", "/user", nil, function(data, err)
    if not data then return fail(cb, err) end
    local user = mapper.user(data)
    cache.set(ck, user, 30 * 60 * 1000)
    cb(user)
  end)
end

---@param user TrackerUser
function M.mention(_, user)
  return "@" .. (user.username or user.name or "?")
end

---Issues of a list endpoint, mapped (statuses from the provider's board).
local function list_issues(pcfg, path, params, limit, cb)
  with_lists(pcfg, function(lists)
    client.paged(pcfg, path, params, limit, function(items, err, meta)
      if not items then return fail(cb, err) end
      cb(vim.tbl_map(function(raw) return mapper.issue(raw, pcfg, lists) end, items), nil, meta)
    end)
  end)
end

---@param text string  a filter line, see query.lua
---@param opts { limit: integer? }|nil
function M.search(pcfg, text, opts, cb)
  local q = query.parse(text)
  local path
  if q.group then
    path = "/groups/" .. require("tracker.http.client").uri_encode(q.group) .. "/issues"
  else
    local project = q.project or pcfg.project
    path = project and (client.project_path(project) .. "/issues") or "/issues"
  end
  list_issues(pcfg, path, q.params, (opts and opts.limit) or 200, cb)
end

---Free-text search of the project, most recently updated first.
---@param opts { limit: integer?, project: string? }|nil
function M.search_text(pcfg, text, opts, cb)
  opts = opts or {}
  local project = opts.project or pcfg.project
  local path = project and (client.project_path(project) .. "/issues") or "/issues"
  list_issues(pcfg, path, { search = text, order_by = "updated_at", scope = "all" }, opts.limit or 30, cb)
end

---The reactions given under `path` (an issue, one of its notes), counted;
---nil when they can't be read.
---@param cb fun(reactions: TrackerReaction[]|nil, awards: table[]|nil)
local function reactions_at(pcfg, path, cb)
  client.paged(pcfg, path .. "/award_emoji", nil, 300, function(items)
    if not items then return cb(nil) end
    if #items == 0 then return cb({}, items) end
    -- whose they are only matters once there are some
    M.myself(pcfg, function(me)
      local awards = vim.tbl_map(function(a)
        return { name = a.name, user = type(a.user) == "table" and tostring(a.user.id) or nil }
      end, items)
      cb(mapper.reactions(awards, me and me.id), items)
    end)
  end)
end

---`t.a.b.c`, nil as soon as a step isn't a table (JSON's null isn't one).
local function dig(t, ...)
  for _, k in ipairs({ ... }) do
    if type(t) ~= "table" then return nil end
    t = t[k]
  end
  return t
end

---The trailing number of a global id ("gid://gitlab/Note/12" → "12").
local function gid_number(gid)
  return type(gid) == "string" and gid:match("(%d+)$") or nil
end

-- Work items: what GitLab's GraphQL API knows about an issue and REST
-- doesn't — the issue it is under, the tasks under it. Asked in the words
-- the instance's schema has (see probe_work_items).

---The work item in the answer to a `work_item_query`.
local function work_item_of(wi, data)
  local item
  if wi.root == "namespace" then
    item = dig(data, "namespace", "workItem")
  else
    item = dig(data, "project", "workItems", "nodes", 1)
  end
  return type(item) == "table" and item or nil
end

local function hierarchy_off_key(pcfg) return "gitlab:graphql:hierarchy:" .. base(pcfg) end

---What issue `iid` is under and what is under it. A detail: `cb(nil)` where
---GraphQL can't say — an instance that fails isn't asked again for a while,
---and the issue shows as REST has it.
---@param cb fun(tree: { id: string?, parent: TrackerIssue?, children: TrackerIssue[] }|nil)
local function hierarchy(pcfg, project, iid, cb)
  local wi = work_items(pcfg)
  if not wi.shape or cache.get(hierarchy_off_key(pcfg)) then return vim.schedule(function() cb(nil) end) end
  local query = work_item_query(wi, "trackerWorkItemHierarchy", hierarchy_fields(wi))
  client.graphql(pcfg, query, { path = project, iid = tostring(iid) }, function(data)
    if not data then
      cache.set(hierarchy_off_key(pcfg), "off", 10 * 60 * 1000)
      return cb(nil)
    end
    local item = work_item_of(wi, data)
    if not item then return cb(nil) end
    local h
    if wi.shape == "features" then
      h = dig(item, "features", "hierarchy")
    else
      for _, w in ipairs(type(item.widgets) == "table" and item.widgets or {}) do
        if type(w) == "table" and w.type == "HIERARCHY" then h = w end
      end
    end
    local out = { id = item.id, children = {} }
    if type(h) == "table" then
      if type(h.parent) == "table" then out.parent = mapper.work_item(h.parent, pcfg) end
      local nodes = dig(h, "children", "nodes")
      for _, c in ipairs(type(nodes) == "table" and nodes or {}) do
        table.insert(out.children, mapper.work_item(c, pcfg))
      end
    end
    cb(out)
  end)
end

---The global id of work item `key`: mutations name it by that.
---@param cb fun(id: string|nil, err: string|nil)
local function work_item_id(pcfg, key, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() cb(nil, kerr) end) end
  local wi = work_items(pcfg)
  if not wi.root then
    return vim.schedule(function()
      cb(nil, "gitlab: this needs GitLab's GraphQL API (work items), which didn't answer or is too old here")
    end)
  end
  client.graphql(pcfg, work_item_query(wi, "trackerWorkItemId", "id"), { path = project, iid = tostring(iid) }, function(data, err)
    if not data then return cb(nil, err) end
    local item = work_item_of(wi, data)
    if not item or type(item.id) ~= "string" then
      return cb(nil, ("gitlab: %s isn't a work item GitLab's GraphQL API finds"):format(key))
    end
    cb(item.id)
  end)
end

---What a mutation's payload says went wrong (its `errors`), nil when nothing.
local function payload_error(payload)
  local errors = type(payload) == "table" and payload.errors or nil
  if type(errors) ~= "table" or #errors == 0 then return nil end
  return "gitlab: " .. table.concat(vim.tbl_map(tostring, errors), "; ")
end

local UPDATE = [[
mutation trackerWorkItemUpdate($input: WorkItemUpdateInput!) {
  workItemUpdate(input: $input) { workItem { id } errors }
}]]

---Change work item `key`: `input` is a WorkItemUpdateInput without its id.
---@param cb fun(ok: boolean|nil, err: string|nil)
local function update_work_item(pcfg, key, input, cb)
  work_item_id(pcfg, key, function(id, err)
    if not id then return cb(nil, err) end
    client.graphql(pcfg, UPDATE, { input = vim.tbl_extend("force", input, { id = id }) }, function(data, gerr)
      if not data then return cb(nil, gerr) end
      local perr = payload_error(data.workItemUpdate)
      if perr then return cb(nil, perr) end
      cb(true)
    end)
  end)
end

---Put `key` under `parent` (a key; false: under nothing).
local function set_parent(pcfg, key, parent, cb)
  if not parent then return update_work_item(pcfg, key, { hierarchyWidget = { parentId = vim.NIL } }, cb) end
  work_item_id(pcfg, parent, function(id, err)
    if not id then return cb(nil, err) end
    update_work_item(pcfg, key, { hierarchyWidget = { parentId = id } }, cb)
  end)
end

local SET_ITERATION = [[
mutation trackerIssueSetIteration($input: IssueSetIterationInput!) {
  issueSetIteration(input: $input) { issue { iid } errors }
}]]

---Put `key` into iteration `iteration_id` (nil / false: into none). REST
---has no way to.
local function set_iteration(pcfg, key, iteration_id, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() cb(nil, kerr) end) end
  local input = {
    projectPath = project, iid = tostring(iid),
    iterationId = iteration_id and ("gid://gitlab/Iteration/" .. tostring(iteration_id)) or vim.NIL,
  }
  client.graphql(pcfg, SET_ITERATION, { input = input }, function(data, err)
    if not data then return cb(nil, err) end
    local perr = payload_error(data.issueSetIteration)
    if perr then return cb(nil, perr) end
    cb(true)
  end)
end

-- REST's names for an issue's health → the GraphQL enum's
local HEALTH = { on_track = "onTrack", needs_attention = "needsAttention", at_risk = "atRisk" }

function M.get_issue(pcfg, key, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  with_lists(pcfg, function(lists)
    local issue, links, reactions, related, closing, tree, pending, failed = nil, nil, nil, nil, nil, nil, 6, nil
    local function step()
      pending = pending - 1
      if pending > 0 then return end
      if not issue then return fail(cb, failed) end
      -- all of them, where they could be read; else the two the issue counts itself
      if reactions then issue.reactions = #reactions > 0 and reactions or nil end
      -- the merge requests that mention the issue; the ones that close it on merge marked
      local closes, mrs, seen = {}, {}, {}
      for _, raw in ipairs(closing or {}) do closes[raw.id or raw.iid] = true end
      for _, raw in ipairs(vim.list_extend(vim.list_extend({}, related or {}), closing or {})) do
        local id = raw.id or raw.iid
        if not seen[id] then
          seen[id] = true
          table.insert(mrs, mapper.merge_request(raw, pcfg, closes[id]))
        end
      end
      issue.merge_requests = mrs
      -- what it is under (an issue; with the licence an epic) and the tasks under it
      if tree then
        if tree.parent then issue.parent = tree.parent end
        issue.subtasks = tree.children
      end
      issue.links = links or {}
      for _, l in ipairs(issue.links) do
        local open = not (l.issue.status and l.issue.status.category == "done")
        if l.type == "blocks" and l.direction == "inward" and open then issue.blocked = true end
      end
      cb(issue)
    end
    client.request(pcfg, "GET", issue_path(project, iid), nil, function(raw, err)
      if raw then issue = mapper.issue(raw, pcfg, lists) else failed = err end
      step()
    end)
    -- links are a detail: without them (no access, an older instance) the issue still shows
    client.request(pcfg, "GET", issue_path(project, iid) .. "/links", nil, function(list)
      links = vim.tbl_map(function(raw) return mapper.link(raw, pcfg, lists) end, list or {})
      step()
    end)
    reactions_at(pcfg, issue_path(project, iid), function(list)
      reactions = list
      step()
    end)
    client.paged(pcfg, issue_path(project, iid) .. "/related_merge_requests", nil, 100, function(list)
      related = list
      step()
    end)
    client.paged(pcfg, issue_path(project, iid) .. "/closed_by", nil, 100, function(list)
      closing = list
      step()
    end)
    hierarchy(pcfg, project, iid, function(found)
      tree = found
      step()
    end)
  end)
end

-- The reactions on an issue's notes in one question: REST has one per note.
local NOTE_REACTIONS = [[
query trackerNoteReactions($path: ID!, $iid: String!, $after: String) {
  project(fullPath: $path) {
    issue(iid: $iid) {
      notes(first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes { id awardEmoji { nodes { name user { id } } } }
      }
    }
  }
}]]

local function graphql_key(pcfg) return "gitlab:graphql:reactions:" .. base(pcfg) end

---Put the reactions on `comments`. A detail: an instance that can't answer
---(no GraphQL, an older schema) isn't asked again for a while, and the
---comments show without.
---@param comments TrackerComment[]
local function note_reactions(pcfg, project, iid, comments, cb)
  if #comments == 0 or cache.get(graphql_key(pcfg)) == "off" then return cb() end
  local by_id, awards = {}, {}
  for _, c in ipairs(comments) do by_id[c.id] = c end
  local function finish()
    if not next(awards) then return cb() end
    M.myself(pcfg, function(me)
      for id, list in pairs(awards) do by_id[id].reactions = mapper.reactions(list, me and me.id) end
      cb()
    end)
  end
  local function page(after, n)
    client.graphql(pcfg, NOTE_REACTIONS, { path = project, iid = tostring(iid), after = after }, function(data)
      local notes = dig(data, "project", "issue", "notes")
      if type(notes) ~= "table" then
        cache.set(graphql_key(pcfg), "off", 10 * 60 * 1000)
        return finish()
      end
      for _, node in ipairs(type(notes.nodes) == "table" and notes.nodes or {}) do
        local id, given = gid_number(node.id), dig(node, "awardEmoji", "nodes")
        if id and by_id[id] and type(given) == "table" and #given > 0 then
          awards[id] = vim.tbl_map(function(a) return { name = a.name, user = gid_number(dig(a, "user", "id")) } end, given)
        end
      end
      if dig(notes, "pageInfo", "hasNextPage") == true and n < 5 then return page(notes.pageInfo.endCursor, n + 1) end
      finish()
    end)
  end
  page(nil, 1)
end

---The comments people wrote, thread by thread (a thread's replies follow its
---first note). What GitLab notes itself — "added label …", "changed the
---description" — is the activity (get_activity), not a comment.
function M.get_comments(pcfg, key, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.paged(pcfg, issue_path(project, iid) .. "/discussions", nil, 500, function(items, err)
    if not items then return fail(cb, err) end
    local out = {}
    for _, d in ipairs(items) do
      local first = true
      for _, note in ipairs(type(d.notes) == "table" and d.notes or {}) do
        if not note.system then
          table.insert(out, mapper.comment(note, d.id and tostring(d.id) or nil, not first))
          first = false
        end
      end
    end
    note_reactions(pcfg, project, iid, out, function() cb(out) end)
  end)
end

---What happened to the issue besides its comments, oldest first: GitLab's
---own notes and the label, state and milestone changes it keeps apart. One
---of them not answering leaves the rest.
---@param cb fun(activity: TrackerActivity[]|nil, err: string|nil)
function M.get_activity(pcfg, key, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local path = issue_path(project, iid)
  local sources = {
    { "note", "/notes", { sort = "asc", order_by = "created_at", activity_filter = "only_activity" } },
    { "label", "/resource_label_events" },
    { "state", "/resource_state_events" },
    { "milestone", "/resource_milestone_events" },
  }
  local out, pending, answered, failed = {}, #sources, 0, nil
  for n, src in ipairs(sources) do
    client.paged(pcfg, path .. src[2], src[3], 500, function(items, err)
      if items then
        answered = answered + 1
        for _, raw in ipairs(items) do
          local a = mapper.activity(src[1], raw)
          if a then
            a.order = n
            table.insert(out, a)
          end
        end
      else
        failed = failed or err
      end
      pending = pending - 1
      if pending > 0 then return end
      if answered == 0 then return fail(cb, failed) end
      table.sort(out, function(a, b)
        if (a.created or "") ~= (b.created or "") then return (a.created or "") < (b.created or "") end
        if a.order ~= b.order then return a.order < b.order end
        return a.id < b.id
      end)
      for _, a in ipairs(out) do a.order = nil end
      cb(out)
    end)
  end
end

-- endregion

-- region Markdown out: uploads and alerts

-- Callout panels of the editor (see ui/editor.lua) → GitLab's alert types.
local ALERTS = { INFO = "NOTE", SUCCESS = "TIP", ERROR = "CAUTION" }

---@param md string
---@return string
local function alerts(md)
  return (("\n" .. md):gsub("(\n[%s>]*%[!)(%u+)(%])", function(a, kind, b)
    return a .. (ALERTS[kind] or kind) .. b
  end):sub(2))
end

M._alerts = alerts

---Upload one file to the project; cb({ markdown, url, filename }).
local function upload_file(pcfg, project, path, cb)
  -- quoted: curl -F would read ; or , in a path as options
  local form = { { "file", '@"' .. path:gsub('"', '\\"') .. '"' } }
  client.request(pcfg, "POST", client.project_path(project) .. "/uploads", { form = form, timeout = 300 }, function(data, err)
    if not data then return fail(cb, err) end
    cb({ markdown = data.markdown, url = data.url, filename = data.alt or vim.fs.basename(path) })
  end)
end

---Upload `paths` one after another; cb(uploads in that order).
local function upload_all(pcfg, project, paths, cb)
  local out, i = {}, 0
  local function next_one()
    i = i + 1
    if not paths[i] then return cb(out) end
    upload_file(pcfg, project, paths[i], function(up, err)
      if not up then return fail(cb, err) end
      table.insert(out, up)
      next_one()
    end)
  end
  next_one()
end

---Markdown ready to send: the files its `(upload:…)` lines point at are
---uploaded to the project and the lines become GitLab's own links to them;
---callouts become GitLab alerts.
---@param cb fun(md: string|nil, err: string|nil)
local function outgoing(pcfg, project, md, cb)
  md = md or ""
  local lines = vim.split(md, "\n", { plain = true })
  local todo = files.scan_uploads(lines)
  local stray = files.upload_error(md)
  if stray then return vim.schedule(function() cb(nil, stray) end) end
  if #todo == 0 then return vim.schedule(function() cb(alerts(md)) end) end
  for _, t in ipairs(todo) do
    if not vim.uv.fs_stat(t.path) then
      return vim.schedule(function() cb(nil, "tracker: file not found: " .. t.path) end)
    end
  end
  upload_all(pcfg, project, vim.tbl_map(function(t) return t.path end, todo), function(ups, err)
    if not ups then return cb(nil, err) end
    for n, t in ipairs(todo) do
      lines[t.n] = t.prefix .. (ups[n].markdown or ("[%s](%s)"):format(ups[n].filename, ups[n].url))
    end
    cb(alerts(table.concat(lines, "\n")))
  end)
end

M._outgoing = outgoing

-- endregion

-- region Comments

function M.add_comment(pcfg, key, markdown, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  outgoing(pcfg, project, markdown, function(md, uerr)
    if not md then return fail(cb, uerr) end
    client.request(pcfg, "POST", issue_path(project, iid) .. "/notes", { body = { body = md } }, function(data, err)
      if not data then return fail(cb, err) end
      cb(mapper.comment(data))
    end)
  end)
end

---Answer `comment` in its thread. A comment that had no replies becomes a
---thread by it.
---@param comment TrackerComment
function M.reply_comment(pcfg, key, comment, markdown, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  if not comment.thread then
    return vim.schedule(function() fail(cb, "gitlab: this comment is in no thread to reply in") end)
  end
  outgoing(pcfg, project, markdown, function(md, uerr)
    if not md then return fail(cb, uerr) end
    local path = ("%s/discussions/%s/notes"):format(issue_path(project, iid), comment.thread)
    client.request(pcfg, "POST", path, { body = { body = md } }, function(data, err)
      if not data then return fail(cb, err) end
      cb(mapper.comment(data, comment.thread, true))
    end)
  end)
end

---Give the reaction `name` (an emoji name, "thumbsup") to the issue, or to
---its comment `comment_id` — or take mine back when it is there already.
---@param comment_id string|nil
---@param cb fun(res: { name: string, on: boolean }|nil, err: string|nil)
function M.react(pcfg, key, comment_id, name, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local path = issue_path(project, iid) .. (comment_id and ("/notes/" .. comment_id) or "")
  M.myself(pcfg, function(me, merr)
    if not me then return fail(cb, merr) end
    client.paged(pcfg, path .. "/award_emoji", nil, 300, function(items, err)
      if not items then return fail(cb, err) end
      for _, a in ipairs(items) do
        if a.name == name and type(a.user) == "table" and tostring(a.user.id) == me.id then
          return client.request(pcfg, "DELETE", ("%s/award_emoji/%s"):format(path, a.id), nil, function(data, derr)
            if not data then return fail(cb, derr) end
            cb({ name = name, on = false })
          end)
        end
      end
      client.request(pcfg, "POST", path .. "/award_emoji", { body = { name = name } }, function(data, perr)
        if not data then return fail(cb, perr) end
        cb({ name = name, on = true })
      end)
    end)
  end)
end

function M.edit_comment(pcfg, key, id, markdown, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  outgoing(pcfg, project, markdown, function(md, uerr)
    if not md then return fail(cb, uerr) end
    client.request(pcfg, "PUT", issue_path(project, iid) .. "/notes/" .. id, { body = { body = md } }, function(data, err)
      if not data then return fail(cb, err) end
      cb(mapper.comment(data))
    end)
  end)
end

function M.delete_comment(pcfg, key, id, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "DELETE", issue_path(project, iid) .. "/notes/" .. id, nil, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

-- endregion

-- region Merge requests

---The branch merge requests of `project` go into when nothing says
---otherwise: its default branch (asked once a day).
---@param cb fun(branch: string|nil, err: string|nil)
local function default_branch(pcfg, project, cb)
  local ck = ("gitlab:default_branch:%s:%s"):format(base(pcfg), project)
  local hit = cache.get(ck)
  if hit then return vim.schedule(function() cb(hit) end) end
  client.request(pcfg, "GET", client.project_path(project), nil, function(data, err)
    if not data then return fail(cb, err) end
    if type(data.default_branch) ~= "string" then
      return fail(cb, ("gitlab: project %s has no default branch"):format(project))
    end
    cache.set(ck, data.default_branch, TIER_TTL)
    cb(data.default_branch)
  end)
end

---How a merge request's description names issue `iid` of `project`: "#12"
---from the project's own, its full reference from another's.
local function issue_ref(project, iid, mr_project)
  return (mr_project == project and "" or project) .. "#" .. iid
end

---Whether `text` names the issue already (so GitLab lists the merge request
---on it): "#12" not followed by another digit, or the issue's address.
local function mentions(text, pcfg, project, iid, mr_project)
  text = type(text) == "string" and text or ""
  ---`ref` as a word of its own: "#12" isn't in "#123", nor in another project's "group/lib#12"
  local function has(ref)
    local from = 1
    while true do
      local s, e = text:find(ref, from, true)
      if not s then return false end
      local before, after = s > 1 and text:sub(s - 1, s - 1) or "", text:sub(e + 1, e + 1)
      if not after:match("%d") and not before:match("[%w_/.-]") then return true end
      from = e + 1
    end
  end
  return has(("%s/%s/-/issues/%s"):format(base(pcfg), project, iid))
    or has(project .. "#" .. iid)
    or (mr_project == project and has("#" .. iid))
end

M._mentions = mentions

---The project a merge request of the issue lives in: the repository's (the
---branch is there), which needn't be the issue's — a project that only
---tracks issues, an issue of another project.
---@param repo TrackerRepo|nil  the repository's remote (host, path)
local function repo_project(pcfg, project, repo)
  local found = repo and M.detect(pcfg, repo)
  return found and found.project or project
end

---The open merge request of a branch, false when it has none.
---@param where { branch: string, repo: TrackerRepo? }  `repo`: where the branch is (default: the issue's project)
---@param cb fun(mr: TrackerMergeRequest|false|nil, err: string|nil)
function M.branch_merge_request(pcfg, key, where, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "GET", client.project_path(repo_project(pcfg, project, where.repo)) .. "/merge_requests",
    { query = { source_branch = where.branch, state = "opened", per_page = 1 } }, function(list, err)
      if not list then return fail(cb, err) end
      cb(list[1] and mapper.merge_request(list[1], pcfg) or false)
    end)
end

---Open a merge request for the issue from branch `source` (which must be on
---the remote). It names the issue, so GitLab lists it there: "Related to
---#12", or "Closes #12" with `closes` — merging then closes the issue.
---@param opts { source: string, repo: TrackerRepo?, target: string?, title: string?, draft: boolean?, closes: boolean? }
---@param cb fun(mr: TrackerMergeRequest|nil, err: string|nil)
function M.create_merge_request(pcfg, key, opts, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local mr_project = repo_project(pcfg, project, opts.repo)
  local conf = pcfg.merge_request or {}
  local function pick(name) -- the call's word, else the config's
    if opts[name] ~= nil then return opts[name] end
    return conf[name]
  end
  local function create(target)
    local title = opts.title and vim.trim(opts.title) ~= "" and opts.title or ("Resolve " .. key)
    -- a draft is a title that starts with "Draft:"
    if pick("draft") and not title:match("^%s*[Dd]raft:") then title = "Draft: " .. title end
    local body = {
      source_branch = opts.source, target_branch = target, title = title,
      description = (pick("closes") and "Closes " or "Related to ") .. issue_ref(project, iid, mr_project),
    }
    client.request(pcfg, "POST", client.project_path(mr_project) .. "/merge_requests", { body = body }, function(data, err)
      if not data then return fail(cb, err) end
      cb(mapper.merge_request(data, pcfg, pick("closes") == true))
    end)
  end
  local target = pick("target")
  if target then return create(target) end
  default_branch(pcfg, mr_project, function(branch, err)
    if not branch then return fail(cb, err) end
    create(branch)
  end)
end

---Make the merge request at `url` (what a `git.create` script opened) name
---the issue, when it doesn't: "Related to #12" at the end of its description.
---Nothing is changed in one that names it already.
---@param url string  …/<project>/-/merge_requests/<iid>
---@param cb fun(res: { linked: boolean, key: string }|nil, err: string|nil)
function M.link_merge_request(pcfg, key, url, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local mr_project, mr_iid = url:sub(#base(pcfg) + 2):match("^(.-)/%-/merge_requests/(%d+)")
  if url:sub(1, #base(pcfg)) ~= base(pcfg) or not mr_project then
    return vim.schedule(function() fail(cb, "gitlab: not a merge request of this instance: " .. url) end)
  end
  local path = ("%s/merge_requests/%s"):format(client.project_path(mr_project), mr_iid)
  client.request(pcfg, "GET", path, nil, function(mr, err)
    if not mr then return fail(cb, err) end
    local description = type(mr.description) == "string" and mr.description or ""
    local res = { linked = false, key = mapper.merge_request(mr, pcfg).key }
    if mentions(description, pcfg, project, iid, mr_project) or mentions(mr.title, pcfg, project, iid, mr_project) then
      return cb(res)
    end
    local line = "Related to " .. issue_ref(project, iid, mr_project)
    local text = vim.trim(description) == "" and line or (description:gsub("%s+$", "") .. "\n\n" .. line)
    client.request(pcfg, "PUT", path, { body = { description = text } }, function(data, perr)
      if not data then return fail(cb, perr) end
      res.linked = true
      cb(res)
    end)
  end)
end

-- endregion

-- region Attachments

---Upload files and post them as a comment: GitLab keeps uploads with the
---project, a comment is what ties them to the issue.
---@param paths string[]
function M.upload_attachments(pcfg, key, paths, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  upload_all(pcfg, project, paths, function(ups, err)
    if not ups then return fail(cb, err) end
    local body = table.concat(vim.tbl_map(function(u) return u.markdown or u.url end, ups), "\n\n")
    client.request(pcfg, "POST", issue_path(project, iid) .. "/notes", { body = { body = body } }, function(data, nerr)
      if not data then return fail(cb, nerr) end
      local out = {}
      mapper.uploads(body, out, {})
      cb(out)
    end)
  end)
end

---Delete an uploaded file (needs the Maintainer role); `id` =
---"<secret>/<file name>". The text that linked it keeps a dead link.
function M.delete_attachment(pcfg, key, id, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "DELETE", client.project_path(project) .. "/uploads/" .. id, nil, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

---@param attachment TrackerAttachment|{ url: string }
function M.download_attachment(pcfg, attachment, path, cb)
  local project = attachment.project or pcfg.project
  local id = attachment.id
  if not id and attachment.url then
    -- an upload linked by its full address on this instance
    local b = base(pcfg)
    if attachment.url:sub(1, #b + 1) == b .. "/" then
      local p, rest = attachment.url:sub(#b + 2):match("^(.-)/uploads/(%x+/[^?#]+)")
      if p then project, id = (p:gsub("/%-$", "")), rest end
    end
  end
  if id and project then
    return client.download(pcfg, client.project_path(project) .. "/uploads/" .. id, path, cb)
  end
  if attachment.url then return client.download(pcfg, attachment.url, path, cb) end
  vim.schedule(function() cb(nil, "gitlab: nothing to download") end)
end

-- endregion

-- region Links

function M.link_types(pcfg, cb)
  local out = { { id = "relates_to", name = "relates_to", inward = "relates to", outward = "relates to" } }
  if tier(pcfg) == "premium" then
    table.insert(out, { id = "blocks", name = "blocks", inward = "is blocked by", outward = "blocks" })
  end
  vim.schedule(function() cb(out) end)
end

---@param link { type: string, direction: "outward"|"inward", key: string }
function M.add_link(pcfg, key, link, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local other_project, other_iid, oerr = locate(pcfg, link.key)
  if not other_project then return vim.schedule(function() fail(cb, oerr) end) end
  local kind = "relates_to"
  if link.type == "blocks" then kind = link.direction == "inward" and "is_blocked_by" or "blocks" end
  client.request(pcfg, "POST", issue_path(project, iid) .. "/links",
    { body = { target_project_id = other_project, target_issue_iid = tonumber(other_iid), link_type = kind } },
    function(data, err)
      if not data then return fail(cb, err) end
      cb(true)
    end)
end

function M.delete_link(pcfg, key, link_id, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "DELETE", issue_path(project, iid) .. "/links/" .. link_id, nil, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

-- endregion

-- region Status (open / the board's lists / closed)

---The statuses an issue can move to: every other one of Open, the board's
---lists and Closed.
function M.get_transitions(pcfg, key, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  with_lists(pcfg, function(lists)
    client.request(pcfg, "GET", issue_path(project, iid), nil, function(raw, err)
      if not raw then return fail(cb, err) end
      local current = mapper.status(raw, lists, pcfg)
      local out = {}
      local function add(status, name)
        if status.id ~= current.id then table.insert(out, { id = status.id, name = name, to = status }) end
      end
      add(mapper.OPEN, raw.state == "closed" and "Reopen" or "Open")
      for _, l in ipairs(lists) do add(mapper.list_status(l, pcfg), l) end
      add(mapper.CLOSED, "Close")
      cb(out)
    end)
  end)
end

---@param id string  "open" | "closed" | "label:<list label>"
function M.transition(pcfg, key, id, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  with_lists(pcfg, function(lists)
    client.request(pcfg, "GET", issue_path(project, iid), nil, function(raw, err)
      if not raw then return fail(cb, err) end
      local body = {}
      if id == "closed" then
        body.state_event = "close"
      else
        if raw.state == "closed" then body.state_event = "reopen" end
        local target = id:match("^label:(.+)$")
        local has, drop = {}, {}
        for _, l in ipairs(raw.labels or {}) do has[l] = true end
        for _, l in ipairs(lists) do
          if has[l] and l ~= target then table.insert(drop, l) end
        end
        if #drop > 0 then body.remove_labels = table.concat(drop, ",") end
        if target and not has[target] then body.add_labels = target end
      end
      if vim.tbl_isempty(body) then return cb(true) end
      client.request(pcfg, "PUT", issue_path(project, iid), { body = body }, function(data, uerr)
        if not data then return fail(cb, uerr) end
        cb(true)
      end)
    end)
  end)
end

-- endregion

-- region Edits

function M.assignable_users(pcfg, key, text, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local q = {}
  if text and text ~= "" then q.query = text end
  client.paged(pcfg, client.project_path(project) .. "/members/all", q, 300, function(items, err)
    if not items then return fail(cb, err) end
    local out = {}
    for _, u in ipairs(items) do
      if u.state == nil or u.state == "active" then table.insert(out, mapper.user(u)) end
    end
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
    cb(out)
  end)
end

---@param user_id string|nil  nil unassigns
function M.assign(pcfg, key, user_id, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  -- 0 = nobody (GitLab's own way to clear the assignees)
  local ids = { user_id and tonumber(user_id) or 0 }
  client.request(pcfg, "PUT", issue_path(project, iid), { body = { assignee_ids = ids } }, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

function M.priorities(pcfg, cb)
  local out = {}
  for n, name in ipairs(pcfg.priority_labels or {}) do
    table.insert(out, { id = tostring(n), name = name, level = mapper.priority_level(pcfg, n) })
  end
  vim.schedule(function() cb(out) end)
end

---@param fields table  see providers/init.lua update_issue
function M.update_issue(pcfg, key, fields, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local body = {}
  if fields.summary then body.title = fields.summary end
  if fields.labels then body.labels = table.concat(fields.labels, ",") end
  if fields.story_points ~= nil then body.weight = fields.story_points or vim.NIL end
  if fields.due_date ~= nil then body.due_date = fields.due_date or "" end
  if fields.start_date ~= nil then body.start_date = fields.start_date or "" end
  if fields.assignees then
    -- 0 = nobody (GitLab's own way to clear the assignees)
    body.assignee_ids = #fields.assignees > 0 and vim.tbl_map(tonumber, fields.assignees) or { 0 }
  end
  if fields.milestone ~= nil then body.milestone_id = fields.milestone and tonumber(fields.milestone) or 0 end -- 0 = none
  if fields.confidential ~= nil then body.confidential = fields.confidential end
  if fields.locked ~= nil then body.discussion_locked = fields.locked end
  if fields.type_id then body.issue_type = fields.type_id end
  -- labels change by what is added and removed: the rest (the board's list
  -- labels, which are the status) stays as it is
  local add, drop = vim.list_extend({}, fields.labels_add or {}), vim.list_extend({}, fields.labels_remove or {})
  if fields.priority_id then
    local wanted = (pcfg.priority_labels or {})[tonumber(fields.priority_id)]
    vim.list_extend(drop, vim.tbl_filter(function(l) return l ~= wanted end, pcfg.priority_labels or {}))
    if wanted then table.insert(add, wanted) end
  end
  if #drop > 0 then body.remove_labels = table.concat(drop, ",") end
  if #add > 0 then body.add_labels = table.concat(add, ",") end
  -- what the issue endpoint doesn't take: notifications and time tracking
  local path = issue_path(project, iid)
  local extra = {} ---@type { [1]: string, [2]: table|nil }[]  path, query
  if fields.subscribed ~= nil then table.insert(extra, { path .. (fields.subscribed and "/subscribe" or "/unsubscribe") }) end
  if fields.time_estimate ~= nil then
    table.insert(extra, fields.time_estimate and { path .. "/time_estimate", { duration = fields.time_estimate } }
      or { path .. "/reset_time_estimate" })
  end
  if fields.time_spent ~= nil then
    table.insert(extra, fields.time_spent and { path .. "/add_spent_time", { duration = fields.time_spent } }
      or { path .. "/reset_spent_time" })
  end
  -- what REST has no word for: the parent, the iteration, the health status
  local after = {} ---@type fun(done: fun(ok: boolean|nil, err: string|nil))[]
  if fields.parent ~= nil then
    table.insert(after, function(done) set_parent(pcfg, key, fields.parent, done) end)
  end
  if fields.iteration ~= nil then
    table.insert(after, function(done) set_iteration(pcfg, key, fields.iteration, done) end)
  end
  if fields.health ~= nil then
    table.insert(after, function(done)
      local status = fields.health and HEALTH[fields.health] or vim.NIL
      if fields.health and status == vim.NIL then
        return done(nil, "gitlab: no health status " .. tostring(fields.health))
      end
      update_work_item(pcfg, key, { healthStatusWidget = { healthStatus = status } }, done)
    end)
  end
  local function graph(n)
    local step = after[n]
    if not step then return cb(true) end
    step(function(ok, err)
      if not ok then return fail(cb, err) end
      graph(n + 1)
    end)
  end
  local function rest(n)
    local step = extra[n]
    if not step then return graph(1) end
    client.request(pcfg, "POST", step[1], { query = step[2] }, function(data, err, status)
      -- 304: it is that way already (subscribed twice)
      if not data and status ~= 304 then return fail(cb, err) end
      rest(n + 1)
    end)
  end
  local function send()
    if vim.tbl_isempty(body) then return rest(1) end
    client.request(pcfg, "PUT", path, { body = body }, function(data, err)
      if not data then return fail(cb, err) end
      rest(1)
    end)
  end
  if fields.description == nil then return send() end
  outgoing(pcfg, project, fields.description, function(md, uerr)
    if not md then return fail(cb, uerr) end
    body.description = md
    send()
  end)
end

local OPTIONS_TTL = 5 * 60 * 1000

---What a field is picked from: the project's labels (without the ones that
---are the status or the priority here — those change through their own
---fields), its open milestones (its groups' too), the issue types.
---@param field_id string
function M.field_options(pcfg, key, field_id, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  if field_id == "type" then
    local out = {}
    for _, t in ipairs({ "issue", "incident", "test_case" }) do
      local it = mapper.issue_type(t)
      table.insert(out, { id = it.id, name = it.name })
    end
    return vim.schedule(function() cb(out) end)
  end
  if field_id == "labels" then
    with_lists(pcfg, function(lists)
      local workflow = {}
      for _, l in ipairs(lists) do workflow[l] = true end
      for _, l in ipairs(pcfg.priority_labels or {}) do workflow[l] = true end
      local function answer(all)
        cb(vim.tbl_filter(function(o) return not workflow[o.name] end, all))
      end
      local ck = ("gitlab:labels:%s:%s"):format(base(pcfg), project)
      local hit = cache.get(ck)
      if hit then return answer(hit) end
      client.paged(pcfg, client.project_path(project) .. "/labels", nil, 1000, function(items, err)
        if not items then return fail(cb, err) end
        local all = vim.tbl_map(function(l) return { id = l.name, name = l.name, color = l.color } end, items)
        cache.set(ck, all, OPTIONS_TTL)
        answer(all)
      end)
    end)
    return
  end
  if field_id == "iteration" then
    client.paged(pcfg, client.project_path(project) .. "/iterations", { state = "opened" }, 200, function(items, err)
      if not items then return fail(cb, err) end
      local out = vim.tbl_map(function(raw)
        local s = mapper.sprint(raw, "iteration")
        return { id = tostring(s.id), name = s.name, start = s.start_date or "9999" }
      end, items)
      table.sort(out, function(a, b) return a.start < b.start end)
      cb(vim.tbl_map(function(o) return { id = o.id, name = o.name } end, out))
    end)
    return
  end
  if field_id == "health" then
    local out = {}
    for _, id in ipairs({ "on_track", "needs_attention", "at_risk" }) do
      table.insert(out, { id = id, name = mapper.HEALTH[id] })
    end
    return vim.schedule(function() cb(out) end)
  end
  if field_id == "milestone" then
    client.paged(pcfg, client.project_path(project) .. "/milestones", { state = "active", include_ancestors = "true" }, 200,
      function(items, err)
        if not items then return fail(cb, err) end
        -- the next one due first, undated ones last
        table.sort(items, function(a, b)
          local da, db = a.due_date or "9999", b.due_date or "9999"
          if da ~= db then return da < db end
          return (a.title or "") < (b.title or "")
        end)
        cb(vim.tbl_map(function(m) return { id = tostring(m.id), name = m.title or "?" } end, items))
      end)
    return
  end
  vim.schedule(function() fail(cb, ("gitlab: nothing to pick %s from"):format(field_id)) end)
end

function M.issue_types(pcfg, _, cb)
  vim.schedule(function()
    local types = { mapper.issue_type("issue"), mapper.issue_type("incident") }
    -- a task is what goes under an issue (a "sub-task" to the views)
    if work_items(pcfg).shape then table.insert(types, mapper.issue_type("task")) end
    cb(types)
  end)
end

---@param fields { project: string, type_id: string?, summary: string, description: string? }
function M.create_issue(pcfg, fields, cb)
  local project = fields.project or pcfg.project
  if not project then return vim.schedule(function() fail(cb, "gitlab: no project to create the issue in") end) end
  -- under an issue goes a task: created like any issue, then put under it
  if fields.parent and not work_items(pcfg).shape then
    return vim.schedule(function()
      fail(cb, "gitlab: a task under an issue needs GitLab's GraphQL API (work items), which didn't answer or is too old here")
    end)
  end
  outgoing(pcfg, project, fields.description, function(md, uerr)
    if not md then return fail(cb, uerr) end
    local body = { title = fields.summary, description = md ~= "" and md or nil }
    if fields.type_id and fields.type_id ~= "issue" then body.issue_type = fields.type_id end
    if fields.parent then body.issue_type = "task" end
    client.request(pcfg, "POST", client.project_path(project) .. "/issues", { body = body }, function(raw, err)
      if not raw then return fail(cb, err) end
      local scoped = vim.tbl_extend("force", pcfg, { project = pcfg.project or project })
      local res = { id = tostring(raw.id), key = keys.make(scoped, project, raw.iid), url = raw.web_url }
      if not fields.parent then return cb(res) end
      set_parent(scoped, res.key, fields.parent, function(ok, perr)
        if not ok then
          return fail(cb, ("gitlab: %s was created, but not put under %s: %s"):format(res.key, fields.parent, tostring(perr)))
        end
        cb(res)
      end)
    end)
  end)
end

function M.delete_issue(pcfg, key, _, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "DELETE", issue_path(project, iid), nil, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

---A copy under a new title: description, labels, assignees, milestone,
---weight and due date as they are; `opts.link` relates it to the original.
---@param opts { summary: string, link: boolean? }
function M.clone_issue(pcfg, key, opts, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "GET", issue_path(project, iid), nil, function(raw, err)
    if not raw then return fail(cb, err) end
    local body = {
      title = opts.summary,
      description = raw.description,
      labels = table.concat(raw.labels or {}, ","),
      assignee_ids = vim.tbl_map(function(u) return u.id end, raw.assignees or {}),
      milestone_id = raw.milestone and raw.milestone.id or nil,
      weight = raw.weight,
      due_date = raw.due_date,
    }
    if raw.issue_type and raw.issue_type ~= "issue" then body.issue_type = raw.issue_type end
    if #body.assignee_ids == 0 then body.assignee_ids = nil end
    client.request(pcfg, "POST", client.project_path(project) .. "/issues", { body = body }, function(new, cerr)
      if not new then return fail(cb, cerr) end
      local res = { id = tostring(new.id), key = keys.make(pcfg, project, new.iid), url = new.web_url,
                    subtasks = {}, dropped = {}, failed = {} }
      if not opts.link then return cb(res) end
      client.request(pcfg, "POST", issue_path(project, tostring(new.iid)) .. "/links",
        { body = { target_project_id = project, target_issue_iid = tonumber(iid), link_type = "relates_to" } },
        function() cb(res) end) -- the copy exists either way
    end)
  end)
end

-- endregion

-- region Boards

function M.boards(pcfg, project, cb)
  project = project or pcfg.project
  if not project then return vim.schedule(function() fail(cb, "gitlab: no project") end) end
  client.paged(pcfg, client.project_path(project) .. "/boards", nil, 100, function(items, err)
    if not items then return fail(cb, err) end
    cb(vim.tbl_map(function(b) return { id = tostring(b.id), name = b.name or ("Board " .. b.id), type = "kanban" } end, items))
  end)
end

---Columns: Open, the board's label lists, Closed (minus the two the board
---hides).
function M.board_columns(pcfg, board_id, cb)
  board_info(pcfg, board_id, function(board)
    local columns = {}
    if not board.hide_open then table.insert(columns, { name = mapper.OPEN.name, statuses = { mapper.OPEN.id } }) end
    for _, l in ipairs(board.lists) do table.insert(columns, { name = l, statuses = { "label:" .. l } }) end
    if not board.hide_closed then table.insert(columns, { name = mapper.CLOSED.name, statuses = { mapper.CLOSED.id } }) end
    cb(columns, nil, { name = board.name })
  end)
end

-- Sprints: iterations or milestones, see `defaults.sprints`.

---@param cb fun(sprints: TrackerSprint[]|nil, err: string|nil)
local function all_sprints(pcfg, cb)
  local mode = sprint_mode(pcfg)
  if not mode or not pcfg.project then return vim.schedule(function() cb({}) end) end
  local path = client.project_path(pcfg.project) .. (mode == "iteration" and "/iterations" or "/milestones")
  local q = { state = "all" }
  if mode == "milestone" then q.include_ancestors = "true" end
  client.paged(pcfg, path, q, 200, function(items, err)
    if not items then return fail(cb, err) end
    local out = vim.tbl_map(function(raw) return mapper.sprint(raw, mode) end, items)
    -- oldest first, undated ones last: the order a sprint list reads in
    table.sort(out, function(a, b)
      local sa, sb = a.start_date or a.end_date or "9999", b.start_date or b.end_date or "9999"
      if sa ~= sb then return sa < sb end
      return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
    end)
    cb(out)
  end)
end

function M.sprints(pcfg, _, cb) all_sprints(pcfg, cb) end

local function sprints_in(pcfg, states, cb)
  all_sprints(pcfg, function(list, err)
    if not list then return fail(cb, err) end
    cb(vim.tbl_filter(function(s) return states[s.state] == true end, list))
  end)
end

function M.active_sprints(pcfg, _, cb) sprints_in(pcfg, { active = true }, cb) end

function M.open_sprints(pcfg, _, cb) sprints_in(pcfg, { active = true, future = true }, cb) end

---Issues of a board: a sprint's (open and closed), else every open issue
---plus the latest closed ones; in the board's own order.
function M.board_issues(pcfg, board_id, sprint_id, cb)
  if not pcfg.project then return vim.schedule(function() fail(cb, "gitlab: no project") end) end
  local path = client.project_path(pcfg.project) .. "/issues"
  board_info(pcfg, board_id, function(board)
    local function map(items) return vim.tbl_map(function(raw) return mapper.issue(raw, pcfg, board.lists) end, items) end
    local order = { order_by = "relative_position", sort = "asc" }
    if sprint_id then
      all_sprints(pcfg, function(list, serr)
        if not list then return fail(cb, serr) end
        local sprint
        for _, s in ipairs(list) do
          if s.id == tostring(sprint_id) then sprint = s end
        end
        if not sprint then return fail(cb, "gitlab: no sprint " .. tostring(sprint_id)) end
        local q = vim.tbl_extend("force", order, sprint.kind == "iteration" and { iteration_id = sprint.id } or { milestone = sprint.name })
        client.paged(pcfg, path, q, 500, function(items, err)
          if not items then return fail(cb, err) end
          cb(map(items))
        end)
      end)
      return
    end
    client.paged(pcfg, path, vim.tbl_extend("force", order, { state = "opened" }), 500, function(open, err)
      if not open then return fail(cb, err) end
      local limit = type(pcfg.workflow) == "table" and pcfg.workflow.closed_limit or 50
      if board.hide_closed or limit <= 0 then return cb(map(open)) end
      client.paged(pcfg, path, { state = "closed", order_by = "updated_at", sort = "desc" }, limit, function(closed)
        cb(vim.list_extend(map(open), map(closed or {})))
      end)
    end)
  end)
end

---Open issues in no sprint.
function M.backlog(pcfg, _, cb)
  if not pcfg.project then return vim.schedule(function() fail(cb, "gitlab: no project") end) end
  local q = { state = "opened", order_by = "relative_position", sort = "asc" }
  if sprint_mode(pcfg) == "iteration" then q.iteration_id = "None" else q.milestone = "None" end
  list_issues(pcfg, client.project_path(pcfg.project) .. "/issues", q, 500, cb)
end

---Run `fn(key, done(ok, err))` for each key in turn; cb(true) or the first error.
local function each(keys_, fn, cb)
  local i = 0
  local function next_one()
    i = i + 1
    if not keys_[i] then return cb(true) end
    fn(keys_[i], function(ok, err)
      if not ok then return fail(cb, err) end
      next_one()
    end)
  end
  next_one()
end

local function set_milestone(pcfg, key, milestone_id, done)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return done(nil, kerr) end
  client.request(pcfg, "PUT", issue_path(project, iid), { body = { milestone_id = milestone_id } }, function(data, err)
    done(data ~= nil, err)
  end)
end

function M.move_to_sprint(pcfg, sprint_id, keys_, cb)
  if sprint_mode(pcfg) == "iteration" then
    return each(keys_, function(key, done) set_iteration(pcfg, key, sprint_id, done) end, cb)
  end
  each(keys_, function(key, done) set_milestone(pcfg, key, tonumber(sprint_id), done) end, cb)
end

function M.move_to_backlog(pcfg, keys_, cb)
  if sprint_mode(pcfg) == "iteration" then
    return each(keys_, function(key, done) set_iteration(pcfg, key, nil, done) end, cb)
  end
  each(keys_, function(key, done) set_milestone(pcfg, key, 0, done) end, cb) -- 0 = no milestone
end

---Move the issue to another project of the instance: GitLab closes it here
---and opens it there under a new number, with its discussion.
---@param target string  the project's path ("group/other")
---@param cb fun(issue: TrackerIssue|nil, err: string|nil)  the issue where it is now
function M.move_issue(pcfg, key, target, cb)
  local project, iid, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  target = vim.trim(target or ""):gsub("^/+", ""):gsub("/+$", "")
  if target == "" or target == project then
    return vim.schedule(function() fail(cb, ("gitlab: %s is in %s already"):format(key, project)) end)
  end
  -- the endpoint wants the project's number
  client.request(pcfg, "GET", client.project_path(target), nil, function(data, err)
    if not data or not data.id then return fail(cb, err or ("gitlab: no project " .. target)) end
    client.request(pcfg, "POST", issue_path(project, iid) .. "/move", { body = { to_project_id = data.id } }, function(raw, merr)
      if not raw then return fail(cb, merr) end
      cb(mapper.issue(raw, pcfg))
    end)
  end)
end

local function day(ts) return type(ts) == "string" and ts:sub(1, 10) or nil end

---@param fields TrackerSprintFields
local function milestone_body(fields)
  local body = {}
  if fields.name then body.title = fields.name end
  if fields.goal ~= nil then body.description = fields.goal or "" end
  if fields.start_date ~= nil then body.start_date = day(fields.start_date) or "" end
  if fields.end_date ~= nil then body.due_date = day(fields.end_date) or "" end
  if fields.state == "closed" then body.state_event = "close" end
  if fields.state == "active" then body.state_event = "activate" end
  return body
end

function M.create_sprint(pcfg, _, fields, cb)
  client.request(pcfg, "POST", client.project_path(pcfg.project) .. "/milestones", { body = milestone_body(fields) },
    function(raw, err)
      if not raw then return fail(cb, err) end
      cb(mapper.sprint(raw, "milestone"))
    end)
end

function M.update_sprint(pcfg, sprint_id, fields, cb)
  client.request(pcfg, "PUT", client.project_path(pcfg.project) .. "/milestones/" .. sprint_id,
    { body = milestone_body(fields) }, function(raw, err)
      if not raw then return fail(cb, err) end
      cb(mapper.sprint(raw, "milestone"))
    end)
end

---Re-rank `keys` (in this order) right after / before another issue, as a
---drag on the board would.
---@param where { after: string?, before: string? }
function M.rank(pcfg, keys_, where, cb)
  local target = where.after or where.before
  local ids = {} ---@type table<string, integer>  key → global id
  local function id_of(key, done)
    if ids[key] then return done(ids[key]) end
    local project, iid, kerr = locate(pcfg, key)
    if not project then return done(nil, kerr) end
    client.request(pcfg, "GET", issue_path(project, iid), nil, function(raw, err)
      ids[key] = raw and raw.id or nil
      done(ids[key], err)
    end)
  end
  -- the first goes next to the target; each following one right after its predecessor
  local anchor, param = target, where.after and "move_before_id" or "move_after_id"
  each(keys_, function(key, done)
    id_of(anchor, function(anchor_id, aerr)
      if not anchor_id then return done(nil, aerr) end
      local project, iid, kerr = locate(pcfg, key)
      if not project then return done(nil, kerr) end
      -- reorder names the NEIGHBOURS: move_before_id = the issue that ends up before this one
      client.request(pcfg, "PUT", issue_path(project, iid) .. "/reorder", { body = { [param] = anchor_id } }, function(data, err)
        if not data then return done(nil, err) end
        anchor, param = key, "move_before_id"
        done(true)
      end)
    end)
  end, cb)
end

-- endregion

return M
