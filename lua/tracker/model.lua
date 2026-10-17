-- Normalized shapes every provider maps into and every consumer (UI, API
-- callers, other plugins) reads. Text fields are Markdown regardless of the
-- tracker's native format — conversion is the provider's job.
--
-- Fields marked `?` may be nil. Timestamps are kept as the provider sent them
-- (ISO 8601); use `M.short_time` for display.

---@alias TrackerStatusCategory "todo"|"in_progress"|"done"

---@class TrackerUser
---@field id string        provider user id (Jira: accountId)
---@field name string      display name
---@field username string? login name, where mentions use it (GitLab: @username)
---@field email string?

---@class TrackerStatus
---@field id string?
---@field name string
---@field category TrackerStatusCategory

---@class TrackerIssueType
---@field id string
---@field name string             as the tracker shows it (localized)
---@field subtask boolean
---@field level integer           hierarchy: 1 epic, 0 standard, -1 sub-task
---@field kind string?            how it is drawn (see tracker.ui.icons), where the tracker knows; else its name says

---@class TrackerEpic
---@field key string
---@field summary string
---@field color integer|nil       Jira's epic colour index 1..14 (ghx-label-N)

---@class TrackerIssueRef      parent / sub-task / linked issue
---@field key string
---@field summary string
---@field status TrackerStatus?
---@field type TrackerIssueType?

---@class TrackerLink          read from the issue's side
---@field id string
---@field type string               link type name ("Blocks")
---@field direction "outward"|"inward"
---@field label string              "blocks" / "is blocked by"
---@field issue TrackerIssueRef     the other issue

---@class TrackerAttachment
---@field id string
---@field filename string
---@field mime string|nil
---@field size integer|nil       bytes
---@field created string|nil
---@field author TrackerUser|nil
---@field ref string|nil         where the tracker keeps it, when the id alone doesn't say (GitLab: "/uploads/<secret>/<name>")

---@class TrackerIssue
---@field provider string          the instance it came from (a `providers` entry of setup())
---@field id string
---@field key string               as short as the provider writes it ("ABC-1", "#12", "group/project#12")
---@field project string?          the project it belongs to, when the key alone doesn't say
---@field summary string
---@field url string
---@field status TrackerStatus?
---@field type TrackerIssueType?
---@field priority string?
---@field priority_id string?      "1" highest … "5" lowest on default schemes
---@field priority_level integer?  1 (highest) … 5 (lowest), where the priorities aren't Jira's five
---@field assignee TrackerUser?      the (first) assignee
---@field assignees TrackerUser[]?  everyone it is assigned to, where a tracker has several (`multi_assign`)
---@field reporter TrackerUser?
---@field labels string[]
---@field story_points number?
---@field start_date string?        "YYYY-MM-DD" (the timeline's start)
---@field due_date string?          "YYYY-MM-DD"
---@field sprints TrackerSprint[]?  every sprint the issue was / is in
---@field links TrackerLink[]?
---@field blocked boolean?          an open issue blocks it ("is blocked by")
---@field parent TrackerIssueRef?
---@field subtasks TrackerIssueRef[]
---@field created string?
---@field updated string?
---@field description string?      Markdown; only set by get_issue
---@field lossy string[]?          native elements the Markdown form drops
---@field attachments TrackerAttachment[]?  only set by get_issue (files on
---                                the issue, comment images included)
---
--- What only some trackers have (shown where the provider's `fields` name it):
---@field milestone { id: string, name: string, due_date: string? }?
---@field iteration { id: string, name: string }?
---@field confidential boolean?
---@field locked boolean?           the discussion is locked
---@field subscribed boolean?       the user gets its notifications
---@field time { estimate: integer, spent: integer, human_estimate: string?, human_spent: string? }?  seconds
---@field health { id: string, name: string }?
---@field reactions TrackerReaction[]?  emoji reactions on the issue
---@field merge_requests TrackerMergeRequest[]?  the ones that name the issue; only set by get_issue
---@field external boolean?        (a parent) not an issue the views can open — a GitLab epic: its `url` in the browser
---@field checklist { done: integer, total: integer }?  task-list items of the description
---@field sub_issues { done: integer, total: integer }?  the issues under it, where the tracker only counts them (GitHub)
---@field closed string?            when it was closed

---@class TrackerComment
---@field id string
---@field author TrackerUser?
---@field body string              Markdown
---@field lossy string[]?
---@field created string?
---@field updated string?
---@field thread string?           the thread it is in, where comments are answered in threads
---@field reply boolean?           it answers the thread's first comment
---@field reactions TrackerReaction[]?

---@class TrackerMergeRequest      a merge request (a pull request) of an issue
---@field id string
---@field key string               as the tracker writes it ("!12", "group/lib!12")
---@field project string?
---@field title string
---@field state string             "opened" | "merged" | "closed"
---@field draft boolean
---@field url string
---@field branch string            the branch it merges
---@field target string            the branch it goes into
---@field author TrackerUser?
---@field pipeline string?         its last pipeline's status, where known
---@field closes boolean           merging it closes the issue
---@field description string?

---@class TrackerReaction
---@field name string              the emoji's name ("thumbsup")
---@field count integer
---@field mine boolean             I gave it too

---@class TrackerActivity          something that happened to an issue besides a comment
---@field id string
---@field author TrackerUser?
---@field text string              one line, as the tracker words it ("added label bug")
---@field created string?

---@class TrackerTransition
---@field id string
---@field name string
---@field to TrackerStatus?

---@class TrackerBoard
---@field id string
---@field name string
---@field type string?             "scrum"|"kanban"|...

---@class TrackerSprint
---@field id string
---@field name string
---@field state string?            "active" | "future" | "closed"
---@field goal string?
---@field start_date string?       ISO timestamp
---@field end_date string?
---@field complete_date string?    closed sprints
---@field board_id string?         the board the sprint was created on

---@class TrackerSprintFields    create / update a sprint
---@field name string?
---@field goal string?
---@field start_date string|false|nil   ISO; false clears
---@field end_date string|false|nil
---@field state string?                  "active" starts, "closed" completes

---@class TrackerColumn
---@field name string
---@field statuses string[]        status ids shown in this column

local M = {}

---"2026-10-16T09:12:33.123+0200" → "2026-10-16 09:12"
---@param ts string|nil
---@return string
function M.short_time(ts)
  if type(ts) ~= "string" or #ts < 16 then return ts or "" end
  return ts:sub(1, 10) .. " " .. ts:sub(12, 16)
end

---"2026-10-16T..." → "2026-10-16"
---@param ts string|nil
---@return string
function M.short_date(ts)
  if type(ts) ~= "string" then return "" end
  return ts:sub(1, 10)
end

return M
