-- GitHub provider against a stubbed transport: the requests it builds
-- (method, address, query, JSON body) and how it reads GitHub's answers.

local h = require("helpers")
local http = require("tracker.http.client")
local github = require("tracker.providers.github")
local client = require("tracker.providers.github.client")
local mapper = require("tracker.providers.github.mapper")
local query = require("tracker.providers.github.query")
local keys = require("tracker.providers.github.keys")
local git = require("tracker.util.git")
local cache = require("tracker.state")

require("tracker").setup({})

local PCFG = vim.tbl_extend("force", vim.deepcopy(github.defaults), {
  name = "github", type = "github", base_url = "https://github.com/", token = "ghp_x", project = "owner/app",
})
local API = "https://api.github.com"
local REPO = API .. "/repos/owner/app"

local real_request = http.request
local sent, responses

---Queue responses ({ status, body, headers }); every http.request pops the
---next one. The provider's caches start empty.
local function stub(list)
  cache.clear("github:")
  sent, responses = {}, list
  http.request = function(opts, cb)
    table.insert(sent, opts)
    local r = table.remove(responses, 1) or { status = 200, body = "{}" }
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
local function json(v, headers) return { status = 200, body = vim.json.encode(v), headers = headers } end

local JAN = { login = "jan", id = 1 }
local ME = json({ login = "jan", id = 1, name = "Jan Kowalski", email = vim.NIL })

local function raw(n, extra)
  return vim.tbl_extend("force", {
    id = 1000 + n, number = n, title = "Issue " .. n, body = "Text", state = "open", labels = {}, assignees = {},
    user = JAN, locked = false, html_url = "https://github.com/owner/app/issues/" .. n,
    repository_url = "https://api.github.com/repos/owner/app",
    created_at = "2026-10-16T09:00:00Z", updated_at = "2026-10-16T10:00:00Z",
  }, extra or {})
end

local function pull(n) return raw(n, { pull_request = { url = "https://api.github.com/repos/owner/app/pulls/" .. n } }) end

local T = {}

T["the API is where the instance has it"] = function()
  h.eq("https://api.github.com", client.api_url({ base_url = "https://github.com/" }))
  h.eq("https://ghe.corp.example/api/v3", client.api_url({ base_url = "https://ghe.corp.example" }))
  h.eq("https://api.acme.ghe.com", client.api_url({ base_url = "https://acme.ghe.com" }))
  h.eq("https://proxy.example/gh", client.api_url({ base_url = "https://github.com", api_url = "https://proxy.example/gh/" }))
end

T["query: a filter line becomes parameters of the issue list"] = function()
  local q = query.parse("assignee=@me labels=bug,ui order=updated_at sort=asc")
  h.eq({ false, true }, { query.needs_search(q), query.needs_me(q) })
  h.eq({ state = "open", assignee = "jan", labels = "bug,ui", sort = "updated", direction = "asc" }, query.list_params(q, "jan"))
  q = query.parse("state=closed author=@anna assignee=none milestone=3 type=Bug since=2026-01-31")
  h.eq({ state = "closed", creator = "anna", assignee = "none", milestone = "3", type = "Bug", since = "2026-01-31" },
    query.list_params(q))
  -- GitLab's words read the same: one saved query for both
  h.eq({ state = "open", sort = "updated" }, query.list_params(query.parse("state=opened order=updated_at")))
  h.eq({ state = "all", assignee = "*", milestone = "*" }, query.list_params(query.parse("state=all assignee=any milestone=any")))
  h.eq({ state = "open" }, query.list_params(query.parse("")))
  h.eq("other/lib", query.parse("project=other/lib").project)
end

T["query: text, a negation and a milestone's title go to the search"] = function()
  local q = query.parse('assignee=@me labels=bug,"needs triage" login form order=updated')
  h.eq(true, query.needs_search(q))
  h.eq({ q = 'repo:owner/app is:issue is:open assignee:jan label:bug label:"needs triage" login form', sort = "updated" },
    query.search_params(q, "owner/app", "jan"))
  q = query.parse('state=all not.labels=wontfix milestone="Release 2" assignee=none')
  h.eq(true, query.needs_search(q))
  h.eq({ q = 'repo:owner/app is:issue -label:wontfix milestone:"Release 2" no:assignee' }, query.search_params(q, "owner/app"))
  h.eq(false, query.needs_search(query.parse("milestone=none labels=bug")))
  -- to the list `labels=none` would be a label called "none"
  q = query.parse("labels=none")
  h.eq(true, query.needs_search(q))
  h.eq({ q = "repo:owner/app is:issue is:open no:label" }, query.search_params(q, "owner/app"))
