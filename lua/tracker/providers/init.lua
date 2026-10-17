-- Provider registry.
--
-- Each provider module (providers/<name>/init.lua) conforms to one interface.
-- Every function takes the resolved provider config (`pcfg`, see
-- config.provider) first and finishes through `cb(result, err)`, always on the
-- main loop. Text in and out is Markdown (see tracker.model).
--
--   provider.name, provider.defaults
--   provider.capabilities          set of feature flags, see CAPABILITIES
--   provider.web_url(pcfg, key)                         → string (sync)
--   provider.myself(pcfg, cb)                           → TrackerUser
--   provider.search(pcfg, query, opts, cb)              → TrackerIssue[], meta
--   provider.get_issue(pcfg, key, cb)                   → TrackerIssue (+description)
--   provider.get_comments(pcfg, key, cb)                → TrackerComment[]
--   provider.add_comment(pcfg, key, markdown, cb)       → TrackerComment
--   provider.edit_comment(pcfg, key, id, markdown, cb)  → TrackerComment
--   provider.delete_comment(pcfg, key, id, cb)          → true
--   provider.clone_issue(pcfg, key, { summary, link?, subtasks? }, cb)
--       → { id, key, url, subtasks = keys, dropped = refused field names, failed = sub-task errors }
--   provider.upload_attachments(pcfg, key, paths, cb)   → TrackerAttachment[] (paths' order)
--   provider.delete_attachment(pcfg, key, id, cb)       → true
--       Markdown sent to add_comment / edit_comment / update_issue (description)
--       / create_issue may hold `![name](upload:<path>)` / `[attachment: name](upload:<path>)`
--       lines (also after a panel's / quote's `> `): the provider uploads those files and
--       embeds them (image inline / file card).
--   provider.add_remote_link(pcfg, key, { url, title }, cb) → true (a web link)
--   provider.link_types(pcfg, cb)                       → { id, name, inward, outward }[]
--   provider.add_link(pcfg, key, { type, direction = "outward"|"inward", key }, cb) → true
--   provider.delete_link(pcfg, key, link_id, cb)        → true (`key`: the issue the link was read from)
--   provider.get_transitions(pcfg, key, cb)             → TrackerTransition[]
--   provider.transition(pcfg, key, transition_id, cb)   → true
--   provider.assignable_users(pcfg, key, text, cb)      → TrackerUser[]
--   provider.assign(pcfg, key, user_id|nil, cb)         → true
--   provider.update_issue(pcfg, key, fields, cb)        → true
--       fields = { summary?, description? (Markdown), priority_id?, story_points?
--                  (false clears), labels? (the whole set), labels_add? / labels_remove?
--                  (a change of the set), parent? (epic key, false clears), reporter_id?,
--                  start_date? / due_date? ("YYYY-MM-DD", false clears),
--                  assignees? (user ids; `multi_assign`) } — plus whatever the provider's
--                  own `fields` name (their `set` / `id`)
--   provider.priorities(pcfg, cb)                       → { { id, name } }
--   provider.epic_list(pcfg, project, cb)               → TrackerEpic[] (open epics)
--   provider.epic_issues(pcfg, project, { done_days? }, cb) → TrackerIssue[] (epics, rank order; timeline)
--   provider.issue_types(pcfg, project, cb)             → TrackerIssueType[]
--   provider.create_issue(pcfg, fields, cb)             → { id, key, url }
--       fields = { project, type_id, summary, description?, parent? }
--   provider.boards(pcfg, project, cb)                  → TrackerBoard[]
--   provider.board_columns(pcfg, board_id, cb)          → TrackerColumn[]
--   provider.active_sprints(pcfg, board_id, cb)         → TrackerSprint[]
--   provider.board_issues(pcfg, board_id, sprint_id|nil, cb) → TrackerIssue[]
--   provider.backlog(pcfg, board_id, cb)                → TrackerIssue[]
--   provider.download_attachment(pcfg, attachment, path, cb) → path
--       attachment = TrackerAttachment, or { url } for external media
--   provider.epics(pcfg, keys, cb)                      → { [key] = TrackerEpic }
--   provider.children(pcfg, keys, cb)                   → TrackerIssue[] whose parent is in keys
--   provider.rank(pcfg, keys, { after = key } | { before = key }, cb) → true
--   provider.open_sprints(pcfg, board_id, cb)           → TrackerSprint[] (active + future)
--   provider.move_to_sprint(pcfg, sprint_id, keys, cb)  → true
--   provider.move_to_backlog(pcfg, keys, cb)            → true
--   provider.sprints(pcfg, board_id, cb)                → TrackerSprint[] (every state, board order)
--   provider.create_sprint(pcfg, board_id, fields, cb)  → TrackerSprint (fields = TrackerSprintFields)
--   provider.update_sprint(pcfg, sprint_id, fields, cb) → TrackerSprint (state "active" / "closed" starts / completes)
--   provider.archive(pcfg, keys, cb)                    → true
--   provider.delete_issue(pcfg, key, with_subtasks, cb) → true
--
-- A provider leaves out what its tracker can't do and says so in
-- `capabilities`; the API refuses those calls with a clear error and the UI
-- hides the matching keys.
--
-- Optional members:
--   provider.label                  display name ("Jira"); default: the instance name
--   provider.query_label            what a raw query is called in prompts ("JQL", "Filter")
--   provider.capabilities           may be `fun(pcfg) → set` when it depends on the
--                                   instance (a licence tier, a project setting)
--   provider.prepare(pcfg, cb)      learn what `capabilities(pcfg)` needs (one probe,
--                                   cached by the provider); cb() when ready
--   provider.keys                   issue-key rules that differ from `ABC-123`, see tracker.keys
--   provider.search_text(pcfg, text, { limit, project? }, cb) → TrackerIssue[]
--       free-text search (the link picker); without it the text goes to `search`
--   provider.mention(pcfg, user)    → Markdown that mentions `user` in a comment
--   provider.credentials(pcfg)      → TrackerCredentials|nil, err   where the token comes
--       from, when the provider looks in more places than tracker.http.auth
--       (GitHub: its CLI); :checkhealth says it
--   provider.detect(pcfg, repo)     → binding|nil   whether the repository `repo`
--       ({ root, host, path }, from its git remote) lives on this instance, and what
--       it adds to the config there (e.g. { project = "group/app" })
--   provider.fields(pcfg)           → TrackerField[]   the fields an issue has here,
--       in the order the issue view lists them (see FIELDS below); without it the
--       view shows DEFAULT_FIELDS, the fields of a Jira issue
--   provider.field_options(pcfg, key, field_id, cb) → { id, name, color? }[]
--       what a field of kind "option" (and one with `options`) is picked from: the
--       project's milestones, its labels, the issue types
--   provider.terms                  what this tracker calls things, see TERMS
--       ({ subtasks = "Tasks", points = "Weight" })
--   provider.reply_comment(pcfg, key, comment, markdown, cb) → TrackerComment   (`threads`)
--       an answer inside `comment`'s thread; get_comments then gives a thread's notes one
--       after another, the same `thread` on each and `reply` on all but the first
--   provider.get_activity(pcfg, key, cb)                → TrackerActivity[]    (`activity`)
--       what happened to the issue besides its comments (labels, status, assignees),
--       oldest first; never part of get_comments
--   provider.react(pcfg, key, comment_id|nil, name, cb) → { name, on }         (`reactions`)
--       give the emoji `name` to the issue / a comment, or take mine back; reactions
--       are read as `reactions` (TrackerReaction[]) on the issue and its comments
--   provider.move_issue(pcfg, key, project, cb)         → TrackerIssue (`move`)
--       the issue in another project, as it is there (a new key)
--   provider.to_subtask(pcfg, keys, parent, type_id, cb) → true (`to_subtask`)
--       standard issues become sub-tasks (of the type `type_id`) of `parent`,
--       an issue of their project; the keys stay
--   Merge requests (`merge_requests`; get_issue then sets `issue.merge_requests`):
--   provider.branch_merge_request(pcfg, key, { branch, repo? }, cb) → TrackerMergeRequest|false
--       the open merge request of `branch`; `repo` (TrackerRepo: host, path)
--       is the repository the branch is in — default: the issue's project
--   provider.create_merge_request(pcfg, key, { source, repo?, target?, title?, draft?, closes? }, cb)
--       → TrackerMergeRequest   one that names the issue, from branch `source`
--   provider.link_merge_request(pcfg, key, url, cb)     → { linked, key }
--       make the merge request at `url` name the issue, unless it does
--
-- FIELDS. A provider describes the fields of its issues instead of the UI
-- knowing each tracker: the issue view, the preview and the field menu are
-- built from the descriptors.
--
--   id        what update_issue takes the new value as (`set` when it differs)
--             and, unless `key` says otherwise, the TrackerIssue field it shows
--   label     the row's name ("Weight"); `short` in the narrow preview
--   kind      how the value reads and is edited:
--               status    TrackerStatus; edited through the transitions
--               type      TrackerIssueType
--               priority  issue.priority / priority_id
--               user      TrackerUser;  users  TrackerUser[]
--               labels    string[]
--               number    a number
--               issue     TrackerIssueRef (a parent, an epic)
--               option    { id, name } out of field_options (a milestone)
--               date      "YYYY-MM-DD"
--               toggle    boolean
--               duration  { estimate, spent } in seconds (time tracking)
--               reactions TrackerReaction[]; edited by giving / taking back one
--               info      text, read-only (`text(issue)` gives it)
--   cap       the field only exists with this capability
--   readonly  shown, not edited (`note`: what `e` says instead)
--   optional  the row only shows when the issue has a value; the field menu
--             (`E`) still offers it
--   detail    the issue view only, not the preview
--   on        the kinds of issue that have it: "standard", "subtask", "epic"
--             (default: all)
--   options   the values come from field_options (labels: a picker instead of
--             typing them)
--   empty     what an unset value shows as (default "-")
--
-- An INSTANCE is one entry of `providers` in setup(); its `type` (default:
-- its name) picks the module, so `work = { type = "gitlab", … }` is a second
-- GitLab. Config, credentials, caches and `issue.provider` go by the
-- instance name (`pcfg.name`).

local M = {}

M.CAPABILITIES = {
  "comments", "edit_comments", "transitions", "assign", "edit", "create",
  "subtasks", "boards", "sprints", "backlog", "attachments", "epics", "children",
  "priority", "story_points", "labels", "epic_link", "reporter",
  "rank", "sprint_move", "sprint_manage", "archive", "delete", "dates", "timeline",
  "delete_comments", "clone", "links", "upload", "remote_links",
  "multi_assign", -- an issue can have several assignees (update_issue: `assignees`)
  "move",         -- an issue can go to another project (move_issue)
  "to_subtask",   -- a standard issue can become a sub-task of another (to_subtask)
  "threads",      -- comments are answered in threads (reply_comment)
  "activity",     -- the issue's history can be read (get_activity)
  "reactions",    -- emoji reactions on the issue and its comments (react)
  "merge_requests", -- an issue lists its merge requests; one can be opened for its branch
}

---@class TrackerField
---@field id string
---@field label string
---@field kind string
---@field key string|nil       the TrackerIssue field, when it isn't `id`
---@field set string|nil       the update_issue field, when it isn't `id`
---@field short string|nil     label in the preview
---@field cap string|nil
---@field readonly boolean|nil
---@field note string|nil
---@field optional boolean|nil
---@field detail boolean|nil
---@field on string[]|nil
---@field options boolean|nil
---@field empty string|nil
---@field text (fun(issue: TrackerIssue): string|nil)|nil

-- The fields of an issue on a tracker that doesn't describe its own: Jira's.
---@type TrackerField[]
M.DEFAULT_FIELDS = {
  { id = "status", label = "Status", kind = "status" },
  { id = "type", label = "Type", kind = "type", readonly = true, note = "the issue type can't be changed through the API" },
  { id = "priority", label = "Priority", kind = "priority", cap = "priority" },
  { id = "assignee", label = "Assignee", kind = "user", empty = "Unassigned" },
  { id = "reporter", label = "Reporter", kind = "user" },
  { id = "labels", label = "Labels", kind = "labels" },
  { id = "points", key = "story_points", label = "Story points", short = "Points", kind = "number", cap = "story_points" },
  { id = "parent", label = "Parent", kind = "issue", on = { "subtask" }, optional = true, readonly = true,
    note = "a sub-task's parent can't be changed here" },
  { id = "epic", key = "parent", label = "Epic", kind = "issue", on = { "standard" }, cap = "epic_link" },
}

-- What things are called when a provider's `terms` doesn't rename them.
M.TERMS = {
  subtasks = "Sub-tasks",  -- the section of an issue's children
  subtask = "sub-task",    -- one of them, in a sentence
  points = "Story points",
  merge_requests = "Merge requests", -- the section (GitHub: "Pull requests")
  merge_request = "merge request",   -- one of them, in a sentence
  -- what the question before deleting an issue says of its %d children
  subtasks_on_delete = "Its %d sub-task(s) go too.",
}

---The field descriptors of a provider for one instance config (capabilities
---not applied: api.fields does that).
---@param mod table
---@param pcfg table
---@return TrackerField[]
function M.fields(mod, pcfg)
  if type(mod.fields) == "function" then return mod.fields(pcfg) or {} end
  return mod.fields or M.DEFAULT_FIELDS
end

---@param mod table
---@return table<string, string>
function M.terms(mod)
  return vim.tbl_extend("force", M.TERMS, mod.terms or {})
end

local REGISTRY = {
  jira = "tracker.providers.jira",
  gitlab = "tracker.providers.gitlab",
  github = "tracker.providers.github",
}
-- Types in the order they were registered: the default order of instances
-- (and so of the provider tabs). The trackers that live with the code come
-- after Jira; a repository is on one of them, so its issues are tab 2.
local ORDER = { "jira", "gitlab", "github" }

---The provider type of an instance: its `type`, else its own name.
---@param name string  instance name
---@return string
function M.type_of(name)
  local p = require("tracker.config").get().providers[name]
  return (type(p) == "table" and p.type) or name
end

---@param name string  instance name (or a type)
---@return table provider module
function M.get(name)
  local mod = REGISTRY[M.type_of(name)]
  if not mod then
    error("tracker: unknown provider: " .. tostring(name))
  end
  return require(mod)
end

---Register an out-of-tree provider: `require("tracker.providers").register(
---"youtrack", "my.youtrack.provider")`. The module must follow the interface
---above.
---@param name string
---@param module_path string
function M.register(name, module_path)
  if not REGISTRY[name] then table.insert(ORDER, name) end
  REGISTRY[name] = module_path
end

---@return string[] names of every registered provider type
function M.names()
  local out = vim.tbl_keys(REGISTRY)
  table.sort(out)
  return out
end

---The capability set of a provider for one instance config.
---@param mod table   provider module
---@param pcfg table  resolved provider config
---@return table<string, boolean>
function M.capabilities(mod, pcfg)
  local caps = mod.capabilities
  if type(caps) == "function" then caps = caps(pcfg) end
  return caps or {}
end

---@return string[] instances that have a `base_url` in the user config, by
---  the registration order of their type, then by name
function M.configured()
  local cfg = require("tracker.config").get()
  local rank = {}
  for n, t in ipairs(ORDER) do rank[t] = n end
  local out = {}
  for name, p in pairs(cfg.providers) do
    if type(p) == "table" and p.base_url and p.base_url ~= "" and rank[p.type or name] then
      table.insert(out, name)
    end
  end
  table.sort(out, function(a, b)
    local ra, rb = rank[M.type_of(a)], rank[M.type_of(b)]
    if ra ~= rb then return ra < rb end
    return a < b
  end)
  return out
end

return M
