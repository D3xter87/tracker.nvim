-- GitHub's raw query: a filter line in the words GitLab's has (see
-- providers/gitlab/query.lua), so one saved query reads the same on both.
--
--   assignee=@me state=open labels=bug,ui order=updated login form
--
-- `key=value` pairs separated by blanks (quote a value with blanks:
-- milestone="Release 2"); words without a key are the text search.
--
--   assignee   @me | none | any | <login>
--   author     @me | <login>
--   mentioned  @me | <login>
--   state      open (default) | closed | all
--   labels     a,b (all of them) | none
--   milestone  <title> | <number> | none | any
--   type       an issue type's name (Bug, Feature, Task)
--   order      created (default) | updated | comments
--   sort       desc (default) | asc
--   since      2026-01-31 (updated on or after)
--   not.<key>  the opposite: not.labels=wontfix, not.assignee=<login>
--   project    another repository: owner/repo
--
-- The filter is answered by the repository's issue list. What that list has
-- no word for — text, `not.…`, a milestone by its title — goes to GitHub's
-- search instead (which may be a few seconds behind a change).

local M = {}

---Split a filter line into words; quotes keep blanks together.
---@param text string
---@return string[]
local function words(text)
  local out, cur, quote = {}, {}, nil
  local function flush()
    if #cur > 0 then
      table.insert(out, table.concat(cur))
      cur = {}
    end
  end
  for c in text:gmatch(".") do
    if quote then
      if c == quote then quote = nil else table.insert(cur, c) end
    elseif c == '"' or c == "'" then
      quote = c
    elseif c:match("%s") then
      flush()
    else
      table.insert(cur, c)
    end
  end
  flush()
  return out
end

local STATES = { open = "open", opened = "open", closed = "closed", all = "all" }
local ORDERS = { created = "created", created_at = "created", updated = "updated", updated_at = "updated", comments = "comments" }
-- the filters this module knows; `label` reads as `labels`, `creator` as `author`
local ALIAS = { label = "labels", creator = "author", mentions = "mentioned" }
local KNOWN = { assignee = true, author = true, mentioned = true, labels = true, milestone = true, type = true }

---@class TrackerGithubFilter
---@field key string     assignee | author | mentioned | labels | milestone | type, or a parameter of the API
---@field value string
---@field negated boolean

---@class TrackerGithubQuery
---@field project string|nil  another repository
---@field state "open"|"closed"|"all"
---@field order string|nil    created | updated | comments
---@field sort string|nil     asc | desc
---@field since string|nil
---@field text string|nil     words to search for
---@field filters TrackerGithubFilter[]

---@param text string|nil
---@return TrackerGithubQuery
function M.parse(text)
  local q = { state = "open", filters = {} }
  local search = {}
  for _, word in ipairs(words(text or "")) do
    local key, value = word:match("^([%w_.]+)=(.*)$")
    if not key then
      table.insert(search, word)
    else
      local negated = key:match("^not%.(.+)$")
      key = (negated or key):lower()
      key = ALIAS[key] or key
      local low = value:lower()
      if value == "" then
        -- nothing asked
      elseif key == "project" then
        q.project = value
      elseif key == "search" then
        table.insert(search, value)
      elseif key == "state" then
        q.state = STATES[low] or q.state
      elseif key == "order" then
        q.order = ORDERS[low] or q.order
      elseif key == "sort" or key == "direction" then
        -- GitHub's own `sort` names the field; here it is the direction, as in GitLab's filter
        if low == "asc" or low == "desc" then q.sort = low else q.order = ORDERS[low] or q.order end
      elseif key == "since" then
        q.since = value
      else
        table.insert(q.filters, { key = key, value = value, negated = negated ~= nil })
      end
    end
  end
  if #search > 0 then q.text = table.concat(search, " ") end
  return q
end

---Whether a filter uses `@me` (the list endpoint wants the login instead).
---@param q TrackerGithubQuery
function M.needs_me(q)
  for _, f in ipairs(q.filters) do
    if f.value:lower() == "@me" then return true end
  end
  return false
end