end

T["keys: #12, owner/repo#12 and an issue's address"] = function()
  h.eq("#12", keys.parse(PCFG, "12"))
  h.eq("#12", keys.parse(PCFG, "#12"))
  h.eq("#12", keys.parse(PCFG, "owner/app#12"))
  h.eq("other/lib#7", keys.parse(PCFG, "other/lib#7"))
  h.eq("#12", keys.parse(PCFG, "https://github.com/owner/app/issues/12#issuecomment-1"))
  h.eq("other/lib#7", keys.parse(PCFG, "https://github.com/other/lib/issues/7"))
  h.eq(nil, keys.parse(PCFG, "https://github.com/owner/app/pull/12"))
  h.eq(nil, keys.parse(PCFG, "ABC-12"))
  h.eq("other/lib#7", keys.find(PCFG, "see other/lib#7 and #3"))
  -- the branch rules are GitLab's
  h.eq("#34", keys.from_branch(PCFG, "issue-34-fix"))
  h.eq({ "owner/app", "12" }, { keys.split(PCFG, "#12") })
  h.eq("https://github.com/owner/app/issues/12", github.web_url(PCFG, "#12"))
  h.eq("https://github.com/other/lib/issues/7", github.web_url(PCFG, "other/lib#7"))
end

T["detect: the repository is GitHub's by its remote's host — also behind an ssh alias"] = function()
  local real = git.ssh_hostname
  local asked = {}
  git.ssh_hostname = function(host)
    table.insert(asked, host)
    return ({ ["github-work"] = "ssh.github.com", ["GitHub-Work"] = "ssh.github.com", ["gitlab-work"] = "gitlab.example" })[host]
  end
  local ok, err = pcall(function()
    h.eq({ project = "owner/app" }, github.detect(PCFG, { host = "github.com", path = "owner/app" }))
    h.eq({ project = "owner/app" }, github.detect(PCFG, { host = "ssh.github.com", path = "owner/app" }))
    h.eq({}, asked) -- its own host needs no asking
    h.eq({ project = "owner/app" }, github.detect(PCFG, { host = "github-work", path = "owner/app" }))
    -- asked as the remote writes it: ssh's Host names tell upper from lower case
    h.eq({ project = "owner/app" }, github.detect(PCFG, { host = "github-work", written = "GitHub-Work", path = "owner/app" })
      or { asked = asked })
    h.eq(nil, github.detect(PCFG, { host = "gitlab-work", path = "group/app" }))
    h.eq(nil, github.detect(PCFG, { host = "gitlab.example", path = "group/app" }))
    h.eq(nil, github.detect(PCFG, { host = "github.com", path = "owner/group/app" }))
    h.eq(nil, github.detect(PCFG, { host = nil, path = nil }))
    local corp = vim.tbl_extend("force", PCFG, { base_url = "https://ghe.corp.example", hosts = { "Git.Corp.Example" } })
    h.eq({ project = "team/svc" }, github.detect(corp, { host = "git.corp.example", path = "team/svc" }))
  end)
  git.ssh_hostname = real
  if not ok then error(err, 0) end
end

T["ssh_hostname: only what can be a host name is asked"] = function()
  h.eq(nil, git.ssh_hostname(nil))
  h.eq(nil, git.ssh_hostname("-oProxyCommand=x"))
  h.eq(nil, git.ssh_hostname("a b"))
end

