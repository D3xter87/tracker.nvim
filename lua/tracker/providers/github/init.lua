-- GitHub provider: the REST API (github.com, GitHub Enterprise).
--
-- How GitHub's model lands on the tracker's:
--   project    the repository's own (`owner/repo`, read from the git remote
--              — see `detect`), unless `project` names one
--   key        `#123` in that repository, `owner/repo#123` elsewhere
--   status     open or closed — and why it was closed: done (Closed), not
--              planned, a duplicate
--   users      known by their login, which is what an issue says of them
--   text       GitHub Flavored Markdown, as it is
--
-- The repository's issue list also carries its pull requests (to GitHub's
-- API a pull request is an issue); they are left out everywhere here.
--
-- Not there (GitHub's REST API has no way, or a later step): boards
-- (Projects), sub-issues as rows, the pull requests of an issue, links,
-- uploading files, deleting an issue.

local client = require("tracker.providers.github.client")
local mapper = require("tracker.providers.github.mapper")
local keys = require("tracker.providers.github.keys")
local query = require("tracker.providers.github.query")
local cache = require("tracker.state")
local files = require("tracker.util.files")
local git = require("tracker.util.git")

local M = { name = "github", label = "GitHub", query_label = "Filter", keys = keys }

M.defaults = {
  base_url = nil,      -- "https://github.com" or a GitHub Enterprise instance
  api_url = nil,       -- default: api.github.com / <base_url>/api/v3
  hosts = nil,         -- more hosts its git remotes use, e.g. { "git.corp.example" } (ssh aliases are found by themselves)
  token = nil,         -- default: netrc `password` / $TRACKER_<NAME>_TOKEN, else `gh auth token`
  netrc_machine = nil, -- default: the base_url host
  auth = "bearer",     -- personal access tokens (classic: scope `repo`; fine-grained: Issues read / write)
  gh = true,           -- without a token of its own, use the one GitHub's CLI is logged in with; false = never
  project = nil,       -- "owner/repo"; default: the repository's, from its git remote
  default_query = nil, -- a saved query's name or a raw filter; nil = the first of `queries`
  -- Branches of an issue, as GitLab's (see providers/gitlab): `patterns`,
  -- `ignore`, and the `template` `gb` names a new one by.
  branch = { patterns = nil, ignore = nil, template = "{id}-{slug}" },
  -- Saved filters (see query.lua for the syntax). `sections`: saved queries
  -- one under another, each with its header; `limit`: at most that many.
  queries = {
    { name = "all", sections = { "mine", "open", "closed" } },
    { name = "mine", query = "assignee=@me order=updated" },
    { name = "open", query = "order=updated" },
    { name = "closed", query = "state=closed order=updated", limit = 50 },
    { name = "created", query = "author=@me order=updated" },
  },
}

M.capabilities = {
  comments = true, edit_comments = true, delete_comments = true, transitions = true, assign = true,
  multi_assign = true, edit = true, create = true, labels = true, clone = true,
  activity = true, reactions = true,
}

local function fail(cb, err) cb(nil, err) end

local function base(pcfg) return client.base_url(pcfg) end

---Repository and issue number of `key`, or an error for the callback.
---@return string|nil project, string|nil number, string|nil err
local function locate(pcfg, key)
  local project, number = keys.split(pcfg, key)
  if not number then
    return nil, nil, ("github: %s is no issue key (expected #123 or owner/repo#123)"):format(tostring(key))
  end
  if not project then
    return nil, nil, ("github: no repository for %s — not in a repository of %s, and providers.%s.project is unset")
      :format(key, base(pcfg), pcfg.name or "github")
  end
  return project, number
end

---API path of an issue.
local function issue_path(project, number)
  return client.repo_path(project) .. "/issues/" .. number
end

---A pull request, as the issue endpoints list it too.
local function is_pr(raw) return type(raw) == "table" and raw.pull_request ~= nil end

-- region Fields

---The fields of a GitHub issue: what its sidebar shows.
---@return TrackerField[]
function M.fields()
  return {
    { id = "status", label = "Status", kind = "status" },
    { id = "type", label = "Type", kind = "type", readonly = true, note = "the issue type is changed on GitHub" },
    { id = "assignee", key = "assignees", label = "Assignees", kind = "users", empty = "Unassigned" },
    { id = "reporter", label = "Author", kind = "user", readonly = true, note = "the author of an issue can't be changed" },
    { id = "labels", label = "Labels", kind = "labels", options = true },
    { id = "milestone", label = "Milestone", kind = "option" },
    { id = "locked", label = "Locked", kind = "toggle", optional = true, detail = true },
    { id = "sub_issues", label = "Sub-issues", kind = "info", optional = true,
      text = function(i) return i.sub_issues and ("%d/%d done"):format(i.sub_issues.done, i.sub_issues.total) or nil end },
    { id = "reactions", label = "Reactions", kind = "reactions", optional = true, detail = true },
  }
end

-- endregion

-- region Repository → project

local function host_of(url)
  local host = url and url:match("^%a[%w+.-]*://[^/]-@?([^/@:]+)") or nil
  return host and host:lower() or nil
end

---The repository lives on this instance when its remote's host is the
---base_url's (also as `ssh.<host>`, GitHub's ssh over the https port) or
---one of `hosts` — or an alias of ~/.ssh/config for one of them
---(`git@github-work:owner/repo`). Its path there is the project.
---@param repo TrackerRepo
---@return { project: string }|nil
function M.detect(pcfg, repo)
  if not repo.host or not repo.path then return nil end
  local known = {}
  local own = host_of(pcfg.base_url)
  if own then known[own], known["ssh." .. own] = true, true end
  for _, h in ipairs(pcfg.hosts or {}) do known[h:lower()] = true end
  if not known[repo.host] then
    local real = git.ssh_hostname(repo.written or repo.host)
    if not (real and known[real]) then return nil end
  end
  local owner, name = repo.path:match("^([^/]+)/([^/]+)$")
  if not owner then return nil end
  return { project = owner .. "/" .. name }
