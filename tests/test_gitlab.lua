-- GitLab provider against a stubbed transport: the requests it builds
-- (method, path, query, JSON body) and how it reads GitLab's answers.

local h = require("helpers")
local http = require("tracker.http.client")
local gitlab = require("tracker.providers.gitlab")
local mapper = require("tracker.providers.gitlab.mapper")
local query = require("tracker.providers.gitlab.query")
local cache = require("tracker.state")

require("tracker").setup({})

local PCFG = vim.tbl_extend("force", vim.deepcopy(gitlab.defaults), {
  name = "gitlab", type = "gitlab", base_url = "https://gitlab.example/", token = "glpat-x",
  project = "group/app", tier = "free",
})
local API = "https://gitlab.example/api/v4"
local PROJECT = API .. "/projects/group%2Fapp"

local real_request = http.request
local sent, responses, asides

-- What the provider asks on the side (the instance's version, …): answered
-- by address, outside the queue, and kept apart in `asides`, so a test's
-- queue only holds what it is about. A test's own `routes` come first. A
-- pattern is matched against "<METHOD> <url>" — and, for a GraphQL request,
-- against "<METHOD> <url>#<operation name>" too.
local ASIDE = {
  { "/api/v4/metadata$", { status = 404, body = "{}" } },
  { "^GET .*/award_emoji$", { status = 200, body = "[]" } }, -- nobody reacted
  -- a schema without work items: whichever way they are asked for
  { "/api/graphql#trackerWorkItemProbe$", { status = 200, body = [[{"errors":[{"message":"Field 'workItems' doesn't exist on type 'Project'"}]}]] } },
  { "/api/graphql#trackerNoteReactions$", { status = 200, body = '{"data":{"project":{"issue":{"notes":{"nodes":[]}}}}}' } },
  { "^GET .*/related_merge_requests$", { status = 200, body = "[]" } }, -- no merge request names it
  { "^GET .*/closed_by$", { status = 200, body = "[]" } },
}

---Queue responses ({ status, body, headers }); every http.request pops the
---next one. The provider's caches start empty.
---@param routes { [1]: string, [2]: table }[]|nil  URL pattern → response, answered by address
local function stub(list, routes)
  cache.clear("gitlab:")
  sent, responses, asides = {}, list, {}
  local by_url = vim.list_extend(vim.list_extend({}, routes or {}), ASIDE)
  http.request = function(opts, cb)
    local r
    local address = (opts.method or "GET") .. " " .. opts.url
    local named = opts.url:match("/api/graphql$") and opts.body
      and address .. "#" .. (vim.json.decode(opts.body).query:match("^%s*%a+%s+([%w_]+)") or "") or address
    for _, route in ipairs(by_url) do
      if address:find(route[1]) or named:find(route[1]) then r = route[2] break end
    end
    if r then
      table.insert(asides, opts)
    else
      table.insert(sent, opts)
      r = table.remove(responses, 1) or { status = 200, body = "{}" }
    end
    vim.schedule(function()
      local ok = r.status >= 200 and r.status < 300
      cb({ ok = ok, status = r.status, body = r.body, headers = r.headers or {},
           err = not ok and http.describe_error(r.status) or nil })
    end)
  end
end

---Run an async provider call to completion.
local function run(fn)
  local res, done = {}, false
  fn(function(...)
    res = vim.F.pack_len(...)
    done = true
  end)
  vim.wait(2000, function() return done end, 5)
  http.request = real_request
  assert(done, "callback never ran")
  return vim.F.unpack_len(res)
end

local function body(i) return vim.json.decode(sent[i].body) end
local function json(v) return { status = 200, body = vim.json.encode(v) } end

-- the project's first board: two label lists
local BOARD = json({ { id = 5, name = "Development", lists = {
  { id = 2, label = { name = "Review" }, position = 1 },
  { id = 1, label = { name = "Doing" }, position = 0 },
  { id = 3, list_type = "assignee", position = 2 },
} } })
local NO_BOARD = json({})

local function raw(iid, extra)
  return vim.tbl_extend("force", {
    id = 1000 + iid, iid = iid, project_id = 9, title = "Issue " .. iid, description = "Text",
    state = "opened", labels = {}, assignees = {}, author = { id = 1, name = "Jan Kowalski", username = "jan" },
    issue_type = "issue", web_url = "https://gitlab.example/group/app/-/issues/" .. iid,
    references = { short = "#" .. iid, full = "group/app#" .. iid },
    created_at = "2026-10-16T09:00:00.000Z", updated_at = "2026-10-16T10:00:00.000Z",
  }, extra or {})
end

local T = {}

T["query: a filter line becomes Issues API parameters"] = function()
  h.eq({ scope = "assigned_to_me", state = "opened", labels = "bug,ui", order_by = "updated_at", search = "login form" },
    query.parse("assignee=@me labels=bug,ui order=updated_at login form").params)
  h.eq({ assignee_id = "None", milestone = "Release 2", ["not[labels]"] = "wontfix" },
    query.parse('assignee=none state=all milestone="Release 2" not.labels=wontfix').params)
  h.eq({ state = "closed", author_username = "jan", iteration_id = "Current", weight = "3", issue_type = "incident",
         ["iids[]"] = { "1", "2" }, sort = "asc", confidential = "true" },
    query.parse("state=closed author=@jan iteration=current weight=3 type=Incident iids=1,2 sort=asc confidential=true").params)
  local q = query.parse("project=other/lib group=team search=crash")
  h.eq({ "other/lib", "team", "crash" }, { q.project, q.group, q.params.search })
  h.eq({ state = "opened" }, query.parse("").params)
end

T["the token: the config's, netrc's or the environment's, else what GitLab's CLI is logged in with"] = function()
  local auth, netrc = require("tracker.http.auth"), require("tracker.http.netrc")
  local client = require("tracker.providers.gitlab.client")
  local bare = vim.tbl_extend("force", PCFG, { glab = "/opt/glab" })
  bare.token = nil
  h.eq(true, gitlab.defaults.glab)
  h.cli("TRACKER_GITLAB_TOKEN", "glpat-cli\n", function(asked)
    -- one of the config: the CLI isn't run
    local creds = gitlab.credentials(vim.tbl_extend("force", bare, { token = "glpat-x" }))
    h.eq({ "glpat-x", "bearer", "config" }, { creds.token, creds.scheme, creds.source })
    netrc.resolve = function(machine) return machine == "gitlab.example" and "glpat-netrc" or nil end
    h.eq({ "glpat-netrc", "netrc (gitlab.example)" }, { gitlab.credentials(bare).token, gitlab.credentials(bare).source })
    netrc.resolve = function() return nil end
    vim.env.TRACKER_GITLAB_TOKEN = "glpat-env"
    h.eq("$TRACKER_GITLAB_TOKEN", gitlab.credentials(bare).source)
    vim.env.TRACKER_GITLAB_TOKEN = nil
    h.eq(0, #asked)

    -- none anywhere: glab's for this host, asked once and remembered
    local found = gitlab.credentials(bare)
    h.eq({ "glpat-cli", "bearer", "glab (gitlab.example)", "glab" }, { found.token, found.scheme, found.source, found.cli })
    h.eq({ { "/opt/glab", "config", "get", "token", "--host", "gitlab.example" } }, asked)
    stub({ { status = 200, body = '{"id":1}' } })
    run(function(cb) client.request(bare, "GET", "/user", nil, cb) end)
    h.eq("Bearer glpat-cli", sent[1].headers.Authorization)
    stub({ { status = 200, body = '{"data":{}}' } })
    run(function(cb) client.graphql(bare, "query trackerTest { currentUser { id } }", nil, cb) end)
    h.eq("Bearer glpat-cli", sent[1].headers.Authorization)
    h.eq(1, #asked)

    -- the server no longer takes it (an OAuth login's expires): asked again
    stub({ { status = 401, body = '{"message":"401 Unauthorized"}' } })
    local _, err = run(function(cb) client.request(bare, "GET", "/user", nil, cb) end)
    h.truthy(err:find("401 Unauthorized", 1, true), err)
    gitlab.credentials(bare)
    h.eq(2, #asked)

    -- turned off: never run, and the error doesn't send you to it
    auth.forget_cli()
    local none, nerr = gitlab.credentials(vim.tbl_extend("force", bare, { glab = false }))
    h.eq({ nil, 2 }, { none, #asked })
    h.truthy(nerr:find("TRACKER_GITLAB_TOKEN", 1, true) and not nerr:find("glab auth login", 1, true), nerr)
  end)
  -- not logged in to this host (nothing printed), or the program says something that is no token
  for _, said in ipairs({ "", "warning: could not read the keyring\n" }) do
    h.cli("TRACKER_GITLAB_TOKEN", said, function(asked)
      local none, err = gitlab.credentials(bare)
      h.eq({ nil, 1 }, { none, #asked })
      h.truthy(err:find("TRACKER_GITLAB_TOKEN", 1, true) and err:find("glab auth login", 1, true), err)
    end)
  end
end

T["search: bearer token, the project by its encoded path, statuses from the board's lists"] = function()
  stub({ BOARD, json({ raw(12, { labels = { "bug", "Doing", "Review" } }), raw(13), raw(14, { state = "closed" }) }) })
  local issues, err, meta = run(function(cb) gitlab.search(PCFG, "assignee=@me labels=bug", { limit = 50 }, cb) end)
  h.eq(nil, err)
  h.eq(false, meta.truncated)
  h.eq("Bearer glpat-x", sent[1].headers.Authorization)
  h.eq(PROJECT .. "/boards", sent[1].url)
  h.eq(PROJECT .. "/issues", sent[2].url)
  h.eq({ scope = "assigned_to_me", labels = "bug", state = "opened", page = 1, per_page = 50 }, sent[2].query)
  h.eq({ "#12", "#13", "#14" }, vim.tbl_map(function(i) return i.key end, issues))
  h.eq({ "gitlab", "group/app", "Issue 12", "https://gitlab.example/group/app/-/issues/12" },
    { issues[1].provider, issues[1].project, issues[1].summary, issues[1].url })
  -- the right-most list the issue has a label of
  h.eq({ id = "label:Review", name = "Review", category = "in_progress" }, issues[1].status)
  h.eq(mapper.OPEN, issues[2].status)
  h.eq(mapper.CLOSED, issues[3].status)
  h.eq({ "bug", "Doing", "Review" }, issues[1].labels)
  h.eq({}, issues[1].subtasks)
  h.eq({ id = "1", name = "Jan Kowalski", username = "jan" }, issues[1].reporter)
end

T["search: pages by x-next-page up to the limit"] = function()
  stub({
    NO_BOARD,
    { status = 200, body = vim.json.encode({ raw(1), raw(2) }), headers = { ["x-next-page"] = "2" } },
    { status = 200, body = vim.json.encode({ raw(3), raw(4) }), headers = { ["x-next-page"] = "3" } },
  })
  local issues, _, meta = run(function(cb) gitlab.search(PCFG, "", { limit = 3 }, cb) end)
  h.eq({ "#1", "#2", "#3" }, vim.tbl_map(function(i) return i.key end, issues))
  h.eq(true, meta.truncated)
  h.eq({ 1, 3 }, { sent[2].query.page, sent[2].query.per_page })
  h.eq(2, sent[3].query.page)
end

T["search: another project keeps its path in the key; a group lists its issues"] = function()
  stub({ NO_BOARD, json({ raw(3, { references = { full = "other/lib#3" } }) }) })
  local issues = run(function(cb) gitlab.search(PCFG, "project=other/lib", nil, cb) end)
  h.eq(API .. "/projects/other%2Flib/issues", sent[2].url)
  h.eq("other/lib#3", issues[1].key)
  stub({ NO_BOARD, json({}) })
  run(function(cb) gitlab.search(PCFG, "group=team/sub", nil, cb) end)
  h.eq(API .. "/groups/team%2Fsub/issues", sent[2].url)
end

T["an error says what GitLab said"] = function()
  stub({ NO_BOARD, { status = 403, body = '{"message":"403 Forbidden"}' } })
  local issues, err = run(function(cb) gitlab.search(PCFG, "", nil, cb) end)
  h.eq(nil, issues)
  h.eq("forbidden (token lacks permission) — 403 Forbidden", err)
  stub({ { status = 400, body = '{"message":{"title":["can\'t be blank"]}}' } })
  local _, cerr = run(function(cb) gitlab.create_issue(PCFG, { project = "group/app", summary = "" }, cb) end)
  h.eq("HTTP 400 — title: can't be blank", cerr)
end

T["get_issue: the issue with its links, uploads as attachments, premium fields"] = function()
  stub({
    BOARD,
    json(raw(12, {
      description = "See\n\n![shot.png](/uploads/0123abcd/shot.png)\n\n[spec.pdf](/uploads/ffee/spec.pdf)",
      weight = 5, due_date = "2026-11-30", assignees = { { id = 7, name = "Anna Nowak", username = "anna" } },
      milestone = { id = 3, title = "v1.2", state = "active", due_date = "2026-12-01" },
      epic = { id = 40, iid = 4, title = "Stability" },
    })),
    json({ raw(20, { issue_link_id = 91, link_type = "is_blocked_by" }), raw(21, { issue_link_id = 92, link_type = "relates_to", state = "closed" }) }),
  })
  local issue, err = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq(nil, err)
  h.eq({ PROJECT .. "/issues/12", PROJECT .. "/issues/12/links" }, { sent[2].url, sent[3].url })
  h.eq({ 5, "2026-11-30", "Anna Nowak" }, { issue.story_points, issue.due_date, issue.assignee.name })
  h.eq({ { id = "0123abcd/shot.png", filename = "shot.png", ref = "/uploads/0123abcd/shot.png", mime = "image/png" },
         { id = "ffee/spec.pdf", filename = "spec.pdf", ref = "/uploads/ffee/spec.pdf", mime = "application/pdf" } }, issue.attachments)
  -- an epic isn't an issue the views open: `external`
  h.eq({ key = "&4", summary = "Stability", external = true, type = { id = "epic", name = "Epic", subtask = false, level = 1 } }, issue.parent)
  h.eq({ "3", "v1.2", "active", "milestone" }, { issue.sprints[1].id, issue.sprints[1].name, issue.sprints[1].state, issue.sprints[1].kind })
  h.eq({ "91", "blocks", "inward", "is blocked by", "#20" },
    { issue.links[1].id, issue.links[1].type, issue.links[1].direction, issue.links[1].label, issue.links[1].issue.key })
  h.eq({ "92", "relates_to", "outward", "relates to" }, { issue.links[2].id, issue.links[2].type, issue.links[2].direction, issue.links[2].label })
  h.eq(true, issue.blocked)
  h.eq({}, issue.lossy)
end

T["a key without a project says so"] = function()
  stub({})
  local pcfg = vim.tbl_extend("force", PCFG, { project = vim.NIL })
  pcfg.project = nil
  local issue, err = run(function(cb) gitlab.get_issue(pcfg, "#12", cb) end)
  h.eq(nil, issue)
  h.truthy(err:find("no project for #12", 1, true), err)
  local _, kerr = run(function(cb) gitlab.get_issue(PCFG, "ABC-12", cb) end)
  h.truthy(kerr:find("is no issue key", 1, true), kerr)
  h.eq(0, #sent)
end

-- an issue's discussions: a comment, what GitLab noted itself, a thread of three
local DISCUSSIONS = {
  { id = "d1", individual_note = true, notes = {
    { id = 1, body = "first", author = { id = 1, name = "Jan" }, created_at = "t1", updated_at = "t1", system = false },
  } },
  { id = "d2", individual_note = true, notes = { { id = 2, body = "mentioned in commit 0123abcd", system = true, created_at = "t2" } } },
  { id = "d3", individual_note = false, notes = {
    { id = 3, body = "second", author = { id = 2, name = "Anna" }, created_at = "t3", updated_at = "t4" },
    { id = 4, body = "an answer", author = { id = 1, name = "Jan" }, created_at = "t5", updated_at = "t5" },
    { id = 5, body = "resolved all threads", system = true, created_at = "t6" },
    { id = 6, body = "and another", author = { id = 2, name = "Anna" }, created_at = "t7", updated_at = "t7" },
  } },
}

T["comments: the notes people wrote, thread by thread; what GitLab noted itself left out"] = function()
  stub({ json(DISCUSSIONS) })
  local comments = run(function(cb) gitlab.get_comments(PCFG, "#12", cb) end)
  h.eq(PROJECT .. "/issues/12/discussions", sent[1].url)
  h.eq({ { "1", "first", nil, "d1", nil }, { "3", "second", "t4", "d3", nil }, { "4", "an answer", nil, "d3", true },
         { "6", "and another", nil, "d3", true } },
    vim.tbl_map(function(c) return { c.id, c.body, c.updated, c.thread, c.reply } end, comments))
  -- the commit a system note names is no hand-over: it isn't among the comments
  h.eq(nil, vim.iter(comments):find(function(c) return c.body:find("0123abcd", 1, true) end))
  h.eq(1, #asides) -- the reactions, asked once for all of them
  h.eq({ "https://gitlab.example/api/graphql", { path = "group/app", iid = "12" } },
    { asides[1].url, vim.json.decode(asides[1].body).variables })
end

T["comments: the reactions on them come in one answer, mine told apart; without it the comments still show"] = function()
  local graphql = json({ data = { project = { issue = { notes = { pageInfo = { hasNextPage = false }, nodes = {
    { id = "gid://gitlab/Note/1", awardEmoji = { nodes = {
      { name = "thumbsup", user = { id = "gid://gitlab/User/1" } }, { name = "tada", user = { id = "gid://gitlab/User/7" } },
      { name = "thumbsup", user = { id = "gid://gitlab/User/7" } },
    } } },
    { id = "gid://gitlab/Note/3", awardEmoji = { nodes = {} } },
    { id = "gid://gitlab/Note/99", awardEmoji = { nodes = { { name = "eyes", user = vim.NIL } } } },
  } } } } } })
  -- me: asked once there is a reaction to tell apart
  stub({ json(DISCUSSIONS), json({ id = 1, name = "Jan Kowalski", username = "jan" }) }, { { "/api/graphql$", graphql } })
  local comments = run(function(cb) gitlab.get_comments(PCFG, "#12", cb) end)
  h.eq(API .. "/user", sent[2].url)
  h.eq({ { name = "thumbsup", count = 2, mine = true }, { name = "tada", count = 1, mine = false } }, comments[1].reactions)
  h.eq(nil, comments[2].reactions)

  -- GraphQL says no (an older instance): the comments as they are, and it isn't asked again
  local refused = { status = 200, body = '{"errors":[{"message":"Field \'awardEmoji\' doesn\'t exist on type \'Note\'"}]}' }
  stub({ json(DISCUSSIONS) }, { { "/api/graphql$", refused } })
  local plain, err = run(function(cb) gitlab.get_comments(PCFG, "#12", cb) end)
  h.eq(nil, err)
  h.eq({ 4, 1 }, { #plain, #asides })
  local again = {}
  http.request = function(opts, cb)
    table.insert(again, opts.url)
    vim.schedule(function() cb({ ok = true, status = 200, body = vim.json.encode(DISCUSSIONS), headers = {} }) end)
  end
  run(function(cb) gitlab.get_comments(PCFG, "#12", cb) end)
  h.eq({ PROJECT .. "/issues/12/discussions" }, again)
  cache.clear("gitlab:")
end

T["reply: a note in the comment's thread"] = function()
  stub({ json({ id = 9, body = "> [!NOTE]\n> sure", author = { id = 1, name = "Jan" }, created_at = "t", updated_at = "t" }) })
  local reply = run(function(cb) gitlab.reply_comment(PCFG, "#12", { id = "3", thread = "d3" }, "> [!INFO]\n> sure", cb) end)
  h.eq({ "POST", PROJECT .. "/issues/12/discussions/d3/notes", { body = "> [!NOTE]\n> sure" } }, { sent[1].method, sent[1].url, body(1) })
  h.eq({ "9", "d3", true }, { reply.id, reply.thread, reply.reply })
  stub({})
  local none, err = run(function(cb) gitlab.reply_comment(PCFG, "#12", { id = "3" }, "x", cb) end)
  h.eq(nil, none)
  h.truthy(err:find("no thread", 1, true), err)
  h.eq(0, #sent)
  h.eq({ true, true, true }, { gitlab.capabilities(PCFG).threads, gitlab.capabilities(PCFG).activity, gitlab.capabilities(PCFG).reactions })
end

T["activity: GitLab's own notes and the label, state and milestone changes, oldest first"] = function()
  local jan = { id = 1, name = "Jan Kowalski", username = "jan" }
  local routes = {
    { "/issues/12/notes$", json({
      { id = 2, body = "changed the description", system = true, author = jan, created_at = "2026-10-16T09:05:00.000Z" },
      { id = 3, body = "a comment", system = false, author = jan, created_at = "2026-10-16T09:06:00.000Z" },
      { id = 5, body = "marked the checklist item\n**tests** as completed", system = true, author = jan, created_at = "2026-10-16T09:30:00.000Z" },
    }) },
    { "/resource_label_events$", json({
      { id = 1, user = jan, created_at = "2026-10-16T09:00:00.000Z", label = { id = 4, name = "bug" }, action = "add" },
      { id = 2, user = jan, created_at = "2026-10-16T09:10:00.000Z", label = { id = 4, name = "bug" }, action = "remove" },
      { id = 3, user = jan, created_at = "2026-10-16T09:11:00.000Z", label = vim.NIL, action = "add" },
    }) },
    { "/resource_state_events$", json({ { id = 7, user = jan, created_at = "2026-10-16T09:20:00.000Z", state = "closed" } }) },
    { "/resource_milestone_events$", { status = 403, body = '{"message":"403 Forbidden"}' } },
  }
  stub({}, routes)
  local activity, err = run(function(cb) gitlab.get_activity(PCFG, "#12", cb) end)
  h.eq(nil, err)
  h.eq({ { "label:1", "added label bug" }, { "note:2", "changed the description" }, { "label:2", "removed label bug" },
         { "state:7", "closed" }, { "note:5", "marked the checklist item **tests** as completed" } },
    vim.tbl_map(function(a) return { a.id, a.text } end, activity))
  h.eq({ "Jan Kowalski", "2026-10-16T09:00:00.000Z", nil }, { activity[1].author.name, activity[1].created, activity[1].order })
  -- nothing answers: that is an error, not an empty history
  local no = { status = 404, body = '{"message":"404 Not found"}' }
  stub({}, { { "/issues/12/notes$", no }, { "/resource_%w+_events$", no } })
  local none, nerr = run(function(cb) gitlab.get_activity(PCFG, "#12", cb) end)
  h.eq(nil, none)
  h.truthy(nerr:find("404", 1, true), nerr)
end

T["react: an emoji is given, mine is taken back; the issue's reactions are read with it"] = function()
  local me = json({ id = 1, name = "Jan Kowalski", username = "jan" })
  local given = json({
    { id = 31, name = "tada", user = { id = 7, name = "Anna" } },
    { id = 32, name = "thumbsup", user = { id = 1, name = "Jan Kowalski" } },
  })
  -- nobody gave it yet (not me, that is): given
  stub({ me, json({ id = 33, name = "tada" }) }, { { "^GET .*/award_emoji$", given } })
  local res = run(function(cb) gitlab.react(PCFG, "#12", nil, "tada", cb) end)
  h.eq({ name = "tada", on = true }, res)
  h.eq({ "POST", PROJECT .. "/issues/12/award_emoji", { name = "tada" } }, { sent[2].method, sent[2].url, body(2) })
  -- mine: taken back, on a comment under the note's own address
  stub({ me, { status = 204, body = "" } }, { { "^GET .*/award_emoji$", given } })
  res = run(function(cb) gitlab.react(PCFG, "#12", "9", "thumbsup", cb) end)
  h.eq({ name = "thumbsup", on = false }, res)
  h.eq(PROJECT .. "/issues/12/notes/9/award_emoji", asides[1].url)
  h.eq({ "DELETE", PROJECT .. "/issues/12/notes/9/award_emoji/32" }, { sent[2].method, sent[2].url })

  -- get_issue: all of them instead of the two the issue counts itself
  stub({ NO_BOARD, json(raw(12, { upvotes = 1, downvotes = 0 })), json({}), me }, { { "^GET .*/award_emoji$", given } })
  local issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ { name = "tada", count = 1, mine = false }, { name = "thumbsup", count = 1, mine = true } }, issue.reactions)
  -- they can't be read: the issue's own counts
  stub({ NO_BOARD, json(raw(12, { upvotes = 2, downvotes = 1 })), json({}) }, { { "^GET .*/award_emoji$", { status = 403, body = "{}" } } })
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ { name = "thumbsup", count = 2, mine = false }, { name = "thumbsdown", count = 1, mine = false } }, issue.reactions)
end

---A merge request as GitLab sends it.
local function merge_request(iid, extra)
  return vim.tbl_extend("force", {
    id = 500 + iid, iid = iid, title = "MR " .. iid, state = "opened", draft = false, description = "",
    source_branch = "12-fix", target_branch = "main",
    web_url = "https://gitlab.example/group/app/-/merge_requests/" .. iid,
    references = { short = "!" .. iid, full = "group/app!" .. iid },
    author = { id = 1, name = "Jan Kowalski", username = "jan" },
  }, extra or {})
end

T["get_issue: the merge requests that name it, the ones that close it marked; unreadable ones don't hide the issue"] = function()
  local merged = merge_request(4, { state = "merged", head_pipeline = { status = "success" } })
  local other = merge_request(2, {
    web_url = "https://gitlab.example/group/lib/-/merge_requests/2", references = { short = "!2", full = "group/lib!2" },
    draft = true, source_branch = "issue-12", target_branch = "develop",
  })
  stub({ NO_BOARD, json(raw(12)), json({}) }, {
    { "^GET .*/issues/12/related_merge_requests$", json({ merge_request(3), merged, other }) },
    { "^GET .*/issues/12/closed_by$", json({ merged }) },
  })
  local issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  local seen = vim.tbl_map(function(m)
    return { m.key, m.state, m.draft, m.branch, m.target, m.pipeline or false, m.closes, m.url }
  end, issue.merge_requests)
  h.eq({
    { "!3", "opened", false, "12-fix", "main", false, false, "https://gitlab.example/group/app/-/merge_requests/3" },
    { "!4", "merged", false, "12-fix", "main", "success", true, "https://gitlab.example/group/app/-/merge_requests/4" },
    { "group/lib!2", "opened", true, "issue-12", "develop", false, false, "https://gitlab.example/group/lib/-/merge_requests/2" },
  }, seen)
  h.eq("Jan Kowalski", issue.merge_requests[1].author.name)

  -- one only GitLab's closing list knows still shows; a refusal leaves the issue readable
  stub({ NO_BOARD, json(raw(12)), json({}) }, {
    { "^GET .*/issues/12/related_merge_requests$", { status = 403, body = "{}" } },
    { "^GET .*/issues/12/closed_by$", json({ merged }) },
  })
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ { "!4", true } }, vim.tbl_map(function(m) return { m.key, m.closes } end, issue.merge_requests))
  stub({ NO_BOARD, json(raw(12)), json({}) }, {
    { "^GET .*/issues/12/related_merge_requests$", { status = 500, body = "{}" } },
    { "^GET .*/issues/12/closed_by$", { status = 500, body = "{}" } },
  })
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ "Issue 12", {} }, { issue.summary, issue.merge_requests })
end

T["merge request: opened for a branch as a draft that names the issue; closing it is a setting"] = function()
  -- the target is the project's default branch, asked once
  stub({ json({ id = 9, default_branch = "main" }), json(merge_request(7, { title = "Draft: Issue 12", draft = true })),
         json(merge_request(8)) })
  local mr = run(function(cb) gitlab.create_merge_request(PCFG, "#12", { source = "12-fix", title = "Issue 12" }, cb) end)
  h.eq({ "GET", PROJECT }, { sent[1].method, sent[1].url })
  h.eq({ "POST", PROJECT .. "/merge_requests" }, { sent[2].method, sent[2].url })
  h.eq({ source_branch = "12-fix", target_branch = "main", title = "Draft: Issue 12", description = "Related to #12" }, body(2))
  h.eq({ "!7", true, false }, { mr.key, mr.draft, mr.closes })

  -- what the config says: no draft, "Closes", another target (no question about the default one)
  local pcfg = vim.tbl_extend("force", vim.deepcopy(PCFG), { merge_request = { draft = false, closes = true, target = "develop" } })
  stub({ json(merge_request(8)) })
  mr = run(function(cb) gitlab.create_merge_request(pcfg, "#12", { source = "12-fix", title = "Draft: by hand" }, cb) end)
  h.eq(1, #sent)
  h.eq({ source_branch = "12-fix", target_branch = "develop", title = "Draft: by hand", description = "Closes #12" }, body(1))
  h.eq(true, mr.closes)
  -- the call's word beats the config's; a title of its own when there is none
  stub({ json(merge_request(9)) })
  run(function(cb) gitlab.create_merge_request(pcfg, "#12", { source = "12-fix", closes = false, draft = true }, cb) end)
  h.eq({ source_branch = "12-fix", target_branch = "develop", title = "Draft: Resolve #12", description = "Related to #12" }, body(1))

  -- the branch's open one, false without
  stub({ json({ merge_request(7) }) })
  mr = run(function(cb) gitlab.branch_merge_request(PCFG, "#12", { branch = "12-fix" }, cb) end)
  h.eq({ PROJECT .. "/merge_requests", "12-fix", "opened" }, { sent[1].url, sent[1].query.source_branch, sent[1].query.state })
  h.eq("!7", mr.key)
  stub({ json({}) })
  h.eq(false, (run(function(cb) gitlab.branch_merge_request(PCFG, "#12", { branch = "12-fix" }, cb) end)))

  -- the branch is in the repository, which needn't be the issue's project: the merge request
  -- goes where the branch is and names the issue in full
  local LIB = API .. "/projects/group%2Flib"
  local repo = { host = "gitlab.example", path = "group/lib" }
  local in_lib = merge_request(2, { web_url = "https://gitlab.example/group/lib/-/merge_requests/2", references = { full = "group/lib!2" } })
  stub({ json({}) })
  run(function(cb) gitlab.branch_merge_request(PCFG, "#12", { branch = "12-fix", repo = repo }, cb) end)
  h.eq(LIB .. "/merge_requests", sent[1].url)
  stub({ json({ default_branch = "trunk" }), json(in_lib) })
  mr = run(function(cb) gitlab.create_merge_request(PCFG, "#12", { source = "12-fix", repo = repo }, cb) end)
  h.eq({ LIB, LIB .. "/merge_requests" }, { sent[1].url, sent[2].url })
  h.eq({ source_branch = "12-fix", target_branch = "trunk", title = "Draft: Resolve #12", description = "Related to group/app#12" }, body(2))
  h.eq("group/lib!2", mr.key)
  -- a repository that isn't this instance's says nothing about the project
  stub({ json({}) })
  run(function(cb) gitlab.branch_merge_request(PCFG, "#12", { branch = "12-fix", repo = { host = "github.com", path = "o/r" } }, cb) end)
  h.eq(PROJECT .. "/merge_requests", sent[1].url)
  -- GitLab's refusal (no such branch) is the error
  stub({ json({ default_branch = "main" }), { status = 400, body = '{"message":["Source branch does not exist"]}' } })
  local none, err = run(function(cb) gitlab.create_merge_request(PCFG, "#12", { source = "nope" }, cb) end)
  h.eq(nil, none)
  h.truthy(err and err:find("Source branch does not exist", 1, true), err)
end

T["link_merge_request: a script's merge request gets the issue's name only when it doesn't name it"] = function()
  local URL = "https://gitlab.example/group/app/-/merge_requests/7"
  local function link(description, url, title)
    stub({ json(merge_request(7, { description = description, title = title })), json(merge_request(7)) })
    return run(function(cb) gitlab.link_merge_request(PCFG, "#12", url or URL, cb) end)
  end
  -- it doesn't: added under what was written
  h.eq({ linked = true, key = "!7" }, link("Does things.\n"))
  h.eq({ "GET", PROJECT .. "/merge_requests/7" }, { sent[1].method, sent[1].url })
  h.eq({ "PUT", PROJECT .. "/merge_requests/7", { description = "Does things.\n\nRelated to #12" } },
    { sent[2].method, sent[2].url, body(2) })
  h.eq({ linked = true, key = "!7" }, link(vim.NIL))
  h.eq({ description = "Related to #12" }, body(2))
  -- another issue's number, another project's #12: not this one
  link("See #123, #1 and group/lib#12")
  h.eq({ description = "See #123, #1 and group/lib#12\n\nRelated to #12" }, body(2))
  -- it does (the description, the title, the full reference, the address): nothing is written
  for _, d in ipairs({ "Closes #12.", "Part of group/app#12", "https://gitlab.example/group/app/-/issues/12", "(#12)" }) do
    h.eq({ linked = false, key = "!7" }, link(d))
    h.eq(1, #sent, d)
  end
  h.eq({ linked = false, key = "!7" }, link("", nil, "Resolve #12"))
  h.eq(1, #sent)
  -- in another project it names the issue in full
  stub({ json(merge_request(2, { web_url = "https://gitlab.example/group/lib/-/merge_requests/2",
                                 references = { full = "group/lib!2" }, description = "x #12" })), json({}) })
  local res = run(function(cb) gitlab.link_merge_request(PCFG, "#12", "https://gitlab.example/group/lib/-/merge_requests/2", cb) end)
  h.eq({ linked = true, key = "group/lib!2" }, res)
  h.eq({ API .. "/projects/group%2Flib/merge_requests/2", { description = "x #12\n\nRelated to group/app#12" } }, { sent[2].url, body(2) })
  -- not this instance's: left alone
  stub({})
  local none, err = run(function(cb) gitlab.link_merge_request(PCFG, "#12", "https://github.com/o/r/pull/7", cb) end)
  h.eq({ nil, 0 }, { none, #sent })
  h.truthy(err:find("not a merge request of this instance", 1, true), err)
end

---The provider's caches empty but for what the instance's GraphQL schema
---offers (see probe_work_items), as if it had been asked: `shape` / `root`.
local function stub_work_items(list, routes, shape, root)
  stub(list, routes)
  cache.set("gitlab:workitems:https://gitlab.example", { graphql = true, shape = shape, root = root }, 60000)
end

---The GraphQL request among `list` (sent / asides) with operation `name`:
---its query and variables.
local function graphql_call(list, name, nth)
  local n = 0
  for _, o in ipairs(list) do
    if o.url:match("/api/graphql$") then
      local b = vim.json.decode(o.body)
      if b.query:match("^%s*%a+%s+([%w_]+)") == name then
        n = n + 1
        if n == (nth or 1) then return b end
      end
    end
  end
end

local function work_item(iid, kind, extra)
  return vim.tbl_extend("force", {
    id = "gid://gitlab/WorkItem/" .. (1000 + iid), iid = tostring(iid), title = kind .. " " .. iid, state = "OPEN",
    webUrl = "https://gitlab.example/group/app/-/work_items/" .. iid, workItemType = { name = kind },
  }, extra or {})
end

T["work items: the instance is asked how they are read, newest wording first; without an answer issues are what REST says"] = function()
  ---`gitlab.prepare` against an instance whose GraphQL schema has these
  ---roots and shapes (nil: no GraphQL there at all); what it then knows,
  ---and the wordings it tried.
  local function probe(has, pcfg)
    stub({})
    local inner, tried = http.request, {}
    http.request = function(opts, cb)
      if not opts.url:match("/api/graphql$") then return inner(opts, cb) end
      local b = vim.json.decode(opts.body)
      local root, shape = b.query:match("__typename (%a+)%(fullPath"), b.query:find("features {", 1, true) and "features" or "widgets"
      table.insert(tried, root .. "/" .. shape)
      h.eq({ "trackerWorkItemProbe", "0" }, { b.query:match("^query ([%w_]+)"), b.variables.iid })
      local res
      if not has then
        res = { ok = false, status = 404, body = "{}", headers = {}, err = http.describe_error(404) }
      elseif has[root] and has[shape] then
        res = { ok = true, status = 200, headers = {}, body = vim.json.encode({ data = { __typename = "Query", [root] = vim.NIL } }) }
      else
        local message = has[root] and ("Field '%s' doesn't exist on type 'WorkItem'"):format(shape)
          or ("Field 'workItem' doesn't exist on type '%s'"):format(root)
        res = { ok = true, status = 200, headers = {}, body = vim.json.encode({ errors = { { message = message } } }) }
      end
      vim.schedule(function() cb(res) end)
    end
    run(function(cb) gitlab.prepare(pcfg or PCFG, cb) end)
    return gitlab._work_items(pcfg or PCFG), tried
  end
  local function type_ids(pcfg)
    return vim.tbl_map(function(t) return t.id end, run(function(cb) gitlab.issue_types(pcfg, "group/app", cb) end))
  end
  local function field_ids(pcfg) return vim.tbl_map(function(d) return d.id end, gitlab.fields(pcfg)) end

  -- today's GitLab: the first wording is taken, one question
  local found, tried = probe({ project = true, namespace = true, features = true, widgets = true })
  h.eq({ { graphql = true, root = "project", shape = "features" }, { "project/features" } }, { found, tried })
  h.eq(true, gitlab.capabilities(PCFG).subtasks)
  h.truthy(vim.tbl_contains(field_ids(PCFG), "parent"), "a task's parent row")
  h.eq({ "issue", "incident", "task" }, type_ids(PCFG))
  -- older ones: widgets; only through the namespace
  found, tried = probe({ project = true, widgets = true })
  h.eq({ { graphql = true, root = "project", shape = "widgets" }, { "project/features", "project/widgets" } }, { found, tried })
  found, tried = probe({ namespace = true, widgets = true })
  h.eq({ graphql = true, root = "namespace", shape = "widgets" }, found)
  h.eq({ "project/features", "project/widgets", "namespace/features", "namespace/widgets" }, tried)
  -- one that has none of it: GraphQL answers (an iteration can be set), no hierarchy
  found, tried = probe({})
  h.eq({ { graphql = true }, 4 }, { found, #tried })
  h.eq(nil, gitlab.capabilities(PCFG).subtasks)
  h.eq({ "issue", "incident" }, type_ids(PCFG))
  h.eq(false, vim.tbl_contains(field_ids(PCFG), "parent"))
  -- no GraphQL at all: nothing known after one try, asked again later
  found, tried = probe(nil)
  h.eq({ {}, 1 }, { found, #tried })
  -- work_items = false: never asked
  local off = vim.tbl_extend("force", vim.deepcopy(PCFG), { work_items = false })
  found, tried = probe({ project = true, features = true }, off)
  h.eq({ {}, 0 }, { found, #tried })
  h.eq(nil, gitlab.capabilities(off).subtasks)
  -- with the licence an iteration is set through GraphQL: sprints can be moved between
  local premium = vim.tbl_extend("force", vim.deepcopy(PCFG), { tier = "premium" })
  h.eq(nil, gitlab.capabilities(premium).sprint_move)
  probe({ project = true, features = true }, premium)
  h.eq({ true, nil }, { gitlab.capabilities(premium).sprint_move, gitlab.capabilities(premium).sprint_manage })
  local by_id = {}
  for _, d in ipairs(gitlab.fields(premium)) do by_id[d.id] = d end
  h.eq({ false, false, true }, { by_id.iteration.readonly, by_id.health.readonly, by_id.epic.readonly })
end

T["get_issue: what it is under and the tasks under it, in either shape of the schema"] = function()
  local parent, done = work_item(7, "Issue"), work_item(15, "Task", { state = "CLOSED" })
  local tree = { parent = parent, children = { nodes = { work_item(14, "Task"), done } } }
  -- today's wording (as gitlab.com answers it): features, among the project's work items
  local answer = json({ data = { project = { workItems = { nodes = { { id = "gid://gitlab/WorkItem/1012", features = { hierarchy = tree } } } } } } })
  stub_work_items({ NO_BOARD, json(raw(12)), json({}) }, { { "/api/graphql#trackerWorkItemHierarchy$", answer } }, "features", "project")
  local issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  local q = graphql_call(asides, "trackerWorkItemHierarchy")
  h.eq({ path = "group/app", iid = "12" }, q.variables)
  h.eq("query trackerWorkItemHierarchy($path: ID!, $iid: String!) { project(fullPath: $path) { workItems(iid: $iid) { nodes { "
    .. "id features { hierarchy { parent { id iid title state webUrl workItemType { name } } "
    .. "children(first: 100) { nodes { id iid title state webUrl workItemType { name } } } } } } } } }", q.query)
  h.eq({ "#7", "Issue 7", "Open", "issue", false }, { issue.parent.key, issue.parent.summary, issue.parent.status.name, issue.parent.type.id, issue.parent.type.subtask })
  h.eq({ { "#14", "Task 14", "Open", true, "https://gitlab.example/group/app/-/work_items/14" },
         { "#15", "Task 15", "Closed", true, "https://gitlab.example/group/app/-/work_items/15" } },
    vim.tbl_map(function(s) return { s.key, s.summary, s.status.name, s.type.subtask, s.url } end, issue.subtasks))

  -- an older wording: widgets, through the namespace; under an epic of the group (no issue to open: its page)
  local epic = work_item(3, "Epic", { webUrl = "https://gitlab.example/groups/group/-/epics/3" })
  answer = json({ data = { namespace = { workItem = { id = "gid://gitlab/WorkItem/1012", widgets = {
    { type = "ASSIGNEES" }, { type = "HIERARCHY", parent = epic, children = { nodes = {} } },
  } } } } })
  stub_work_items({ NO_BOARD, json(raw(12, { epic = { id = 9, iid = 3, title = "Epic 3", url = "/groups/group/-/epics/3" } })), json({}) },
    { { "/api/graphql#trackerWorkItemHierarchy$", answer } }, "widgets", "namespace")
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  q = graphql_call(asides, "trackerWorkItemHierarchy")
  h.truthy(q.query:find("namespace(fullPath: $path) { workItem(iid: $iid) { id widgets { type ... on WorkItemWidgetHierarchy { parent {", 1, true), q.query)
  h.eq({ "&3", "Epic 3", true, "https://gitlab.example/groups/group/-/epics/3", 1, {} },
    { issue.parent.key, issue.parent.summary, issue.parent.external, issue.parent.url, issue.parent.type.level, issue.subtasks })
  -- without the hierarchy REST's epic still has its page
  stub({ NO_BOARD, json(raw(12, { epic = { id = 9, iid = 3, title = "Epic 3", url = "/groups/group/-/epics/3" } })), json({}) })
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ "&3", true, "https://gitlab.example/groups/group/-/epics/3" }, { issue.parent.key, issue.parent.external, issue.parent.url })
  h.eq(nil, graphql_call(asides, "trackerWorkItemHierarchy"), "not asked where the schema has no work items")

  -- GraphQL fails: the issue shows as REST has it, and isn't asked again for a while
  stub_work_items({ NO_BOARD, json(raw(12)), json({}) },
    { { "/api/graphql#trackerWorkItemHierarchy$", json({ errors = { { message = "Field 'features' doesn't exist" } } }) } }, "features", "namespace")
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ "Issue 12", nil, {} }, { issue.summary, issue.parent, issue.subtasks })
  sent, asides = {}, {}
  http.request = function(opts, cb)
    table.insert(opts.url:match("/api/graphql$") and asides or sent, opts)
    vim.schedule(function() cb({ ok = true, status = 200, body = opts.url:match("/issues/12$") and vim.json.encode(raw(12)) or "[]", headers = {} }) end)
  end
  issue = run(function(cb) gitlab.get_issue(PCFG, "#12", cb) end)
  h.eq({ "Issue 12", 0 }, { issue.summary, #asides })
end

T["a task is created like an issue and put under its parent; the parent is changed and taken away"] = function()
  local function found(n) return json({ data = { namespace = { workItem = { id = "gid://gitlab/WorkItem/" .. n } } } }) end
  local updated = json({ data = { workItemUpdate = { workItem = { id = "gid://gitlab/WorkItem/1040" }, errors = {} } } })
  -- create: REST makes the task, GraphQL finds the two and ties them
  stub_work_items({ json(raw(40, { issue_type = "task" })), found(1012), found(1040), updated }, nil, "features", "namespace")
  local res, err = run(function(cb)
    gitlab.create_issue(PCFG, { project = "group/app", summary = "Write the test", description = "How", parent = "#12" }, cb)
  end)
  h.eq(nil, err)
  h.eq({ "POST", PROJECT .. "/issues", { title = "Write the test", description = "How", issue_type = "task" } },
    { sent[1].method, sent[1].url, body(1) })
  h.eq({ { path = "group/app", iid = "40" }, { path = "group/app", iid = "12" } },
    { graphql_call(sent, "trackerWorkItemId", 2).variables, graphql_call(sent, "trackerWorkItemId", 1).variables })
  h.eq({ input = { id = "gid://gitlab/WorkItem/1040", hierarchyWidget = { parentId = "gid://gitlab/WorkItem/1012" } } },
    graphql_call(sent, "trackerWorkItemUpdate").variables)
  h.eq({ "#40", "1040" }, { res.key, res.id })

  -- GitLab refuses the tie (an issue can't go under a task): the task exists, and that is said
  local refused = json({ data = { workItemUpdate = { workItem = vim.NIL, errors = { "#12 cannot be added: it's not allowed to add this type of parent item" } } } })
  stub_work_items({ json(raw(41, { issue_type = "task" })), found(1040), found(1041), refused }, nil, "features", "namespace")
  res, err = run(function(cb) gitlab.create_issue(PCFG, { project = "group/app", summary = "x", parent = "#12" }, cb) end)
  h.eq(nil, res)
  h.truthy(err:find("#41 was created, but not put under #12", 1, true) and err:find("not allowed to add this type", 1, true), err)
  -- no work items here: said before anything is created
  stub({})
  res, err = run(function(cb) gitlab.create_issue(PCFG, { project = "group/app", summary = "x", parent = "#12" }, cb) end)
  h.eq({ nil, 0 }, { res, #sent })
  h.truthy(err:find("needs GitLab's GraphQL API", 1, true), err)

  -- another parent, in the older schema's words
  local in_project = json({ data = { project = { workItems = { nodes = { { id = "gid://gitlab/WorkItem/1013" } } } } } })
  stub_work_items({ in_project, json({ data = { project = { workItems = { nodes = { { id = "gid://gitlab/WorkItem/1040" } } } } } }), updated },
    nil, "widgets", "project")
  h.eq(true, (run(function(cb) gitlab.update_issue(PCFG, "#40", { parent = "#13" }, cb) end)))
  h.truthy(graphql_call(sent, "trackerWorkItemId").query:find("project(fullPath: $path) { workItems(iid: $iid) { nodes { id } } }", 1, true))
  h.eq({ input = { id = "gid://gitlab/WorkItem/1040", hierarchyWidget = { parentId = "gid://gitlab/WorkItem/1013" } } },
    graphql_call(sent, "trackerWorkItemUpdate").variables)
  h.eq(3, #sent, "nothing for REST to change")
  -- none: null, next to a field REST writes
  stub_work_items({ json(raw(40)), found(1040), updated }, nil, "features", "namespace")
  h.eq(true, (run(function(cb) gitlab.update_issue(PCFG, "#40", { parent = false, summary = "On its own" }, cb) end)))
  h.eq({ "PUT", { title = "On its own" } }, { sent[1].method, body(1) })
  h.truthy(sent[3].body:find('"parentId":null', 1, true), sent[3].body)
  -- the parent isn't found: nothing is changed
  stub_work_items({ json({ data = { namespace = { workItem = vim.NIL } } }) }, nil, "features", "namespace")
  res, err = run(function(cb) gitlab.update_issue(PCFG, "#40", { parent = "#999" }, cb) end)
  h.eq({ nil, 1 }, { res, #sent })
  h.truthy(err:find("#999 isn't a work item", 1, true), err)
end

T["with the licence: the iteration and the health status are set through GraphQL; sprints are iterations to move between"] = function()
  local premium = vim.tbl_extend("force", vim.deepcopy(PCFG), { tier = "premium" })
  local set = json({ data = { issueSetIteration = { issue = { iid = "12" }, errors = {} } } })
  stub_work_items({ set }, nil, "features", "namespace")
  h.eq(true, (run(function(cb) gitlab.update_issue(premium, "#12", { iteration = "31" }, cb) end)))
  h.eq({ input = { projectPath = "group/app", iid = "12", iterationId = "gid://gitlab/Iteration/31" } },
    graphql_call(sent, "trackerIssueSetIteration").variables)
  stub_work_items({ set }, nil, "features", "namespace")
  run(function(cb) gitlab.update_issue(premium, "#12", { iteration = false }, cb) end)
  h.truthy(sent[1].body:find('"iterationId":null', 1, true), sent[1].body)
  -- what GitLab refuses is the error
  stub_work_items({ json({ data = { issueSetIteration = { issue = vim.NIL, errors = { "Iteration not found" } } } }) }, nil, "features", "namespace")
  local ok, err = run(function(cb) gitlab.update_issue(premium, "#12", { iteration = "99" }, cb) end)
  h.eq({ nil, "gitlab: Iteration not found" }, { ok, err })

  -- the sprint views move issues the same way
  h.eq(true, gitlab.capabilities(premium).sprints)
  stub_work_items({ set, set }, nil, "features", "namespace")
  h.eq(true, (run(function(cb) gitlab.move_to_sprint(premium, "31", { "#12", "#13" }, cb) end)))
  h.eq({ "12", "13" }, { graphql_call(sent, "trackerIssueSetIteration", 1).variables.input.iid,
                          graphql_call(sent, "trackerIssueSetIteration", 2).variables.input.iid })
  stub_work_items({ set }, nil, "features", "namespace")
  run(function(cb) gitlab.move_to_backlog(premium, { "#12" }, cb) end)
  h.truthy(sent[1].body:find('"iterationId":null', 1, true), sent[1].body)

  -- health: the work item's own widget
  local found = json({ data = { namespace = { workItem = { id = "gid://gitlab/WorkItem/1012" } } } })
  local updated = json({ data = { workItemUpdate = { workItem = { id = "gid://gitlab/WorkItem/1012" }, errors = {} } } })
  stub_work_items({ found, updated }, nil, "features", "namespace")
  h.eq(true, (run(function(cb) gitlab.update_issue(premium, "#12", { health = "needs_attention" }, cb) end)))
  h.eq({ input = { id = "gid://gitlab/WorkItem/1012", healthStatusWidget = { healthStatus = "needsAttention" } } },
    graphql_call(sent, "trackerWorkItemUpdate").variables)
  stub_work_items({ found, updated }, nil, "features", "namespace")
  run(function(cb) gitlab.update_issue(premium, "#12", { health = false }, cb) end)
  h.truthy(sent[2].body:find('"healthStatus":null', 1, true), sent[2].body)

  -- what they are picked from
  stub({ json({
    { id = 32, iid = 2, sequence = 2, title = vim.NIL, state = 1, start_date = "2026-12-21", due_date = "2027-01-03" },
    { id = 31, iid = 1, sequence = 1, title = "Sprint 1", state = 2, start_date = "2026-12-07", due_date = "2026-12-20" },
  }) })
  local its = run(function(cb) gitlab.field_options(premium, "#12", "iteration", cb) end)
  h.eq({ PROJECT .. "/iterations", "opened" }, { sent[1].url, sent[1].query.state })
  h.eq({ "31", "32" }, vim.tbl_map(function(o) return o.id end, its))
  h.eq("Sprint 1", its[1].name)
  stub({})
  h.eq({ { id = "on_track", name = "On track" }, { id = "needs_attention", name = "Needs attention" }, { id = "at_risk", name = "At risk" } },
    run(function(cb) gitlab.field_options(premium, "#12", "health", cb) end))
end

T["move: the issue goes to another project and comes back under its key there"] = function()
  stub({ json({ id = 77, path_with_namespace = "group/other" }),
         json(raw(3, { id = 2003, project_id = 77, web_url = "https://gitlab.example/group/other/-/issues/3",
                       references = { short = "#3", full = "group/other#3" } })) })
  local issue, err = run(function(cb) gitlab.move_issue(PCFG, "#12", " group/other/ ", cb) end)
  h.eq(nil, err)
  h.eq({ "GET", API .. "/projects/group%2Fother" }, { sent[1].method, sent[1].url })
  h.eq({ "POST", PROJECT .. "/issues/12/move", { to_project_id = 77 } }, { sent[2].method, sent[2].url, body(2) })
  h.eq({ "group/other#3", "group/other" }, { issue.key, issue.project })
  h.eq(true, gitlab.capabilities(PCFG).move)
  -- where it is already, a project that isn't there, a refusal
  stub({})
  issue, err = run(function(cb) gitlab.move_issue(PCFG, "#12", "group/app", cb) end)
  h.eq({ nil, 0 }, { issue, #sent })
  h.truthy(err:find("is in group/app already", 1, true), err)
  stub({ { status = 404, body = '{"message":"404 Project Not Found"}' } })
  issue, err = run(function(cb) gitlab.move_issue(PCFG, "#12", "group/nope", cb) end)
  h.eq({ nil, 1 }, { issue, #sent })
  h.truthy(err:find("404", 1, true), err)
  stub({ json({ id = 77 }), { status = 400, body = '{"message":"Cannot move issue due to insufficient permissions!"}' } })
  issue, err = run(function(cb) gitlab.move_issue(PCFG, "#12", "group/other", cb) end)
  h.eq(nil, issue)
  h.truthy(err:find("insufficient permissions", 1, true), err)
end

T["add / edit / delete comment; callouts become GitLab alerts"] = function()
  stub({ json({ id = 9, body = "x", created_at = "t", updated_at = "t" }) })
  run(function(cb) gitlab.add_comment(PCFG, "#12", "> [!INFO]\n> done\n\n> [!WARNING]\n> careful", cb) end)
  h.eq({ "POST", PROJECT .. "/issues/12/notes" }, { sent[1].method, sent[1].url })
  h.eq("> [!NOTE]\n> done\n\n> [!WARNING]\n> careful", body(1).body)
  stub({ json({ id = 9, body = "y" }) })
  run(function(cb) gitlab.edit_comment(PCFG, "other/lib#3", "9", "> [!SUCCESS]\n> ok", cb) end)
  h.eq({ "PUT", API .. "/projects/other%2Flib/issues/3/notes/9" }, { sent[1].method, sent[1].url })
  h.eq("> [!TIP]\n> ok", body(1).body)
  stub({ { status = 204, body = "" } })
  h.eq(true, (run(function(cb) gitlab.delete_comment(PCFG, "#12", "9", cb) end)))
  h.eq({ "DELETE", PROJECT .. "/issues/12/notes/9" }, { sent[1].method, sent[1].url })
end

T["an (upload:…) line is uploaded to the project and becomes GitLab's link"] = function()
  local path = vim.fs.normalize(vim.fn.tempname()) .. ".png"
  vim.fn.writefile({ "x" }, path)
  stub({
    json({ id = 5, alt = "shot", url = "/uploads/66dbcd21/shot.png", markdown = "![shot](/uploads/66dbcd21/shot.png)" }),
    json({ id = 9, body = "x" }),
  })
  run(function(cb) gitlab.add_comment(PCFG, "#12", "Look:\n\n> ![shot.png](upload:" .. path .. ")\n\nbye", cb) end)
  h.eq({ "POST", PROJECT .. "/uploads" }, { sent[1].method, sent[1].url })
  h.eq({ { "file", '@"' .. path .. '"' } }, sent[1].form)
  h.eq("Look:\n\n> ![shot](/uploads/66dbcd21/shot.png)\n\nbye", body(2).body)
  -- mid-text: refused before anything is sent
  stub({})
  local _, err = run(function(cb) gitlab.add_comment(PCFG, "#12", "see ![a](upload:" .. path .. ") here", cb) end)
  h.truthy(err:find("must be on a line of its own", 1, true), err)
  h.eq(0, #sent)
  os.remove(path)
end

T["upload: the files, then a comment that ties them to the issue"] = function()
  local path = vim.fs.normalize(vim.fn.tempname()) .. ".txt"
  vim.fn.writefile({ "x" }, path)
  stub({ json({ alt = "notes", url = "/uploads/aa11/notes.txt", markdown = "[notes.txt](/uploads/aa11/notes.txt)" }), json({ id = 1 }) })
  local atts = run(function(cb) gitlab.upload_attachments(PCFG, "#12", { path }, cb) end)
  h.eq({ PROJECT .. "/uploads", PROJECT .. "/issues/12/notes" }, { sent[1].url, sent[2].url })
  h.eq("[notes.txt](/uploads/aa11/notes.txt)", body(2).body)
  h.eq({ { id = "aa11/notes.txt", filename = "notes.txt", ref = "/uploads/aa11/notes.txt", mime = "text/plain" } }, atts)
  os.remove(path)
end

T["transitions: Open, the board's lists, Closed — minus where the issue is"] = function()
  stub({ BOARD, json(raw(12, { labels = { "Doing", "bug" } })) })
  local list = run(function(cb) gitlab.get_transitions(PCFG, "#12", cb) end)
  h.eq({ { "open", "Open" }, { "label:Review", "Review" }, { "closed", "Close" } },
    vim.tbl_map(function(t) return { t.id, t.name } end, list))
  h.eq("done", list[3].to.category)
  stub({ NO_BOARD, json(raw(12, { state = "closed" })) })
  list = run(function(cb) gitlab.get_transitions(PCFG, "#12", cb) end)
  h.eq({ { "open", "Reopen" } }, vim.tbl_map(function(t) return { t.id, t.name } end, list))
end

T["transition: a list swaps the list label, closing and reopening set the state"] = function()
  stub({ BOARD, json(raw(12, { labels = { "Doing", "bug" } })), json(raw(12)) })
  run(function(cb) gitlab.transition(PCFG, "#12", "label:Review", cb) end)
  h.eq({ "PUT", PROJECT .. "/issues/12" }, { sent[3].method, sent[3].url })
  h.eq({ add_labels = "Review", remove_labels = "Doing" }, body(3))

  stub({ BOARD, json(raw(12, { labels = { "Doing" } })), json(raw(12)) })
  run(function(cb) gitlab.transition(PCFG, "#12", "closed", cb) end)
  h.eq({ state_event = "close" }, body(3))

  stub({ BOARD, json(raw(12, { state = "closed", labels = { "Review" } })), json(raw(12)) })
  run(function(cb) gitlab.transition(PCFG, "#12", "open", cb) end)
  h.eq({ state_event = "reopen", remove_labels = "Review" }, body(3))

  stub({ BOARD, json(raw(12, { state = "closed" })), json(raw(12)) })
  run(function(cb) gitlab.transition(PCFG, "#12", "label:Doing", cb) end)
  h.eq({ state_event = "reopen", add_labels = "Doing" }, body(3))
end

T["assign, unassign and the people to pick from"] = function()
  stub({ json(raw(12)) })
  run(function(cb) gitlab.assign(PCFG, "#12", "7", cb) end)
  h.eq({ assignee_ids = { 7 } }, body(1))
  stub({ json(raw(12)) })
  run(function(cb) gitlab.assign(PCFG, "#12", nil, cb) end)
  h.eq({ assignee_ids = { 0 } }, body(1))
  stub({ json({
    { id = 2, name = "Zofia", username = "zofia", state = "active" },
    { id = 3, name = "Blocked", username = "b", state = "blocked" },
    { id = 1, name = "anna", username = "anna", state = "active" },
  }) })
  local users = run(function(cb) gitlab.assignable_users(PCFG, "#12", "an", cb) end)
  h.eq(PROJECT .. "/members/all", sent[1].url)
  h.eq("an", sent[1].query.query)
  h.eq({ "anna", "Zofia" }, vim.tbl_map(function(u) return u.name end, users))
  h.eq("@anna", gitlab.mention(PCFG, users[1]))
end

T["update: fields under GitLab's names; false clears"] = function()
  stub({ json(raw(12)) })
  run(function(cb)
    gitlab.update_issue(PCFG, "#12", { summary = "New", labels = { "a", "b" }, story_points = 3, due_date = "2026-12-01", description = "> [!ERROR]\n> x" }, cb)
  end)
  h.eq({ title = "New", labels = "a,b", weight = 3, due_date = "2026-12-01", description = "> [!CAUTION]\n> x" }, body(1))
  stub({ json(raw(12)) })
  run(function(cb) gitlab.update_issue(PCFG, "#12", { story_points = false, due_date = false }, cb) end)
  h.eq({ weight = vim.NIL, due_date = "" }, body(1))
end

T["priority is a label out of priority_labels"] = function()
  local pcfg = vim.tbl_extend("force", PCFG, { priority_labels = { "prio::high", "prio::mid", "prio::low" } })
  h.eq(true, gitlab.capabilities(pcfg).priority)
  h.eq(nil, gitlab.capabilities(PCFG).priority)
  -- `level`: where each sits on the 1..5 scale the priority icons are drawn on
  h.eq({ { id = "1", name = "prio::high", level = 1 }, { id = "2", name = "prio::mid", level = 3 },
         { id = "3", name = "prio::low", level = 5 } },
    (run(function(cb) gitlab.priorities(pcfg, cb) end)))
  local issue = mapper.issue(raw(1, { labels = { "bug", "prio::mid" } }), pcfg, {})
  h.eq({ "prio::mid", "2", 3 }, { issue.priority, issue.priority_id, issue.priority_level })
  h.eq({ 1, 2, 4, 5 }, vim.tbl_map(function(n) return mapper.priority_level({ priority_labels = { "a", "b", "c", "d" } }, n) end, { 1, 2, 3, 4 }))
  stub({ json(raw(1)) })
  run(function(cb) gitlab.update_issue(pcfg, "#1", { priority_id = "1" }, cb) end)
  h.eq({ add_labels = "prio::high", remove_labels = "prio::mid,prio::low" }, body(1))
end

T["create, delete and a clone related to its original"] = function()
  stub({ json(raw(13, { title = "New one" })) })
  local created = run(function(cb)
    gitlab.create_issue(PCFG, { project = "group/app", type_id = "incident", summary = "New one", description = "d" }, cb)
  end)
  h.eq({ "POST", PROJECT .. "/issues" }, { sent[1].method, sent[1].url })
  h.eq({ title = "New one", description = "d", issue_type = "incident" }, body(1))
  h.eq({ id = "1013", key = "#13", url = "https://gitlab.example/group/app/-/issues/13" }, created)

  stub({ { status = 204, body = "" } })
  h.eq(true, (run(function(cb) gitlab.delete_issue(PCFG, "#13", false, cb) end)))
  h.eq({ "DELETE", PROJECT .. "/issues/13" }, { sent[1].method, sent[1].url })

  stub({
    json(raw(12, { labels = { "bug" }, weight = 2, assignees = { { id = 7, name = "Anna" } }, milestone = { id = 3, title = "v1" } })),
    json(raw(14)), json({}),
  })
  local res = run(function(cb) gitlab.clone_issue(PCFG, "#12", { summary = "CLONE - Issue 12", link = true }, cb) end)
  h.eq({ title = "CLONE - Issue 12", description = "Text", labels = "bug", assignee_ids = { 7 }, milestone_id = 3, weight = 2 }, body(2))
  h.eq({ PROJECT .. "/issues/14/links", { target_project_id = "group/app", target_issue_iid = 12, link_type = "relates_to" } }, { sent[3].url, body(3) })
  h.eq({ "#14", {}, {}, {} }, { res.key, res.subtasks, res.dropped, res.failed })
end

T["links: relates_to always, blocks with the licence; removed under the issue"] = function()
  h.eq({ "relates_to" }, vim.tbl_map(function(t) return t.name end, (run(function(cb) gitlab.link_types(PCFG, cb) end))))
  local premium = vim.tbl_extend("force", PCFG, { tier = "premium" })
  h.eq({ "relates_to", "blocks" }, vim.tbl_map(function(t) return t.name end, (run(function(cb) gitlab.link_types(premium, cb) end))))
  stub({ json({}) })
  run(function(cb) gitlab.add_link(premium, "#12", { type = "blocks", direction = "inward", key = "other/lib#3" }, cb) end)
  h.eq({ "POST", PROJECT .. "/issues/12/links" }, { sent[1].method, sent[1].url })
  h.eq({ target_project_id = "other/lib", target_issue_iid = 3, link_type = "is_blocked_by" }, body(1))
  stub({ json({}) })
  run(function(cb) gitlab.delete_link(PCFG, "#12", "91", cb) end)
  h.eq({ "DELETE", PROJECT .. "/issues/12/links/91" }, { sent[1].method, sent[1].url })
end

T["board: its lists are the columns; issues in its order, open then the latest closed"] = function()
  stub({ BOARD })
  local columns, _, meta = run(function(cb) gitlab.board_columns(PCFG, "default", cb) end)
  h.eq({ { name = "Open", statuses = { "open" } }, { name = "Doing", statuses = { "label:Doing" } },
         { name = "Review", statuses = { "label:Review" } }, { name = "Closed", statuses = { "closed" } } }, columns)
  h.eq("Development", meta.name)

  stub({ BOARD, json({ raw(1, { labels = { "Doing" } }) }), json({ raw(2, { state = "closed" }) }) })
  local issues = run(function(cb) gitlab.board_issues(vim.tbl_extend("force", PCFG, { sprints = false }), "default", nil, cb) end)
  h.eq({ state = "opened", order_by = "relative_position", sort = "asc", page = 1, per_page = 100 }, sent[2].query)
  h.eq({ state = "closed", order_by = "updated_at", sort = "desc", page = 1, per_page = 50 }, sent[3].query)
  h.eq({ { "#1", "label:Doing" }, { "#2", "closed" } }, vim.tbl_map(function(i) return { i.key, i.status.id } end, issues))

  stub({ json({ id = 8, name = "Ops", hide_backlog_list = true, hide_closed_list = true, lists = {} }) })
  columns = run(function(cb) gitlab.board_columns(PCFG, "8", cb) end)
  h.eq(PROJECT .. "/boards/8", sent[1].url)
  h.eq({}, columns)
end

T["sprints are milestones on Free: listed, created, closed, issues moved"] = function()
  local today = os.date("%Y-%m-%d")
  stub({ json({
    { id = 3, title = "v1.2", state = "active", start_date = "2020-01-01", due_date = "2020-02-01" },
    { id = 2, title = "v1.1", state = "closed", start_date = "2019-01-01" },
    { id = 4, title = "v2", state = "active", start_date = "2999-01-01" },
  }) })
  local sprints = run(function(cb) gitlab.sprints(PCFG, "default", cb) end)
  h.eq(PROJECT .. "/milestones", sent[1].url)
  h.eq({ { "2", "v1.1", "closed" }, { "3", "v1.2", "active" }, { "4", "v2", "future" } },
    vim.tbl_map(function(s) return { s.id, s.name, s.state } end, sprints))
  h.truthy(today > "2020-01-01")

  stub({ json({ id = 5, title = "v3", state = "active" }) })
  run(function(cb) gitlab.create_sprint(PCFG, "default", { name = "v3", goal = "ship", start_date = "2026-11-02T09:00:00.000Z", end_date = "2026-11-16T09:00:00.000Z" }, cb) end)
  h.eq({ title = "v3", description = "ship", start_date = "2026-11-02", due_date = "2026-11-16" }, body(1))

  stub({ json({ id = 5, title = "v3", state = "closed" }) })
  local closed = run(function(cb) gitlab.update_sprint(PCFG, "5", { state = "closed" }, cb) end)
  h.eq({ "PUT", PROJECT .. "/milestones/5", { state_event = "close" } }, { sent[1].method, sent[1].url, body(1) })
  h.eq("closed", closed.state)

  stub({ json(raw(1)), json(raw(2)) })
  run(function(cb) gitlab.move_to_sprint(PCFG, "5", { "#1", "#2" }, cb) end)
  h.eq({ { milestone_id = 5 }, { milestone_id = 5 } }, { body(1), body(2) })
  stub({ json(raw(1)) })
  run(function(cb) gitlab.move_to_backlog(PCFG, { "#1" }, cb) end)
  h.eq({ milestone_id = 0 }, body(1))
end

T["rank: reorder names the neighbour that ends up before / after"] = function()
  -- #1 and #2 right after #9: #9 before #1, then #1 before #2
  stub({ json(raw(9)), json({}), json(raw(1)), json({}) })
  run(function(cb) gitlab.rank(PCFG, { "#1", "#2" }, { after = "#9" }, cb) end)
  h.eq({ "PUT", PROJECT .. "/issues/1/reorder", { move_before_id = 1009 } }, { sent[2].method, sent[2].url, body(2) })
  h.eq({ PROJECT .. "/issues/2/reorder", { move_before_id = 1001 } }, { sent[4].url, body(4) })
  -- #1 right before #9: #9 after #1
  stub({ json(raw(9)), json({}) })
  run(function(cb) gitlab.rank(PCFG, { "#1" }, { before = "#9" }, cb) end)
  h.eq({ move_after_id = 1009 }, body(2))
end

T["capabilities follow the licence; the probe reads it off an issue"] = function()
  local free = gitlab.capabilities(PCFG)
  h.eq({ nil, true, true, true, true }, { free.story_points, free.sprints, free.sprint_move, free.sprint_manage, free.boards })
  local premium = gitlab.capabilities(vim.tbl_extend("force", PCFG, { tier = "premium" }))
  -- iterations: shown and filtered, but REST can't move an issue between them
  h.eq({ true, true, nil, nil }, { premium.story_points, premium.sprints, premium.sprint_move, premium.sprint_manage })
  local milestones = gitlab.capabilities(vim.tbl_extend("force", PCFG, { tier = "premium", sprints = "milestone" }))
  h.eq({ true, true }, { milestones.sprint_move, milestones.sprint_manage })
  h.eq(nil, gitlab.capabilities(vim.tbl_extend("force", PCFG, { sprints = false })).sprints)
  h.eq(nil, gitlab.capabilities(PCFG).archive)

  local auto = vim.tbl_extend("force", PCFG, { tier = "auto" })
  stub({ { status = 200, body = '[{"id":1,"iid":1,"weight":null}]' } })
  h.eq(nil, gitlab.capabilities(auto).story_points) -- before the probe: Free
  run(function(cb) gitlab.prepare(auto, cb) end)
  h.eq({ per_page = 1, state = "all" }, sent[1].query)
  h.eq(true, gitlab.capabilities(auto).story_points)
  -- no weight in an issue: Free; nothing asked twice
  stub({ { status = 200, body = '[{"id":1,"iid":1}]' } })
  run(function(cb) gitlab.prepare(auto, cb) end)
  run(function(cb) gitlab.prepare(auto, cb) end)
  h.eq(1, #sent)
  h.eq(nil, gitlab.capabilities(auto).story_points)
  -- a project without issues: only Premium has iterations
  stub({ json({}), json({}) })
  run(function(cb) gitlab.prepare(auto, cb) end)
  h.eq(PROJECT .. "/iterations", sent[2].url)
  h.eq(true, gitlab.capabilities(auto).story_points)
  cache.clear("gitlab:")
end

T["detect: the remote's host is the instance's, its path the project"] = function()
  h.eq({ project = "group/sub/app" }, gitlab.detect(PCFG, { root = "/r", host = "gitlab.example", path = "group/sub/app" }))
  h.eq(nil, gitlab.detect(PCFG, { root = "/r", host = "github.com", path = "owner/repo" }))
  h.eq(nil, gitlab.detect(PCFG, { root = "/r" }))
  h.eq({ project = "g/p" }, gitlab.detect(vim.tbl_extend("force", PCFG, { hosts = { "Git-Corp" } }), { root = "/r", host = "git-corp", path = "g/p" }))
  h.eq({ project = "g/p" }, gitlab.detect(vim.tbl_extend("force", PCFG, { base_url = "https://host.example/gitlab" }),
    { root = "/r", host = "host.example", path = "gitlab/g/p" }))
end

T["update: labels by what is added and removed, next to the priority's; several assignees"] = function()
  local pcfg = vim.tbl_extend("force", PCFG, { priority_labels = { "prio::high", "prio::low" } })
  local function update(fields)
    return run(function(cb) gitlab.update_issue(pcfg, "#12", fields, cb) end)
  end
  -- a label with a space in it stays one label; the priority's labels join the same two lists
  stub({ json(raw(12)) })
  update({ labels_add = { "Needs review" }, labels_remove = { "bug" }, priority_id = "1" })
  h.eq({ add_labels = "Needs review,prio::high", remove_labels = "bug,prio::low" }, body(1))
  stub({ json(raw(12)) })
  update({ labels_add = {}, labels_remove = { "bug" } })
  h.eq({ remove_labels = "bug" }, body(1))
  stub({ json(raw(12)) })
  update({ assignees = { "7", "9" } })
  h.eq({ assignee_ids = { 7, 9 } }, body(1))
  stub({ json(raw(12)) })
  update({ assignees = {} })
  h.eq({ assignee_ids = { 0 } }, body(1))
end

T["update: the sidebar's fields; notifications and time tracking have endpoints of their own"] = function()
  local ISSUE = PROJECT .. "/issues/12"
  local function update(fields)
    return run(function(cb) gitlab.update_issue(PCFG, "#12", fields, cb) end)
  end
  local function calls() return vim.tbl_map(function(s) return { s.method, s.url, s.query } end, sent) end
  stub({ json(raw(12)) })
  update({ milestone = "3", confidential = true, locked = false, type_id = "incident", start_date = "2026-12-01" })
  h.eq({ milestone_id = 3, confidential = true, discussion_locked = false, issue_type = "incident", start_date = "2026-12-01" }, body(1))
  stub({ json(raw(12)) })
  update({ milestone = false, start_date = false })
  h.eq({ milestone_id = 0, start_date = "" }, body(1))

  -- nothing for the issue itself: only the side requests, one after another.
  -- 304: subscribed already, which is what was asked for
  stub({ { status = 304, body = "" }, json({}), json({}) })
  local ok, err = update({ subscribed = true, time_estimate = "3h 30m", time_spent = "1h" })
  h.eq(nil, err)
  h.eq(true, ok)
  h.eq({ { "POST", ISSUE .. "/subscribe" }, { "POST", ISSUE .. "/time_estimate", { duration = "3h 30m" } },
         { "POST", ISSUE .. "/add_spent_time", { duration = "1h" } } }, calls())
  stub({ json({}), json({}), json({}) })
  update({ subscribed = false, time_estimate = false, time_spent = false })
  h.eq({ { "POST", ISSUE .. "/unsubscribe" }, { "POST", ISSUE .. "/reset_time_estimate" }, { "POST", ISSUE .. "/reset_spent_time" } },
    calls())
  -- after the issue's own fields; one that fails says so
  stub({ json(raw(12)), { status = 400, body = '{"message":"400 Bad request - duration"}' } })
  local bad, berr = update({ summary = "New", time_estimate = "soon" })
  h.eq(nil, bad)
  h.truthy(berr:find("duration", 1, true), berr)
  h.eq({ "PUT", "POST" }, { sent[1].method, sent[2].method })
end

T["field_options: labels without the ones that are a status or the priority; open milestones; types"] = function()
  local pcfg = vim.tbl_extend("force", PCFG, { priority_labels = { "prio::high" } })
  stub({ BOARD, json({
    { name = "bug", color = "#ff0000" }, { name = "Doing", color = "#00ff00" }, { name = "prio::high", color = "#111111" },
    { name = "Needs review", color = "#0000ff" },
  }) })
  local labels = run(function(cb) gitlab.field_options(pcfg, "#12", "labels", cb) end)
  h.eq(PROJECT .. "/labels", sent[2].url)
  h.eq({ { id = "bug", name = "bug", color = "#ff0000" }, { id = "Needs review", name = "Needs review", color = "#0000ff" } }, labels)

  stub({ json({ { id = 4, title = "v2" }, { id = 3, title = "v1.2", due_date = "2026-12-01" } }) })
  local milestones = run(function(cb) gitlab.field_options(PCFG, "#12", "milestone", cb) end)
  h.eq(PROJECT .. "/milestones", sent[1].url)
  h.eq({ "active", "true" }, { sent[1].query.state, sent[1].query.include_ancestors })
  h.eq({ { id = "3", name = "v1.2" }, { id = "4", name = "v2" } }, milestones) -- the next one due first

  stub({})
  h.eq({ { id = "issue", name = "Issue" }, { id = "incident", name = "Incident" }, { id = "test_case", name = "Test case" } },
    (run(function(cb) gitlab.field_options(PCFG, "#12", "type", cb) end)))
  stub({})
  local none, nerr = run(function(cb) gitlab.field_options(PCFG, "#12", "status", cb) end)
  h.eq(nil, none)
  h.truthy(nerr:find("nothing to pick status from", 1, true), nerr)
  h.eq(0, #sent)
end

T["fields: GitLab's own rows; the licence and the instance's version add theirs"] = function()
  local function ids(pcfg) return vim.tbl_map(function(d) return d.id end, gitlab.fields(pcfg)) end
  cache.clear("gitlab:")
  h.eq({ "status", "type", "priority", "assignee", "reporter", "labels", "milestone", "points", "due_date", "time",
         "confidential", "locked", "subscribed", "checklist", "reactions" }, ids(PCFG))
  local premium = vim.tbl_extend("force", PCFG, { tier = "premium" })
  h.eq({ "status", "type", "priority", "assignee", "reporter", "labels", "milestone", "iteration", "epic", "points", "due_date",
         "health", "time", "confidential", "locked", "subscribed", "checklist", "reactions" }, ids(premium))
  h.eq({ "user", "users" }, { gitlab.fields(PCFG)[4].kind, gitlab.fields(premium)[4].kind })
  h.eq({ nil, true }, { gitlab.capabilities(PCFG).multi_assign, gitlab.capabilities(premium).multi_assign })

  -- the version is asked for whatever `tier` says, once per instance
  stub({}, { { "/api/v4/metadata$", json({ version = "19.2.0-ee", revision = "abc", enterprise = true }) } })
  run(function(cb) gitlab.prepare(PCFG, cb) end)
  -- (and what its GraphQL API offers)
  h.eq({ 5, 0, API .. "/metadata", "https://gitlab.example/api/graphql" }, { #asides, #sent, asides[1].url, asides[2].url })
  h.eq({ version = { 19, 2 }, enterprise = true }, gitlab._instance(PCFG))
  h.truthy(vim.tbl_contains(ids(PCFG), "start_date"), "the start date since 19.1")
  http.request = function() error("asked again") end
  run(function(cb) gitlab.prepare(vim.tbl_extend("force", PCFG, { project = "other/lib" }), cb) end)
  -- an instance that doesn't say (older than 15.2, no access): no version-bound rows
  stub({})
  run(function(cb) gitlab.prepare(PCFG, cb) end)
  h.eq({}, gitlab._instance(PCFG))
  h.eq(false, vim.tbl_contains(ids(PCFG), "start_date"))
  cache.clear("gitlab:")
end

T["mapper: what an issue's sidebar says"] = function()
  local issue = mapper.issue(raw(12, {
    assignees = { { id = 1, name = "Jan Kowalski", username = "jan" }, { id = 7, name = "Anna Nowak", username = "anna" } },
    milestone = { id = 3, title = "v1.2", state = "active", due_date = "2026-12-01" },
    iteration = { id = 8, title = "Sprint 4", state = 2, start_date = "2026-12-01", due_date = "2026-12-14" },
    confidential = true, discussion_locked = true, subscribed = true, health_status = "at_risk",
    time_stats = { time_estimate = 12600, total_time_spent = 3600, human_time_estimate = "3h 30m", human_total_time_spent = "1h" },
    upvotes = 2, downvotes = 0, task_completion_status = { count = 4, completed_count = 1 }, closed_at = vim.NIL,
  }), PCFG, {})
  h.eq({ "Jan Kowalski", "Anna Nowak" }, vim.tbl_map(function(u) return u.name end, issue.assignees))
  h.eq("Jan Kowalski", issue.assignee.name)
  h.eq({ id = "3", name = "v1.2", due_date = "2026-12-01" }, issue.milestone)
  h.eq("8", issue.iteration.id)
  h.eq({ true, true, true }, { issue.confidential, issue.locked, issue.subscribed })
  h.eq({ id = "at_risk", name = "At risk" }, issue.health)
  h.eq({ estimate = 12600, spent = 3600, human_estimate = "3h 30m", human_spent = "1h" }, issue.time)
  h.eq({ { { name = "thumbsup", count = 2, mine = false } }, { done = 1, total = 4 } }, { issue.reactions, issue.checklist })
  -- a bare issue: nobody on it, nothing set, and no `subscribed` where the answer has none (lists)
  local bare = mapper.issue(raw(13), PCFG, {})
  h.eq({ {}, false, false }, { bare.assignees, bare.confidential, bare.locked })
  h.eq(nil, bare.assignee or bare.milestone or bare.time or bare.subscribed or bare.reactions or bare.checklist or bare.closed)
end

T["ui: the list and the issue view show GitLab's issues; keys it can't serve aren't mapped"] = function()
  local window = require("tracker.ui.window")
  local tracker = require("tracker")
  local messages, posted = {}, {}
  local function text() return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") end
  local function wait_for(pred, what)
    if not vim.wait(3000, pred, 10) then error("timed out waiting for " .. what .. "\n" .. vim.inspect(messages) .. "\n" .. text(), 2) end
  end
  local function has_map(lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, "n")) do
      -- by key code: `<` is listed as `<lt>`
      if vim.keycode(m.lhs) == vim.keycode(lhs) then return m end
    end
  end
  window.close_all()
  cache.clear("gitlab:")
  tracker.setup({ providers = { gitlab = { base_url = "https://gitlab.example", token = "t", project = "group/app", tier = "free" } } })
  require("tracker.notify").set_sink(function(m) table.insert(messages, m) end)
  -- answers by address: the views ask in whatever order they like
  http.request = function(opts, cb)
    local url, res = opts.url, "{}"
    if url:find("/boards", 1, true) then
      res = BOARD.body
    elseif url:match("/issues/12/links$") then
      res = "[]"
    elseif opts.method == "POST" and not url:match("/api/graphql$") then
      table.insert(posted, { url:match("/issues/12/(.*)$") or url, opts.body and vim.json.decode(opts.body) })
      res = vim.json.encode({ id = 50, body = "x", author = { id = 1, name = "Jan Kowalski" }, created_at = "2026-10-18T09:00:00.000Z" })
    elseif url:match("/issues/12/discussions$") then
      local jan, anna = { id = 1, name = "Jan Kowalski" }, { id = 7, name = "Anna Nowak" }
      res = vim.json.encode({
        { id = "d1", individual_note = false, notes = {
          { id = 1, body = "a comment", author = jan, created_at = "2026-10-16T09:00:00.000Z", updated_at = "2026-10-16T09:00:00.000Z" },
          { id = 2, body = "an answer", author = anna, created_at = "2026-10-16T12:00:00.000Z", updated_at = "2026-10-16T12:00:00.000Z" },
        } },
        { id = "d2", individual_note = true, notes = { { id = 3, body = "added ~bug label", system = true, author = jan } } },
        { id = "d3", individual_note = true, notes = {
          { id = 4, body = "a later one", author = anna, created_at = "2026-10-17T09:00:00.000Z", updated_at = "2026-10-17T09:00:00.000Z" },
        } },
      })
    elseif url:match("/issues/12/notes$") then -- the history: what GitLab noted itself
      res = vim.json.encode({ { id = 3, body = "changed the description", system = true, author = { id = 1, name = "Jan Kowalski" },
                                created_at = "2026-10-16T10:00:00.000Z" } })
    elseif url:match("/resource_label_events$") then
      res = vim.json.encode({ { id = 8, user = { id = 7, name = "Anna Nowak" }, created_at = "2026-10-17T10:00:00.000Z",
                                label = { name = "bug" }, action = "add" } })
    elseif url:match("/resource_%w+_events$") then
      res = "[]"
    elseif url:match("/notes/4/award_emoji$") then
      res = vim.json.encode({ { id = 61, name = "tada", user = { id = 7, name = "Anna Nowak" } } })
    elseif url:match("/api/graphql$") then
      res = vim.json.encode({ data = { project = { issue = { notes = { nodes = {
        { id = "gid://gitlab/Note/4", awardEmoji = { nodes = { { name = "tada", user = { id = "gid://gitlab/User/7" } } } } },
      } } } } } })
    elseif url:match("/issues/12/related_merge_requests$") then
      res = vim.json.encode({
        merge_request(3, { title = "Draft: Fix it", draft = true, head_pipeline = { status = "running" } }),
        merge_request(4, { title = "The first try", state = "merged", source_branch = "12-first" }),
      })
    elseif url:match("/issues/12/closed_by$") then
      res = vim.json.encode({ merge_request(4, { title = "The first try", state = "merged", source_branch = "12-first" }) })
    elseif url:match("/issues/12$") then
      res = vim.json.encode(raw(12, { labels = { "Doing" }, description = "The **description**" }))
    elseif url:match("/issues$") then
      local closed = opts.query and opts.query.state == "closed"
      res = vim.json.encode(closed and { raw(14, { state = "closed" }) } or { raw(12, { labels = { "Doing" } }), raw(13) })
    elseif url:match("/milestones$") then
      -- over long ago and not started yet: the board has no active sprint to narrow it to
      res = vim.json.encode({
        { id = 3, title = "v1.2", state = "closed", start_date = "2026-10-05", due_date = "2026-10-19", description = "ship it" },
        { id = 4, title = "v2.0", state = "active", start_date = "2999-01-01", due_date = "2999-01-15" },
      })
    elseif url:match("/user$") then
      res = vim.json.encode({ id = 1, name = "Jan Kowalski", username = "jan" })
    end
    vim.schedule(function() cb({ ok = true, status = 200, body = res, headers = {} }) end)
  end
  local ok, err = pcall(function()
    tracker.search("open")
    wait_for(function() return text():find("#12", 1, true) and text():find("Issue 13", 1, true) end, "the list")
    h.truthy(text():find("Doing", 1, true), "the board list as the status")
    h.truthy(has_map("c") and has_map("s") and has_map("a") and has_map("p"), "comment, status, assign, rank")
    h.eq(nil, has_map("d"), "no archive on GitLab")
    h.eq(nil, has_map("S"), "no weights on Free")
    for lnum, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find("#12", 1, true) then vim.api.nvim_win_set_cursor(0, { lnum, 0 }) end
    end
    has_map("<CR>").callback()
    wait_for(function() return vim.bo.filetype == "tracker_issue" and text():find("a comment", 1, true) end, "the issue")
    h.truthy(text():find("The **description**", 1, true), "the description as GitLab wrote it")
    h.truthy(vim.inspect(vim.api.nvim_win_get_config(0).title):find("#12", 1, true), "the key in the title")
    h.eq(nil, has_map("S"), "no sub-tasks through REST")
    -- the rows are GitLab's: no story points, epic, reporter or sub-tasks of Jira's
    local rows = {}
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      local label = l:match("^(%u[%a ]-)%s%s+%S") or l:match("^(%u[%a ]+) %S")
      if label and #l > 13 and l:sub(13, 13) == " " then table.insert(rows, vim.trim(l:sub(1, 13))) end
    end
    h.eq({ "Status", "Type", "Assignee", "Author", "Labels", "Milestone", "Due date", "Time", "Confidential", "Updated", "Created", "URL" },
      rows)
    h.eq(nil, text():find("Sub-tasks", 1, true) or text():find("## Tasks", 1, true), "no section for what can't be read")
    h.truthy(text():find("Assignee     Unassigned", 1, true) and text():find("Author       Jan Kowalski", 1, true), text())
    h.truthy(text():find("Confidential no", 1, true), text())

    -- the discussion: threads newest first, a thread's answers under it in their order; what
    -- GitLab noted itself is no comment
    local function line_of(needle)
      for lnum, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
        if l:find(needle, 1, true) then return lnum end
      end
    end
    h.truthy(text():find("## Comments (3)", 1, true), text())
    local later, first, answer = line_of("### Anna Nowak"), line_of("### Jan Kowalski"), line_of("#### ↳ Anna Nowak")
    h.truthy(later and first and answer and later < first and first < answer, text())
    h.eq(nil, line_of("added ~bug label"))
    h.truthy(line_of("🎉 1"), "the reaction under its comment:\n" .. text())

    -- R on a comment of a thread: an empty editor, sent into that thread
    vim.api.nvim_win_set_cursor(0, { answer, 0 })
    has_map("R").callback()
    wait_for(function() return vim.bo.buftype == "acwrite" end, "the reply editor")
    h.eq({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    vim.cmd("stopinsert")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Agreed." })
    vim.api.nvim_buf_get_keymap(0, "n") -- (the editor's own maps)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, "n")) do
      if vim.keycode(m.lhs) == vim.keycode("<C-S>") then m.callback() end
    end
    wait_for(function() return posted[1] ~= nil end, "the reply")
    h.eq({ "discussions/d1/notes", { body = "Agreed." } }, posted[1])
    wait_for(function() return vim.bo.filetype == "tracker_issue" end, "back in the issue")

    -- H: the history between the comments, each change where it happened; H again takes it away
    has_map("H").callback()
    wait_for(function() return line_of("added label bug") end, "the history")
    local label, described = line_of("Anna Nowak added label bug"), line_of("Jan Kowalski changed the description")
    later, first = line_of("### Anna Nowak"), line_of("### Jan Kowalski")
    h.truthy(label < later and later < described and described < first, text())
    has_map("H").callback()
    h.eq(nil, line_of("added label bug"))

    -- +: on a comment the reaction goes to it (Anna's 🎉 isn't mine: mine is added)
    local real_select = vim.ui.select
    local offered
    vim.ui.select = function(items, o, cb)
      offered = { o.prompt, o.format_item(items[1]) }
      cb(items[1])
    end
    vim.api.nvim_win_set_cursor(0, { line_of("### Anna Nowak"), 0 })
    has_map("+").callback()
    vim.ui.select = real_select
    wait_for(function() return posted[2] ~= nil end, "the reaction")
    h.eq({ "notes/4/award_emoji", { name = "tada" } }, posted[2])
    h.eq({ "React to Anna Nowak's comment", "🎉  tada  ×1" }, offered)

    -- the merge requests that name the issue: <CR> opens one in the browser, gr / gc work
    -- on its branch (not on a branch found by the issue's number)
    h.truthy(line_of("## Merge requests (2)"), text())
    h.truthy(line_of("- !3 [draft] Draft: Fix it  12-fix → main · running"), text())
    h.truthy(line_of("- !4 [merged] The first try  12-first → main · closes it"), text())
    h.truthy(has_map("gm"), "gm: the merge dialog of the issue's branch")
    local browser = require("tracker.util.browser")
    local real_browse, opened, reviewed = browser.open, {}, {}
    browser.open = function(url)
      table.insert(opened, url)
      return true
    end
    package.loaded["review"] = { open = function(o) table.insert(reviewed, o.branch) end }
    package.loaded["cicd"] = { open_pipeline_browser = function(o) table.insert(reviewed, "ci " .. o.branch) end }
    package.loaded["review.actions.merge_mr"] = { run = function(o) table.insert(reviewed, "merge " .. o.branch) end }
    vim.api.nvim_win_set_cursor(0, { line_of("- !4 [merged]"), 0 })
    has_map("<CR>").callback()
    has_map("o").callback()
    has_map("e").callback() -- (nothing of a merge request is edited here: it opens too)
    has_map("gr").callback()
    has_map("gc").callback()
    has_map("gm").callback()
    browser.open, package.loaded["review"], package.loaded["cicd"] = real_browse, nil, nil
    package.loaded["review.actions.merge_mr"] = nil
    h.eq({ "https://gitlab.example/group/app/-/merge_requests/4", "https://gitlab.example/group/app/-/merge_requests/4",
           "https://gitlab.example/group/app/-/merge_requests/4" }, opened)
    h.eq({ "12-first", "ci 12-first", "merge 12-first" }, reviewed)

    -- the board: its lists as columns, each card under its own
    tracker.board()
    wait_for(function() return vim.bo.filetype == "tracker_board" and text():find("#14", 1, true) end, "the board")
    local head
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find("DOING", 1, true) then head = l end
    end
    h.truthy(head, "column headers:\n" .. text())
    local open, doing, review, closed = head:find("OPEN", 1, true), head:find("DOING", 1, true), head:find("REVIEW", 1, true), head:find("CLOSED", 1, true)
    h.truthy(open and doing and review and closed and open < doing and doing < review and review < closed, head)
    local function column_of(key)
      for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
        local at = l:find(key, 1, true)
        if at then return at end
      end
    end
    h.truthy(column_of("#13") < doing, "#13 is open")
    h.truthy(column_of("#12") >= doing and column_of("#12") < review, "#12 is in Doing")
    h.truthy(column_of("#14") >= closed, "#14 is closed")
    h.truthy(has_map("<") and has_map(">") and has_map("B"), "move between lists, backlog")

    -- sprints: milestones, with their date-only dates
    tracker.sprints()
    wait_for(function() return vim.bo.filetype == "tracker_sprints" and text():find("v2.0", 1, true) end, "the sprints")
    -- date-only dates read as dates; the closed milestone sits in the folded group
    h.truthy(text():find("2999-01-01 → 2999-01-15", 1, true), text())
    h.truthy(text():find("Closed  1", 1, true), text())
    h.truthy(has_map("n") and has_map("e"), "milestones can be created and edited")
    h.eq({}, vim.tbl_filter(function(m) return m:find("tracker:", 1, true) or m:find("gitlab:", 1, true) end, messages))
  end)
  http.request = real_request
  window.close_all()
  cache.clear("gitlab:")
  tracker.setup({})
  if not ok then error(err, 0) end
end

T["ui: with a licence the weight and every assignee show; an edit keeps what it doesn't touch"] = function()
  local window = require("tracker.ui.window")
  local tracker = require("tracker")
  local multiselect = require("tracker.ui.multiselect")
  local real_open, real_select, real_input = multiselect.open, vim.ui.select, vim.ui.input
  local messages, puts, posts, offered = {}, {}, {}, nil
  local function text() return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") end
  local function wait_for(pred, what)
    if not vim.wait(3000, pred, 10) then error("timed out waiting for " .. what .. "\n" .. vim.inspect(messages) .. "\n" .. text(), 2) end
  end
  local function press(lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, "n")) do
      if vim.keycode(m.lhs) == vim.keycode(lhs) then return m.callback() end
    end
    error("no mapping for " .. lhs)
  end
  local function on_row(label)
    for lnum, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find("^" .. label .. "%s") then return vim.api.nvim_win_set_cursor(0, { lnum, 0 }) end
    end
    error("no row " .. label .. "\n" .. text())
  end
  local JAN, ANNA = { id = 1, name = "Jan Kowalski", username = "jan" }, { id = 7, name = "Anna Nowak", username = "anna" }
  -- the issue as GitLab has it: what a PUT changes shows on the next read
  local issue = raw(12, {
    labels = { "Doing", "bug" }, assignees = { JAN, ANNA }, weight = 3, due_date = "2026-12-20",
    milestone = { id = 3, title = "v1.2", state = "active" }, epic = { id = 40, iid = 4, title = "Stability" },
    subscribed = true,
    time_stats = { time_estimate = 12600, total_time_spent = 0, human_time_estimate = "3h 30m" },
  })
  window.close_all()
  cache.clear("gitlab:")
  tracker.setup({ providers = { gitlab = { base_url = "https://gitlab.example", token = "t", project = "group/app", tier = "premium" } } })
  require("tracker.notify").set_sink(function(m) table.insert(messages, m) end)
  http.request = function(opts, cb)
    local url, res = opts.url, "{}"
    if opts.method == "PUT" then
      local sent_body = vim.json.decode(opts.body)
      table.insert(puts, sent_body)
      if sent_body.assignee_ids then
        issue.assignees = vim.tbl_filter(function(u) return vim.tbl_contains(sent_body.assignee_ids, u.id) end, { JAN, ANNA })
      end
      res = vim.json.encode(issue)
    elseif opts.method == "POST" then
      table.insert(posts, { url:match("/issues/12/(.*)$"), opts.query })
    elseif url:find("/boards", 1, true) then
      res = BOARD.body
    elseif url:match("/issues/12/links$") or url:match("/issues/12/discussions$") then
      res = "[]"
    elseif url:match("/issues/12$") then
      res = vim.json.encode(issue)
    elseif url:match("/labels$") then
      res = vim.json.encode({ { name = "bug", color = "#ff0000" }, { name = "Doing", color = "#00ff00" },
                              { name = "Review", color = "#00ffff" }, { name = "Needs review", color = "#0000ff" } })
    elseif url:match("/milestones$") then
      res = vim.json.encode({ { id = 3, title = "v1.2", state = "active" }, { id = 4, title = "v2.0", state = "active" } })
    elseif url:match("/user$") then
      res = vim.json.encode(JAN)
    end
    vim.schedule(function() cb({ ok = true, status = 200, body = res, headers = {} }) end)
  end
  multiselect.open = function(items, _, done)
    offered = items
    done({ "Needs review" }) -- "bug" unticked, "Needs review" ticked
  end
  local ok, err = pcall(function()
    require("tracker.ui.issue").open("#12")
    wait_for(function() return vim.bo.filetype == "tracker_issue" and text():find("Milestone", 1, true) end, "the issue")
    h.truthy(text():find("Assignees    Jan Kowalski, Anna Nowak", 1, true), text())
    h.truthy(text():find("Weight       3", 1, true) and text():find("Milestone    v1.2", 1, true), text())
    h.truthy(text():find("Due date     2026-12-20", 1, true) and text():find("Time         estimate 3h 30m", 1, true), text())
    h.eq(nil, text():find("Story points", 1, true) or text():find("Reporter", 1, true))
    -- the epic it is in is shown (REST can't change it); what is set shows its row
    h.truthy(text():find("Epic         &4  Stability", 1, true) and text():find("Subscribed   yes", 1, true), text())
    on_row("Epic")
    press("e")
    h.truthy(table.concat(messages, "\n"):find("the epic of an issue is changed in GitLab", 1, true), vim.inspect(messages))

    -- A: I leave, the other assignee stays
    press("A")
    wait_for(function() return puts[1] ~= nil end, "the assignees")
    h.eq({ assignee_ids = { 7 } }, puts[1])
    wait_for(function() return text():find("Assignees    Anna Nowak", 1, true) end, "the view after it")
    -- A again: I join her
    press("A")
    wait_for(function() return puts[2] ~= nil end, "the assignees again")
    h.eq({ assignee_ids = { 7, 1 } }, puts[2])

    -- labels: picked from the project's, without the board's lists; only the change is sent
    on_row("Labels")
    press("e")
    wait_for(function() return puts[3] ~= nil end, "the labels")
    h.eq({ { "bug", true }, { "Needs review", false } }, vim.tbl_map(function(it) return { it.value, it.selected } end, offered))
    h.eq({ add_labels = "Needs review", remove_labels = "bug" }, puts[3])

    -- a milestone out of the open ones; a toggle; the estimate through its own endpoint
    vim.ui.select = function(items, _, cb)
      for _, it in ipairs(items) do
        if it.option and it.option.name == "v2.0" or it.label == "Yes" or it.label == "Set the estimate…" then return cb(it) end
      end
      cb(nil)
    end
    vim.ui.input = function(_, cb) cb("5h") end
    on_row("Milestone")
    press("e")
    wait_for(function() return puts[4] ~= nil end, "the milestone")
    h.eq({ milestone_id = 4 }, puts[4])
    on_row("Confidential")
    press("e")
    wait_for(function() return puts[5] ~= nil end, "the confidentiality")
    h.eq({ confidential = true }, puts[5])
    on_row("Time")
    press("e")
    wait_for(function() return posts[1] ~= nil end, "the estimate")
    h.eq({ { "time_estimate", { duration = "5h" } } }, posts)

    -- a date: typed, checked, cleared with nothing
    local asked
    vim.ui.input = function(o, cb)
      asked = o
      cb("2027-1-5")
    end
    on_row("Due date")
    press("e")
    wait_for(function() return puts[6] ~= nil end, "the due date")
    h.eq({ due_date = "2027-01-05" }, puts[6])
    h.eq("2026-12-20", asked.default)
    vim.ui.input = function(_, cb) cb("2027-02-30") end
    press("e")
    h.truthy(messages[#messages]:find("not a date", 1, true), vim.inspect(messages))
    vim.ui.input = function(_, cb) cb("") end
    press("e")
    wait_for(function() return puts[7] ~= nil end, "the due date cleared")
    h.eq({ due_date = "" }, puts[7])

    -- subscribed: "No" unsubscribes, through the endpoint of its own
    vim.ui.select = function(items, _, cb) cb(items[2]) end
    on_row("Subscribed")
    press("e")
    wait_for(function() return posts[2] ~= nil end, "the unsubscription")
    h.eq("unsubscribe", posts[2][1])
    h.eq(7, #puts)
    messages = vim.tbl_filter(function(m) return not m:find("another epic", 1, true) and not m:find("not a date", 1, true) end, messages)
    h.eq({}, vim.tbl_filter(function(m) return m:find("tracker:", 1, true) or m:find("gitlab:", 1, true) end, messages))
  end)
  http.request = real_request
  multiselect.open, vim.ui.select, vim.ui.input = real_open, real_select, real_input
  window.close_all()
  cache.clear("gitlab:")
  tracker.setup({})
  if not ok then error(err, 0) end
end

T["ui: tasks under an issue are its sub-tasks; a task shows its parent; M moves it to another project"] = function()
  local window = require("tracker.ui.window")
  local tracker = require("tracker")
  local messages, mutations, posted = {}, {}, {}
  local function text() return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") end
  local function wait_for(pred, what)
    if not vim.wait(3000, pred, 10) then error("timed out waiting for " .. what .. "\n" .. vim.inspect(messages) .. "\n" .. text(), 2) end
  end
  local function has_map(lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, "n")) do
      if vim.keycode(m.lhs) == vim.keycode(lhs) then return m end
    end
  end
  local function line_of(needle)
    for lnum, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find(needle, 1, true) then return lnum end
    end
  end
  local real_select, real_input = vim.ui.select, vim.ui.input
  window.close_all()
  cache.clear("gitlab:")
  tracker.setup({ providers = { gitlab = { base_url = "https://gitlab.example", token = "t", project = "group/app", tier = "free" } } })
  require("tracker.notify").set_sink(function(m) table.insert(messages, m) end)
  local tasks = { work_item(14, "Task") }
  http.request = function(opts, cb)
    local url, res, status = opts.url, "{}", 200
    if url:match("/api/graphql$") then
      local b = vim.json.decode(opts.body)
      local op, vars = b.query:match("^%s*%a+%s+([%w_]+)"), b.variables
      if op == "trackerWorkItemProbe" then
        res = { __typename = "Query", project = { workItems = { nodes = {} } } }
      elseif op == "trackerWorkItemHierarchy" then
        local tree = vars.iid == "12" and { parent = vim.NIL, children = { nodes = tasks } }
          or { parent = work_item(12, "Issue"), children = { nodes = {} } }
        res = { project = { workItems = { nodes = { { id = "gid://gitlab/WorkItem/10" .. vars.iid, features = { hierarchy = tree } } } } } }
      elseif op == "trackerWorkItemId" then
        res = { project = { workItems = { nodes = { { id = "gid://gitlab/WorkItem/10" .. vars.iid } } } } }
      elseif op == "trackerWorkItemUpdate" then
        table.insert(mutations, vars.input)
        if vars.input.id == "gid://gitlab/WorkItem/1015" then table.insert(tasks, work_item(15, "Task", { title = "Write the test" })) end
        res = { workItemUpdate = { workItem = { id = vars.input.id }, errors = {} } }
      else
        res = { project = { issue = { notes = { nodes = {} } } } }
      end
      res = vim.json.encode({ data = res })
    elseif url:find("/boards", 1, true) then
      res = BOARD.body
    elseif opts.method == "POST" and url:match("/issues/12/move$") then
      table.insert(posted, { "move", vim.json.decode(opts.body) })
      res = vim.json.encode(raw(3, { web_url = "https://gitlab.example/group/other/-/issues/3", references = { full = "group/other#3" }, title = "Issue 12" }))
    elseif opts.method == "POST" and url:match("/issues$") then
      table.insert(posted, { "create", vim.json.decode(opts.body) })
      res = vim.json.encode(raw(15, { issue_type = "task", title = "Write the test" }))
    elseif url:match("/projects/group%%2Fother$") then
      res = vim.json.encode({ id = 77 })
    elseif url:match("/projects/group%%2Fother/issues/3$") then
      res = vim.json.encode(raw(3, { web_url = "https://gitlab.example/group/other/-/issues/3", references = { full = "group/other#3" }, title = "Issue 12" }))
    elseif url:match("/issues/14$") then
      res = vim.json.encode(raw(14, { issue_type = "task", title = "Task 14" }))
    elseif url:match("/issues/12$") then
      res = vim.json.encode(raw(12))
    elseif url:match("/issues$") then
      res = vim.json.encode({ raw(12) })
    elseif url:match("/user$") then
      res = vim.json.encode({ id = 1, name = "Jan Kowalski", username = "jan" })
    elseif url:match("/metadata$") then
      status = 404
    else
      res = "[]"
    end
    vim.schedule(function() cb({ ok = status == 200, status = status, body = res, headers = {} }) end)
  end
  local ok, err = pcall(function()
    tracker.search("open")
    wait_for(function() return text():find("#12", 1, true) end, "the list")
    vim.api.nvim_win_set_cursor(0, { line_of("#12"), 0 })
    has_map("<CR>").callback()
    wait_for(function() return vim.bo.filetype == "tracker_issue" and line_of("## Tasks (1)") end, "the issue with its tasks")
    h.truthy(line_of("#14 [Open] Task 14"), text())
    h.eq(nil, line_of("Parent "), "an issue has no parent row")

    -- S: a task under it — created as a task, then tied to the issue
    h.truthy(has_map("S"), "S: a task")
    has_map("S").callback()
    wait_for(function() return vim.bo.buftype == "acwrite" end, "the editor")
    h.truthy(vim.inspect(vim.api.nvim_win_get_config(0).title):find("New Task under #12", 1, true), vim.inspect(vim.api.nvim_win_get_config(0).title))
    vim.cmd("stopinsert")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Write the test" })
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, "n")) do
      if vim.keycode(m.lhs) == vim.keycode("<C-S>") then m.callback() end
    end
    wait_for(function() return vim.bo.filetype == "tracker_issue" and line_of("## Tasks (2)") end, "the new task listed")
    h.eq({ "create", { title = "Write the test", issue_type = "task" } }, posted[1])
    h.eq({ { id = "gid://gitlab/WorkItem/1015", hierarchyWidget = { parentId = "gid://gitlab/WorkItem/1012" } } }, mutations)
    h.truthy(line_of("#15 [Open] Write the test"), text())

    -- <CR> on a task: it opens as an issue, with the issue it is under; e on that row changes it
    vim.api.nvim_win_set_cursor(0, { line_of("#14 [Open]"), 0 })
    has_map("<CR>").callback()
    wait_for(function() return vim.bo.filetype == "tracker_issue" and line_of("Parent       #12  Issue 12") end, "the task")
    h.truthy(line_of("Type         ") and text():find("Task", 1, true), text())
    h.eq(nil, line_of("## Tasks"), "a task has none of its own")
    vim.ui.input = function(o, cb)
      h.eq("#14 parent (a key, empty: none): ", o.prompt)
      h.eq("#12", o.default)
      cb("")
    end
    vim.api.nvim_win_set_cursor(0, { line_of("Parent       #12"), 0 })
    has_map("e").callback()
    wait_for(function() return #mutations == 2 end, "the parent taken away")
    h.eq({ id = "gid://gitlab/WorkItem/1014", hierarchyWidget = { parentId = vim.NIL } }, mutations[2])
    has_map("q").callback()
    wait_for(function() return vim.bo.filetype == "tracker_issue" and line_of("## Tasks") end, "back in the issue")

    -- D: the question doesn't promise what GitLab doesn't (Jira's sub-tasks go with their issue)
    local asked
    vim.ui.select = function(_, o, cb)
      asked = o.prompt
      cb(nil)
    end
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    has_map("D").callback()
    h.truthy(asked and asked:find("DELETE #12 Issue 12 for good? It has 2 task(s); what becomes of them is GitLab's to decide. This can't be undone.", 1, true), tostring(asked))

    -- M → Project…: asks where, then the issue is open under its key there
    local offered
    vim.ui.select = function(items, o, cb)
      if o.prompt == "Move #12" then
        offered = vim.tbl_map(function(i) return i.label end, items)
        for _, i in ipairs(items) do
          if i.label == "Project…" then return cb(i) end
        end
        return cb(nil)
      end
      h.eq("Move #12 to group/other? (closed here, a new key there)", o.prompt)
      cb(items[1])
    end
    vim.ui.input = function(o, cb)
      h.eq("Move #12 to project: ", o.prompt)
      cb("group/other")
    end
    has_map("M").callback()
    wait_for(function() return vim.inspect(vim.api.nvim_win_get_config(0).title):find("group/other#3", 1, true) end, "the issue where it went")
    h.eq({ "Sprint…", "Backlog", "Project…" }, offered) -- (milestones are the sprints here)
    h.eq({ "move", { to_project_id = 77 } }, posted[2])
    h.truthy(vim.iter(messages):any(function(m) return m:find("moved #12 to group/other: group/other#3", 1, true) end), vim.inspect(messages))
    h.eq({}, vim.tbl_filter(function(m) return m:find("tracker:", 1, true) or m:find("gitlab:", 1, true) end, messages))
  end)
  http.request, vim.ui.select, vim.ui.input = real_request, real_select, real_input
  window.close_all()
  cache.clear("gitlab:")
  tracker.setup({})
  if not ok then error(err, 0) end
end

T["http: a list in the query repeats its key"] = function()
  h.eq("?iids%5B%5D=1&iids%5B%5D=2&state=opened", http._build_query_string({ ["iids[]"] = { "1", "2" }, state = "opened" }))
  h.eq("", http._build_query_string({}))
end

return T