T["search: bearer token, the repository's list, pull requests left out"] = function()
  stub({ ME, json({ raw(12, { labels = { { name = "bug", color = "d73a4a" } }, assignees = { { login = "anna" } } }),
                    pull(13), raw(14, { state = "closed", state_reason = "not_planned" }) }) })
  local issues, err, meta = run(function(cb) github.search(PCFG, "assignee=@me labels=bug", { limit = 50 }, cb) end)
  h.eq(nil, err)
  h.eq(false, meta.truncated)
  h.eq(API .. "/user", sent[1].url)
  h.eq({ "Bearer ghp_x", "application/vnd.github+json", "2022-11-28" },
    { sent[2].headers.Authorization, sent[2].headers.Accept, sent[2].headers["X-GitHub-Api-Version"] })
  h.eq(REPO .. "/issues", sent[2].url)
  h.eq({ state = "open", assignee = "jan", labels = "bug", per_page = 100 }, sent[2].query)
  h.eq({ "#12", "#14" }, vim.tbl_map(function(i) return i.key end, issues))
  h.eq({ "github", "owner/app", "Issue 12", "https://github.com/owner/app/issues/12" },
    { issues[1].provider, issues[1].project, issues[1].summary, issues[1].url })
  h.eq({ mapper.OPEN, mapper.NOT_PLANNED }, { issues[1].status, issues[2].status })
  h.eq({ { "bug" }, "anna", "jan" }, { issues[1].labels, issues[1].assignee.id, issues[1].reporter.name })
  h.eq({ id = "issue", name = "Issue", subtask = false, level = 0, kind = "issue" }, issues[1].type)
end