end

-- endregion

-- region Reads

function M.web_url(pcfg, key)
  local project, number = keys.split(pcfg, key)
  if not project or not number then return base(pcfg) end
  return ("%s/%s/issues/%s"):format(base(pcfg), project, number)
end

---Where the token comes from (:checkhealth): the config, netrc, the
---environment, GitHub's CLI.
function M.credentials(pcfg) return client.credentials(pcfg) end

function M.myself(pcfg, cb)
  local ck = "github:myself:" .. base(pcfg) .. ":" .. tostring(pcfg.name)
  local hit = cache.get(ck)
  if hit then return vim.schedule(function() cb(hit) end) end
  client.request(pcfg, "GET", "/user", nil, function(data, err)
    if not data then return fail(cb, err) end
    local user = mapper.user(data)
    if not user then return fail(cb, "github: /user didn't say who the token belongs to") end
    cache.set(ck, user, 30 * 60 * 1000)
    cb(user)
  end)
end

---@param user TrackerUser
function M.mention(_, user)
  return "@" .. (user.username or user.id or "?")
end

---Run `fn(login|nil)`: with my login when the filter says `@me`.
local function with_me(pcfg, q, cb, fn)
  if not query.needs_me(q) then return fn(nil) end
  M.myself(pcfg, function(me, err)
    if not me then return fail(cb, err) end
    fn(me.id)
  end)
end