---Whether the filter names a person (whose issues, wherever they are).
---@param q TrackerGithubQuery
function M.personal(q)
  for _, f in ipairs(q.filters) do
    if not f.negated and (f.key == "assignee" or f.key == "author" or f.key == "mentioned") then
      local low = f.value:lower()
      if low ~= "none" and low ~= "any" then return true end
    end
  end
  return false
end

---Whether only GitHub's search can answer: text, a negation, a milestone
---named by its title.
---@param q TrackerGithubQuery
function M.needs_search(q)
  if q.text then return true end
  for _, f in ipairs(q.filters) do
    local low = f.value:lower()
    if f.negated then return true end
    if f.key == "milestone" and not (low:match("^%d+$") or low == "none" or low == "any") then return true end
    -- to the list `labels=none` is a label called "none"
    if f.key == "labels" and low == "none" then return true end
  end
  return false
end

---`value`, with `@me` as the login `me`.
local function who(value, me)
  if value:lower() == "@me" then return me or "@me" end
  return (value:gsub("^@", ""))
end

---Parameters of the repository's issue list (GET /repos/<o>/<r>/issues).
---@param q TrackerGithubQuery
---@param me string|nil  my login
---@return table
function M.list_params(q, me)
  local p = { state = q.state }
  if q.order then p.sort = q.order end
  if q.sort then p.direction = q.sort end
  if q.since then p.since = q.since end
  for _, f in ipairs(q.filters) do
    local low = f.value:lower()
    if f.key == "assignee" then
      p.assignee = (low == "none" and "none") or (low == "any" and "*") or who(f.value, me)
    elseif f.key == "author" then
      p.creator = who(f.value, me)
    elseif f.key == "mentioned" then
      p.mentioned = who(f.value, me)
    elseif f.key == "labels" then
      -- (`labels=none` never gets here: only the search can ask for it)
      p.labels = f.value
    elseif f.key == "milestone" then
      p.milestone = (low == "none" and "none") or (low == "any" and "*") or f.value
    else
      p[f.key] = f.value
    end
  end
  return p
end

---A value as a search term: quoted when it has blanks.
local function term(v)
  if v:find("%s") then return '"' .. v:gsub('"', "") .. '"' end
  return v
end

---Parameters of GitHub's issue search (GET /search/issues): the filter as
---search qualifiers.
---@param q TrackerGithubQuery
---@param project string|nil  "owner/repo"
---@param me string|nil
---@return table
function M.search_params(q, project, me)
  local parts = { "is:issue" }
  if project then table.insert(parts, 1, "repo:" .. project) end
  if q.state ~= "all" then table.insert(parts, "is:" .. q.state) end
  for _, f in ipairs(q.filters) do
    local low, neg = f.value:lower(), f.negated and "-" or ""
    if f.key == "assignee" then
      if low == "none" then table.insert(parts, (f.negated and "-" or "") .. "no:assignee")
      elseif low ~= "any" then table.insert(parts, neg .. "assignee:" .. who(f.value, me)) end
    elseif f.key == "author" then
      table.insert(parts, neg .. "author:" .. who(f.value, me))
    elseif f.key == "mentioned" then
      table.insert(parts, neg .. "mentions:" .. who(f.value, me))
    elseif f.key == "labels" then
      if low == "none" then
        table.insert(parts, neg .. "no:label")
      else
        for label in f.value:gmatch("[^,]+") do table.insert(parts, neg .. "label:" .. term(vim.trim(label))) end
      end
    elseif f.key == "milestone" then
      if low == "none" then table.insert(parts, neg .. "no:milestone")
      elseif low ~= "any" then table.insert(parts, neg .. "milestone:" .. term(f.value)) end
    elseif f.key == "type" then
      table.insert(parts, neg .. "type:" .. term(f.value))
    elseif KNOWN[f.key] == nil then
      table.insert(parts, neg .. f.key .. ":" .. term(f.value))
    end
  end
  if q.since then table.insert(parts, "updated:>=" .. q.since) end
  if q.text then table.insert(parts, q.text) end
  local p = { q = table.concat(parts, " ") }
  if q.order then p.sort = q.order end
  if q.sort then p.order = q.sort end
  return p
end

return M