T["search: the next page is the one the Link header names, up to the limit"] = function()
  local next_url = REPO .. "/issues?state=open&per_page=100&after=abc&page=2"
  stub({
    json({ raw(1), pull(2), raw(3) }, { link = ('<%s>; rel="next", <%s>; rel="last"'):format(next_url, next_url) }),
    json({ raw(4), raw(5) }, { link = ('<%s>; rel="next"'):format(REPO .. "/issues?page=3") }),
  })
  local issues, _, meta = run(function(cb) github.search(PCFG, "", { limit = 3 }, cb) end)
  h.eq({ "#1", "#3", "#4" }, vim.tbl_map(function(i) return i.key end, issues))
  h.eq(true, meta.truncated)
  h.eq({ next_url, nil }, { sent[2].url, sent[2].query })
  h.eq(2, #sent)
  -- everything fits: nothing more to say
  stub({ json({ raw(1), raw(2) }) })
  local all, _, m2 = run(function(cb) github.search(PCFG, "", { limit = 2 }, cb) end)
  h.eq({ 2, false }, { #all, m2.truncated })
end

T["search: text goes to GitHub's search; another repository keeps its path in the key"] = function()
  stub({ json({ total_count = 1, items = { raw(3, { repository_url = "https://api.github.com/repos/other/lib" }) } }) })
  local issues = run(function(cb) github.search(PCFG, "project=other/lib crash", nil, cb) end)
  h.eq(API .. "/search/issues", sent[1].url)
  h.eq({ q = "repo:other/lib is:issue is:open crash", per_page = 100 }, sent[1].query)
  h.eq("other/lib#3", issues[1].key)
  stub({ json({ raw(4, { repository_url = "https://api.github.com/repos/other/lib" }) }) })
  run(function(cb) github.search(PCFG, "project=other/lib", nil, cb) end)
  h.eq(API .. "/repos/other/lib/issues", sent[1].url)
  -- the link picker's search: any state, the latest first
  stub({ json({ items = { raw(5) } }) })
  local found = run(function(cb) github.search_text(PCFG, "login", { limit = 10 }, cb) end)
  h.eq({ q = "repo:owner/app is:issue login", sort = "updated", per_page = 10 }, sent[1].query)
  h.eq("#5", found[1].key)
end

T["search: outside a repository a filter must name one, or a person"] = function()
  local pcfg = vim.tbl_extend("force", PCFG, {})
  pcfg.project = nil
  stub({})
  local none, err = run(function(cb) github.search(pcfg, "order=updated", nil, cb) end)
  h.eq(nil, none)
  h.truthy(err:find("no repository here", 1, true), err)
  h.eq(0, #sent)
  -- mine, wherever they are: GitHub's search
  stub({ ME, json({ items = { raw(3, { repository_url = "https://api.github.com/repos/other/lib" }) } }) })
  local mine = run(function(cb) github.search(pcfg, "assignee=@me", nil, cb) end)
  h.eq({ API .. "/search/issues", "is:issue is:open assignee:jan" }, { sent[2].url, sent[2].query.q })
  h.eq("other/lib#3", mine[1].key)
end

T["an error says what GitHub said"] = function()
  stub({ { status = 404, body = '{"message":"Not Found","documentation_url":"https://docs.github.com/rest"}' } })
  local issues, err = run(function(cb) github.search(PCFG, "", nil, cb) end)
  h.eq(nil, issues)
  h.eq("not found — Not Found", err)
  stub({ { status = 422, body = '{"message":"Validation Failed","errors":[{"resource":"Issue","field":"title","code":"missing_field"}]}' } })
  local _, cerr = run(function(cb) github.create_issue(PCFG, { project = "owner/app", summary = "" }, cb) end)
  h.eq("HTTP 422 — Validation Failed; Issue title missing_field", cerr)
end

T["get_issue: milestone, type, sub-issue count; whose the reactions are"] = function()
  stub({
    json(raw(12, {
      milestone = { number = 3, title = "v1.2", due_on = "2026-12-01T08:00:00Z" },
      type = { id = 5, name = "Bug" }, locked = true, closed_at = "2026-10-17T08:00:00Z", state = "closed",
      state_reason = "completed", sub_issues_summary = { total = 4, completed = 1, percent_completed = 25 },
      reactions = { total_count = 3, ["+1"] = 2, hooray = 1, ["-1"] = 0 },
    })),
    json({ { id = 31, content = "hooray", user = { login = "anna" } }, { id = 32, content = "+1", user = JAN },
           { id = 33, content = "+1", user = { login = "anna" } } }),
    ME,
  })
  local issue, err = run(function(cb) github.get_issue(PCFG, "#12", cb) end)
  h.eq(nil, err)
  h.eq({ REPO .. "/issues/12", REPO .. "/issues/12/reactions", API .. "/user" }, { sent[1].url, sent[2].url, sent[3].url })
  h.eq({ id = "3", name = "v1.2", due_date = "2026-12-01" }, issue.milestone)
  h.eq({ "Bug", true, "2026-10-17T08:00:00Z", mapper.CLOSED }, { issue.type.name, issue.locked, issue.closed, issue.status })
  h.eq({ done = 1, total = 4 }, issue.sub_issues)
  h.eq({ { name = "thumbsup", count = 2, mine = true }, { name = "tada", count = 1, mine = false } }, issue.reactions)
  h.eq({ "Text", {}, {}, {} }, { issue.description, issue.attachments, issue.links, issue.lossy })
  -- nobody reacted: one request
  stub({ json(raw(13)) })
  local plain = run(function(cb) github.get_issue(PCFG, "#13", cb) end)
  h.eq({ 1, nil }, { #sent, plain.reactions })
end

T["get_issue: a pull request is no issue; a key without a repository says so"] = function()
  stub({ json(pull(9)) })
  local issue, err = run(function(cb) github.get_issue(PCFG, "#9", cb) end)
  h.eq(nil, issue)
  h.truthy(err:find("is a pull request", 1, true), err)
  stub({})
  local pcfg = vim.tbl_extend("force", PCFG, {})
  pcfg.project = nil
  local _, perr = run(function(cb) github.get_issue(pcfg, "#12", cb) end)
  h.truthy(perr:find("no repository for #12", 1, true), perr)
  local _, kerr = run(function(cb) github.get_issue(PCFG, "ABC-12", cb) end)
  h.truthy(kerr:find("is no issue key", 1, true), kerr)
  h.eq(0, #sent)
end

T["comments: read, added, edited and deleted under the repository's own address"] = function()
  stub({ json({
    { id = 1, body = "first", user = JAN, created_at = "t1", updated_at = "t1", reactions = { total_count = 1, heart = 1 } },
    { id = 2, body = "second", user = { login = "anna" }, created_at = "t2", updated_at = "t3" },
  }) })
  local comments = run(function(cb) github.get_comments(PCFG, "#12", cb) end)
  h.eq(REPO .. "/issues/12/comments", sent[1].url)
  h.eq({ { "1", "first", nil, "jan" }, { "2", "second", "t3", "anna" } },
    vim.tbl_map(function(c) return { c.id, c.body, c.updated, c.author.id } end, comments))
  h.eq({ { name = "heart", count = 1, mine = false } }, comments[1].reactions)

  stub({ json({ id = 9, body = "> [!NOTE]\n> sure", user = JAN, created_at = "t", updated_at = "t" }) })
  local added = run(function(cb) github.add_comment(PCFG, "#12", "> [!INFO]\n> sure", cb) end)
  h.eq({ "POST", REPO .. "/issues/12/comments", { body = "> [!NOTE]\n> sure" } }, { sent[1].method, sent[1].url, body(1) })
  h.eq("9", added.id)

  stub({ json({ id = 9, body = "better", user = JAN, created_at = "t", updated_at = "u" }) })
  run(function(cb) github.edit_comment(PCFG, "#12", "9", "better", cb) end)
  h.eq({ "PATCH", REPO .. "/issues/comments/9", { body = "better" } }, { sent[1].method, sent[1].url, body(1) })

  stub({ { status = 204, body = "" } })
  h.eq(true, (run(function(cb) github.delete_comment(PCFG, "#12", "9", cb) end)))
  h.eq({ "DELETE", REPO .. "/issues/comments/9" }, { sent[1].method, sent[1].url })
end

T["a text with an upload line is refused: nothing is sent"] = function()
  stub({})
  local res, err = run(function(cb) github.add_comment(PCFG, "#12", "see\n\n![shot.png](upload:C:/tmp/shot.png)", cb) end)
  h.eq(nil, res)
  h.truthy(err:find("can't be uploaded", 1, true), err)
  local _, derr = run(function(cb) github.update_issue(PCFG, "#12", { description = "[attachment: a.pdf](upload:/tmp/a.pdf)" }, cb) end)
  h.truthy(derr:find("can't be uploaded", 1, true), derr)
  local _, cerr = run(function(cb)
    github.create_issue(PCFG, { project = "owner/app", summary = "x", description = "text ![a](upload:/tmp/a.png) more" }, cb)
  end)
  h.truthy(cerr:find("can't be uploaded", 1, true), cerr)
  h.eq(0, #sent)
  h.eq({ nil, nil }, { github.capabilities.upload, github.capabilities.attachments })
end

T["activity: the timeline as lines of history, comments and followers left out"] = function()
  stub({ json({
    { id = 1, event = "labeled", actor = JAN, created_at = "2026-10-16T09:00:00Z", label = { name = "bug" } },
    { id = 2, event = "commented", actor = JAN, created_at = "2026-10-16T09:01:00Z", body = "a comment" },
    { id = 3, event = "subscribed", actor = JAN, created_at = "2026-10-16T09:02:00Z" },
    { id = 4, event = "assigned", actor = JAN, created_at = "2026-10-16T09:03:00Z", assignee = { login = "anna" } },
    { id = 5, event = "renamed", actor = JAN, created_at = "2026-10-16T09:04:00Z", rename = { from = "Old", to = "New" } },
    { event = "cross-referenced", actor = JAN, created_at = "2026-10-16T09:05:00Z",
      source = { type = "issue", issue = { number = 20, pull_request = { url = "x" }, repository = { full_name = "owner/app" } } } },
    { id = 7, event = "milestoned", actor = JAN, created_at = "2026-10-16T09:06:00Z", milestone = { title = "v1.2" } },
    { id = 8, event = "closed", actor = JAN, created_at = "2026-10-16T09:07:00Z", state_reason = "not_planned" },
    { id = 9, event = "reopened", actor = JAN, created_at = "2026-10-16T09:08:00Z" },
    { id = 10, event = "unlabeled", actor = vim.NIL, created_at = "2026-10-16T09:09:00Z", label = { name = "bug" } },
  }) })
  local activity, err = run(function(cb) github.get_activity(PCFG, "#12", cb) end)
  h.eq(nil, err)
  h.eq(REPO .. "/issues/12/timeline", sent[1].url)
  h.eq({ "added label bug", "assigned anna", 'changed the title from "Old" to "New"', "mentioned in pull request owner/app#20",
         "added to milestone v1.2", "closed as not planned", "reopened", "removed label bug" },
    vim.tbl_map(function(a) return a.text end, activity))
  h.eq({ "1", "jan", "2026-10-16T09:00:00Z" }, { activity[1].id, activity[1].author.id, activity[1].created })
  h.eq(nil, activity[8].author)
end

T["react: GitHub's eight reactions by their emoji names; mine is taken back"] = function()
  local given = json({ { id = 31, content = "hooray", user = { login = "anna" } }, { id = 32, content = "+1", user = JAN } })
  stub({ ME, given, json({ id = 33, content = "hooray" }) })
  local res = run(function(cb) github.react(PCFG, "#12", nil, "tada", cb) end)
  h.eq({ name = "tada", on = true }, res)
  h.eq(REPO .. "/issues/12/reactions", sent[2].url)
  h.eq({ "POST", REPO .. "/issues/12/reactions", { content = "hooray" } }, { sent[3].method, sent[3].url, body(3) })
  -- mine: taken back, on a comment under the comment's own address
  stub({ ME, given, { status = 204, body = "" } })
  res = run(function(cb) github.react(PCFG, "#12", "9", "thumbsup", cb) end)
  h.eq({ name = "thumbsup", on = false }, res)
  h.eq({ "DELETE", REPO .. "/issues/comments/9/reactions/32" }, { sent[3].method, sent[3].url })
  -- an emoji GitHub has no reaction for
  stub({})
  local none, err = run(function(cb) github.react(PCFG, "#12", nil, "pizza", cb) end)
  h.eq(nil, none)
  h.truthy(err:find("no reaction :pizza:", 1, true), err)
  h.eq(0, #sent)
end

T["status: reopen, close as completed, close as not planned"] = function()
  stub({ json(raw(12)) })
  local ts = run(function(cb) github.get_transitions(PCFG, "#12", cb) end)
  h.eq({ { "closed", "Close as completed", "Closed" }, { "not_planned", "Close as not planned", "Not planned" } },
    vim.tbl_map(function(t) return { t.id, t.name, t.to.name } end, ts))
  stub({ json(raw(12, { state = "closed", state_reason = "completed" })) })
  ts = run(function(cb) github.get_transitions(PCFG, "#12", cb) end)
  h.eq({ { "open", "Reopen" }, { "not_planned", "Close as not planned" } }, vim.tbl_map(function(t) return { t.id, t.name } end, ts))

  stub({ json(raw(12)) })
  h.eq(true, (run(function(cb) github.transition(PCFG, "#12", "not_planned", cb) end)))
  h.eq({ "PATCH", REPO .. "/issues/12", { state = "closed", state_reason = "not_planned" } }, { sent[1].method, sent[1].url, body(1) })
  stub({ json(raw(12)) })
  run(function(cb) github.transition(PCFG, "#12", "open", cb) end)
  h.eq({ state = "open", state_reason = "reopened" }, body(1))
  stub({})
  local _, err = run(function(cb) github.transition(PCFG, "#12", "label:Doing", cb) end)
  h.truthy(err:find("no status", 1, true), err)
  h.eq(0, #sent)
end

T["assign: by login, several at once, nobody as an empty list"] = function()
  stub({ json({ { login = "zoe" }, { login = "Anna" }, { login = "jan" } }) })
  local users = run(function(cb) github.assignable_users(PCFG, "#12", nil, cb) end)
  h.eq(REPO .. "/assignees", sent[1].url)
  h.eq({ "Anna", "jan", "zoe" }, vim.tbl_map(function(u) return u.id end, users))
  stub({ json({ { login = "zoe" }, { login = "Anna" } }) })
  h.eq({ "Anna" }, vim.tbl_map(function(u) return u.id end, (run(function(cb) github.assignable_users(PCFG, "#12", "an", cb) end))))

  stub({ json(raw(12)) })
  run(function(cb) github.assign(PCFG, "#12", "anna", cb) end)
  h.eq({ "PATCH", REPO .. "/issues/12", { assignees = { "anna" } } }, { sent[1].method, sent[1].url, body(1) })
  stub({ json(raw(12)) })
  run(function(cb) github.assign(PCFG, "#12", nil, cb) end)
  h.eq('{"assignees":[]}', sent[1].body)
  stub({ json(raw(12)) })
  run(function(cb) github.update_issue(PCFG, "#12", { assignees = { "anna", "jan" } }, cb) end)
  h.eq({ assignees = { "anna", "jan" } }, body(1))
  h.eq("@anna", github.mention(PCFG, { id = "anna", name = "anna", username = "anna" }))
end

T["update: title, text, milestone; labels by what is added and removed; the lock on its own"] = function()
  stub({ json(raw(12)) })
  h.eq(true, (run(function(cb)
    github.update_issue(PCFG, "#12", { summary = "New", description = "> [!SUCCESS]\n> ok", milestone = "3" }, cb)
  end)))
  h.eq({ "PATCH", REPO .. "/issues/12" }, { sent[1].method, sent[1].url })
  h.eq({ title = "New", body = "> [!TIP]\n> ok", milestone = 3 }, body(1))
  stub({ json(raw(12)) })
  run(function(cb) github.update_issue(PCFG, "#12", { milestone = false }, cb) end)
  h.eq('{"milestone":null}', sent[1].body)

  -- GitHub takes the whole set: what the issue has, minus / plus the change
  stub({ json(raw(12, { labels = { { name = "bug" }, { name = "ui" } } })), json(raw(12)) })
  run(function(cb) github.update_issue(PCFG, "#12", { labels_add = { "backend", "bug" }, labels_remove = { "ui" } }, cb) end)
  h.eq({ "GET", "PATCH" }, { sent[1].method, sent[2].method })
  h.eq({ labels = { "bug", "backend" } }, body(2))
  stub({ json(raw(12)) })
  run(function(cb) github.update_issue(PCFG, "#12", { labels = {} }, cb) end)
  h.eq('{"labels":[]}', sent[1].body)

  stub({ { status = 204, body = "" } })
  run(function(cb) github.update_issue(PCFG, "#12", { locked = true }, cb) end)
  h.eq({ "PUT", REPO .. "/issues/12/lock", "{}" }, { sent[1].method, sent[1].url, sent[1].body })
  stub({ { status = 204, body = "" } })
  run(function(cb) github.update_issue(PCFG, "#12", { locked = false }, cb) end)
  h.eq({ "DELETE", nil }, { sent[1].method, sent[1].body })
end

T["field options: the repository's labels in their colours, its open milestones by due date"] = function()
  stub({ json({ { name = "bug", color = "d73a4a" }, { name = "ui", color = "0e8a16" } }) })
  local labels = run(function(cb) github.field_options(PCFG, "#12", "labels", cb) end)
  h.eq(REPO .. "/labels", sent[1].url)
  h.eq({ { id = "bug", name = "bug", color = "#d73a4a" }, { id = "ui", name = "ui", color = "#0e8a16" } }, labels)
  stub({ json({ { number = 1, title = "later" }, { number = 2, title = "v2", due_on = "2027-01-01T00:00:00Z" },
                { number = 3, title = "v1", due_on = "2026-12-01T00:00:00Z" } }) })
  local milestones = run(function(cb) github.field_options(PCFG, "#12", "milestone", cb) end)
  h.eq({ state = "open", per_page = 100 }, sent[1].query)
  h.eq({ { id = "3", name = "v1" }, { id = "2", name = "v2" }, { id = "1", name = "later" } }, milestones)
  stub({})
  local _, err = run(function(cb) github.field_options(PCFG, "#12", "iteration", cb) end)
  h.truthy(err:find("nothing to pick", 1, true), err)
end

T["create and clone: the key of the new issue; a clone names where it came from"] = function()
  stub({ json(raw(30)) })
  local created = run(function(cb)
    github.create_issue(PCFG, { project = "owner/app", type_id = "issue", summary = "New one", description = "Why" }, cb)
  end)
  h.eq({ "POST", REPO .. "/issues", { title = "New one", body = "Why" } }, { sent[1].method, sent[1].url, body(1) })
  h.eq({ id = "1030", key = "#30", url = "https://github.com/owner/app/issues/30" }, created)

  stub({ json(raw(12, { labels = { { name = "bug" } }, assignees = { { login = "anna" } }, milestone = { number = 3, title = "v1" } })),
         json(raw(31)) })
  local clone = run(function(cb) github.clone_issue(PCFG, "#12", { summary = "Copy", link = true }, cb) end)
  h.eq({ title = "Copy", body = "Text\n\nCloned from #12", labels = { "bug" }, assignees = { "anna" }, milestone = 3 }, body(2))
  h.eq({ "#31", {}, {}, {} }, { clone.key, clone.subtasks, clone.dropped, clone.failed })
  h.eq({ { id = "issue", name = "Issue", subtask = false, level = 0, kind = "issue" } },
    (run(function(cb) github.issue_types(PCFG, "owner/app", cb) end)))
end

T["the token: the config's, netrc's or the environment's, else what GitHub's CLI is logged in with"] = function()
  local auth, netrc = require("tracker.http.auth"), require("tracker.http.netrc")
  local bare = vim.tbl_extend("force", PCFG, { gh = "/opt/gh" })
  bare.token = nil
  h.cli("TRACKER_GITHUB_TOKEN", "gho_cli\n", function(asked)
    -- one of the config: the CLI isn't run
    local creds = github.credentials(vim.tbl_extend("force", bare, { token = "ghp_x" }))
    h.eq({ "ghp_x", "bearer", "config" }, { creds.token, creds.scheme, creds.source })
    netrc.resolve = function(machine) return machine == "github.com" and "ghp_netrc" or nil end
    h.eq({ "ghp_netrc", "netrc (github.com)" }, { github.credentials(bare).token, github.credentials(bare).source })
    netrc.resolve = function() return nil end
    vim.env.TRACKER_GITHUB_TOKEN = "ghp_env"
    h.eq("$TRACKER_GITHUB_TOKEN", github.credentials(bare).source)
    vim.env.TRACKER_GITHUB_TOKEN = nil
    h.eq(0, #asked)

    -- none anywhere: gh's, asked once and remembered
    local found = github.credentials(bare)
    h.eq({ "gho_cli", "bearer", "gh auth token (github.com)", "gh" }, { found.token, found.scheme, found.source, found.cli })
    h.eq({ { "/opt/gh", "auth", "token", "--hostname", "github.com" } }, asked)
    stub({ ME })
    run(function(cb) github.myself(bare, cb) end)
    h.eq("Bearer gho_cli", sent[1].headers.Authorization)
    h.eq(1, #asked)

    -- the server no longer takes it: asked again for the next request
    stub({ { status = 401, body = '{"message":"Bad credentials"}' } })
    local _, err = run(function(cb) github.search(bare, "", nil, cb) end)
    h.truthy(err:find("Bad credentials", 1, true), err)
    github.credentials(bare)
    h.eq(2, #asked)

    -- turned off: never run, and the error doesn't send you to it
    auth.forget_cli()
    local none, nerr = github.credentials(vim.tbl_extend("force", bare, { gh = false }))
    h.eq({ nil, 2 }, { none, #asked })
    h.truthy(nerr:find("TRACKER_GITHUB_TOKEN", 1, true) and not nerr:find("gh auth login", 1, true), nerr)
  end)
  -- not logged in (nothing printed), or the program says something that is no token
  for _, said in ipairs({ "", "no oauth token found for github.com\n" }) do
    h.cli("TRACKER_GITHUB_TOKEN", said, function(asked)
      local none, err = github.credentials(bare)
      h.eq({ nil, 1 }, { none, #asked })
      h.truthy(err:find("TRACKER_GITHUB_TOKEN", 1, true) and err:find("gh auth login", 1, true), err)
    end)
  end
end

T["what GitHub can do here: no boards, sprints, points or uploads"] = function()
  local caps = github.capabilities
  h.eq({ true, true, true, true, true, true }, { caps.comments, caps.transitions, caps.multi_assign, caps.labels, caps.reactions, caps.activity })
  h.eq(nil, caps.boards or caps.sprints or caps.story_points or caps.upload or caps.delete or caps.links or caps.subtasks)
  h.eq({ "status", "type", "assignee", "reporter", "labels", "milestone", "locked", "sub_issues", "reactions" },
    vim.tbl_map(function(d) return d.id end, github.fields(PCFG)))
  local names = vim.tbl_map(function(q) return q.name end, github.defaults.queries)
  h.eq({ "all", "mine", "open", "closed", "created" }, names)
  h.eq({ "mine", "open", "closed" }, github.defaults.queries[1].sections)
end

return T