---@param text string  a filter line, see query.lua
---@param opts { limit: integer? }|nil
function M.search(pcfg, text, opts, cb)
  local q = query.parse(text)
  local project = q.project or pcfg.project
  local limit = (opts and opts.limit) or 200
  local function answer(items, err, meta)
    if not items then return fail(cb, err) end
    cb(vim.tbl_map(function(raw) return mapper.issue(raw, pcfg) end, items), nil, meta)
  end
  -- outside a repository a filter has to say whose issues it means: "every
  -- open issue" would be every one on GitHub
  if not project and not query.personal(q) then
    return vim.schedule(function()
      fail(cb, ("github: no repository here (not one of %s, and providers.%s.project is unset) — a filter then needs "
        .. "`project=owner/repo` or a person (`assignee=@me`)"):format(base(pcfg), pcfg.name or "github"))
    end)
  end
  with_me(pcfg, q, cb, function(me)
    if query.needs_search(q) or not project then
      return client.paged(pcfg, "/search/issues", query.search_params(q, project, me), limit, { items = "items" }, answer)
    end
    client.paged(pcfg, client.repo_path(project) .. "/issues", query.list_params(q, me), limit,
      { keep = function(raw) return not is_pr(raw) end }, answer)
  end)
end

---Free-text search of the repository, most recently updated first.
---@param opts { limit: integer?, project: string? }|nil
function M.search_text(pcfg, text, opts, cb)
  opts = opts or {}
  local q = { state = "all", filters = {}, text = text, order = "updated" }
  client.paged(pcfg, "/search/issues", query.search_params(q, opts.project or pcfg.project), opts.limit or 30, { items = "items" },
    function(items, err)
      if not items then return fail(cb, err) end
      cb(vim.tbl_map(function(raw) return mapper.issue(raw, pcfg) end, items))
    end)
end

---The reactions given under `path` (an issue, one of its comments), one by one.
---@param cb fun(list: table[]|nil, err: string|nil)
local function reactions_at(pcfg, path, cb)
  client.paged(pcfg, path .. "/reactions", nil, 300, nil, cb)
end

function M.get_issue(pcfg, key, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "GET", issue_path(project, number), nil, function(raw, err)
    if not raw then return fail(cb, err) end
    if is_pr(raw) then return fail(cb, ("github: %s is a pull request, not an issue"):format(key)) end
    local issue = mapper.issue(raw, pcfg)
    issue.links = {}
    -- whose the reactions are only matters once there are some; a detail:
    -- without the answer the issue shows the counts it has itself
    if not issue.reactions then return cb(issue) end
    reactions_at(pcfg, issue_path(project, number), function(list)
      if not list then return cb(issue) end
      M.myself(pcfg, function(me)
        local found = mapper.reactions(list, me and me.id)
        issue.reactions = #found > 0 and found or nil
        cb(issue)
      end)
    end)
  end)
end

---The comments, oldest first. (GitHub's issue comments have no threads.)
function M.get_comments(pcfg, key, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.paged(pcfg, issue_path(project, number) .. "/comments", nil, 500, nil, function(items, err)
    if not items then return fail(cb, err) end
    cb(vim.tbl_map(mapper.comment, items))
  end)
end

---What happened to the issue besides its comments, oldest first: its
---timeline (labels, assignees, closing, where it was mentioned, …).
---@param cb fun(activity: TrackerActivity[]|nil, err: string|nil)
function M.get_activity(pcfg, key, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.paged(pcfg, issue_path(project, number) .. "/timeline", nil, 500, nil, function(items, err)
    if not items then return fail(cb, err) end
    local out = {}
    for _, raw in ipairs(items) do
      local a = mapper.activity(raw)
      if a then table.insert(out, a) end
    end
    cb(out)
  end)
end

-- endregion

-- region Markdown out: alerts, no uploads

-- Callout panels of the editor (see ui/editor.lua) → GitHub's alert types.
local ALERTS = { INFO = "NOTE", SUCCESS = "TIP", ERROR = "CAUTION" }

---@param md string
---@return string
local function alerts(md)
  return (("\n" .. md):gsub("(\n[%s>]*%[!)(%u+)(%])", function(a, kind, b)
    return a .. (ALERTS[kind] or kind) .. b
  end):sub(2))
end

---Markdown ready to send: callouts become GitHub alerts. A text with an
---`(upload:…)` line is refused — GitHub's API takes no files, and sent as
---it is the line would publish a local path.
---@return string|nil md, string|nil err
local function outgoing(md)
  md = md or ""
  local todo, stray = files.scan_uploads(vim.split(md, "\n", { plain = true }))
  if #todo > 0 or stray then
    return nil, "github: files can't be uploaded through GitHub's API — take the (upload:…) line out (drag the file into the issue on GitHub)"
  end
  return alerts(md)
end

M._outgoing = outgoing

-- endregion

-- region Comments

function M.add_comment(pcfg, key, markdown, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local md, uerr = outgoing(markdown)
  if not md then return vim.schedule(function() fail(cb, uerr) end) end
  client.request(pcfg, "POST", issue_path(project, number) .. "/comments", { body = { body = md } }, function(data, err)
    if not data then return fail(cb, err) end
    cb(mapper.comment(data))
  end)
end

function M.edit_comment(pcfg, key, id, markdown, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local md, uerr = outgoing(markdown)
  if not md then return vim.schedule(function() fail(cb, uerr) end) end
  client.request(pcfg, "PATCH", client.repo_path(project) .. "/issues/comments/" .. id, { body = { body = md } }, function(data, err)
    if not data then return fail(cb, err) end
    cb(mapper.comment(data))
  end)
end

function M.delete_comment(pcfg, key, id, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "DELETE", client.repo_path(project) .. "/issues/comments/" .. id, nil, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

---Give the reaction `name` (an emoji name, "thumbsup") to the issue, or to
---its comment `comment_id` — or take mine back when it is there already.
---GitHub has eight reactions; any other emoji is refused.
---@param comment_id string|nil
---@param cb fun(res: { name: string, on: boolean }|nil, err: string|nil)
function M.react(pcfg, key, comment_id, name, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local content = mapper.reaction_content(name)
  if not content then
    return vim.schedule(function()
      fail(cb, ("github: no reaction :%s: — GitHub has thumbsup, thumbsdown, smile, tada, confused, heart, rocket, eyes"):format(name))
    end)
  end
  local path = comment_id and (client.repo_path(project) .. "/issues/comments/" .. comment_id) or issue_path(project, number)
  M.myself(pcfg, function(me, merr)
    if not me then return fail(cb, merr) end
    reactions_at(pcfg, path, function(list, err)
      if not list then return fail(cb, err) end
      for _, r in ipairs(list) do
        if r.content == content and type(r.user) == "table" and r.user.login == me.id then
          return client.request(pcfg, "DELETE", ("%s/reactions/%s"):format(path, r.id), nil, function(data, derr)
            if not data then return fail(cb, derr) end
            cb({ name = name, on = false })
          end)
        end
      end
      client.request(pcfg, "POST", path .. "/reactions", { body = { content = content } }, function(data, perr)
        if not data then return fail(cb, perr) end
        cb({ name = name, on = true })
      end)
    end)
  end)
end

-- endregion

-- region Status (open / closed, and why)

-- what closes an issue: the status it gets and GitHub's reason for it
local CLOSINGS = {
  { status = mapper.CLOSED, name = "Close as completed", reason = "completed" },
  { status = mapper.NOT_PLANNED, name = "Close as not planned", reason = "not_planned" },
}

---The statuses an issue can move to: reopened, or closed as done / as not
---planned.
function M.get_transitions(pcfg, key, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "GET", issue_path(project, number), nil, function(raw, err)
    if not raw then return fail(cb, err) end
    local current = mapper.status(raw)
    local out = {}
    if current.id ~= mapper.OPEN.id then table.insert(out, { id = mapper.OPEN.id, name = "Reopen", to = mapper.OPEN }) end
    for _, c in ipairs(CLOSINGS) do
      if c.status.id ~= current.id then table.insert(out, { id = c.status.id, name = c.name, to = c.status }) end
    end
    cb(out)
  end)
end

---@param id string  "open" | "closed" | "not_planned"
function M.transition(pcfg, key, id, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local body
  if id == mapper.OPEN.id then
    body = { state = "open", state_reason = "reopened" }
  else
    for _, c in ipairs(CLOSINGS) do
      if c.status.id == id then body = { state = "closed", state_reason = c.reason } end
    end
  end
  if not body then return vim.schedule(function() fail(cb, "github: no status " .. tostring(id)) end) end
  client.request(pcfg, "PATCH", issue_path(project, number), { body = body }, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

-- endregion

-- region Edits

---Who an issue of the repository can be assigned to.
function M.assignable_users(pcfg, key, text, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.paged(pcfg, client.repo_path(project) .. "/assignees", nil, 300, nil, function(items, err)
    if not items then return fail(cb, err) end
    local needle = text and text ~= "" and text:lower() or nil
    local out = {}
    for _, u in ipairs(items) do
      local user = mapper.user(u)
      if user and (not needle or user.id:lower():find(needle, 1, true)) then table.insert(out, user) end
    end
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
    cb(out)
  end)
end

---@param user_id string|nil  a login; nil unassigns
function M.assign(pcfg, key, user_id, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  -- {} is sent as an empty list: nobody
  local body = { assignees = user_id and { user_id } or {} }
  client.request(pcfg, "PATCH", issue_path(project, number), { body = body }, function(data, err)
    if not data then return fail(cb, err) end
    cb(true)
  end)
end

local OPTIONS_TTL = 5 * 60 * 1000

---The repository's labels, cached a few minutes.
---@param cb fun(labels: { id: string, name: string, color: string? }[]|nil, err: string|nil)
local function labels_of(pcfg, project, cb)
  local ck = ("github:labels:%s:%s"):format(base(pcfg), project)
  local hit = cache.get(ck)
  if hit then return vim.schedule(function() cb(hit) end) end
  client.paged(pcfg, client.repo_path(project) .. "/labels", nil, 1000, nil, function(items, err)
    if not items then return fail(cb, err) end
    local all = vim.tbl_map(function(l)
      return { id = l.name, name = l.name, color = type(l.color) == "string" and ("#" .. l.color) or nil }
    end, items)
    cache.set(ck, all, OPTIONS_TTL)
    cb(all)
  end)
end

---@param fields table  see providers/init.lua update_issue
function M.update_issue(pcfg, key, fields, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  local path = issue_path(project, number)
  local body = {}
  if fields.summary then body.title = fields.summary end
  if fields.labels then body.labels = fields.labels end
  if fields.assignees then body.assignees = fields.assignees end
  if fields.milestone ~= nil then body.milestone = fields.milestone and tonumber(fields.milestone) or vim.NIL end
  if fields.description ~= nil then
    local md, uerr = outgoing(fields.description)
    if not md then return vim.schedule(function() fail(cb, uerr) end) end
    body.body = md
  end
  -- the lock is an endpoint of its own
  local function lock()
    if fields.locked == nil then return cb(true) end
    -- locking takes an (empty) object: a PUT without a body is refused for
    -- its missing Content-Length
    local lopts = fields.locked and { body = vim.empty_dict() } or nil
    client.request(pcfg, fields.locked and "PUT" or "DELETE", path .. "/lock", lopts, function(data, err)
      if not data then return fail(cb, err) end
      cb(true)
    end)
  end
  local function send()
    if vim.tbl_isempty(body) then return lock() end
    client.request(pcfg, "PATCH", path, { body = body }, function(data, err)
      if not data then return fail(cb, err) end
      lock()
    end)
  end
  -- labels change by what is added and removed; GitHub takes the whole set
  local add, drop = fields.labels_add or {}, fields.labels_remove or {}
  if fields.labels or (#add == 0 and #drop == 0) then return send() end
  client.request(pcfg, "GET", path, nil, function(raw, err)
    if not raw then return fail(cb, err) end
    local gone, set = {}, {}
    for _, l in ipairs(drop) do gone[l] = true end
    for _, l in ipairs(raw.labels or {}) do
      local name = type(l) == "table" and l.name or l
      if not gone[name] and not vim.tbl_contains(set, name) then table.insert(set, name) end
    end
    for _, l in ipairs(add) do
      if not vim.tbl_contains(set, l) then table.insert(set, l) end
    end
    body.labels = set
    send()
  end)
end

---What a field is picked from: the repository's labels, its open milestones.
---@param field_id string
function M.field_options(pcfg, key, field_id, cb)
  local project, _, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  if field_id == "labels" then return labels_of(pcfg, project, cb) end
  if field_id == "milestone" then
    client.paged(pcfg, client.repo_path(project) .. "/milestones", { state = "open" }, 200, nil, function(items, err)
      if not items then return fail(cb, err) end
      -- the next one due first, undated ones last
      table.sort(items, function(a, b)
        local da, db = a.due_on or "9999", b.due_on or "9999"
        if da ~= db then return da < db end
        return (a.title or "") < (b.title or "")
      end)
      cb(vim.tbl_map(function(m) return { id = tostring(m.number), name = m.title or "?" } end, items))
    end)
    return
  end
  vim.schedule(function() fail(cb, ("github: nothing to pick %s from"):format(field_id)) end)
end

function M.issue_types(_, _, cb)
  vim.schedule(function() cb({ mapper.issue_type(nil) }) end)
end

---@param fields { project: string, type_id: string?, summary: string, description: string?, parent: string? }
function M.create_issue(pcfg, fields, cb)
  local project = fields.project or pcfg.project
  if not project then return vim.schedule(function() fail(cb, "github: no repository to create the issue in") end) end
  if fields.parent then
    return vim.schedule(function() fail(cb, "github: an issue under another (a sub-issue) is created on GitHub") end)
  end
  local md, uerr = outgoing(fields.description)
  if not md then return vim.schedule(function() fail(cb, uerr) end) end
  local body = { title = fields.summary, body = md ~= "" and md or nil }
  client.request(pcfg, "POST", client.repo_path(project) .. "/issues", { body = body }, function(raw, err)
    if not raw then return fail(cb, err) end
    local scoped = vim.tbl_extend("force", pcfg, { project = pcfg.project or project })
    cb({ id = tostring(raw.id), key = keys.make(scoped, project, raw.number), url = raw.html_url })
  end)
end

---A copy under a new title: description, labels, assignees and milestone as
---they are; `opts.link` names the original at the end of the description
---("Cloned from #12"), which GitHub shows on both.
---@param opts { summary: string, link: boolean? }
function M.clone_issue(pcfg, key, opts, cb)
  local project, number, kerr = locate(pcfg, key)
  if not project then return vim.schedule(function() fail(cb, kerr) end) end
  client.request(pcfg, "GET", issue_path(project, number), nil, function(raw, err)
    if not raw then return fail(cb, err) end
    local text = type(raw.body) == "string" and raw.body or ""
    if opts.link then text = (text:gsub("%s+$", "") .. "\n\nCloned from #" .. number):gsub("^%s+", "") end
    local body = {
      title = opts.summary,
      body = text ~= "" and text or nil,
      labels = vim.tbl_map(function(l) return type(l) == "table" and l.name or l end, raw.labels or {}),
      assignees = vim.tbl_map(function(u) return u.login end, raw.assignees or {}),
      milestone = type(raw.milestone) == "table" and raw.milestone.number or nil,
    }
    if #body.labels == 0 then body.labels = nil end
    if #body.assignees == 0 then body.assignees = nil end
    client.request(pcfg, "POST", client.repo_path(project) .. "/issues", { body = body }, function(new, cerr)
      if not new then return fail(cb, cerr) end
      cb({ id = tostring(new.id), key = keys.make(pcfg, project, new.number), url = new.html_url,
           subtasks = {}, dropped = {}, failed = {} })
    end)
  end)
end

---An image a text links, by its address.
---@param attachment TrackerAttachment|{ url: string }
function M.download_attachment(pcfg, attachment, path, cb)
  if not attachment.url then return vim.schedule(function() cb(nil, "github: nothing to download") end) end
  client.download(pcfg, attachment.url, path, cb)
end

-- endregion

return M
