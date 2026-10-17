-- Plugin configuration. Defaults carry NO site data: base URLs, projects,
-- boards and queries all come from the user's setup() — see |tracker-config|.

local M = {}

local defaults = {
  -- Provider used when a call doesn't name one. nil = the first configured
  -- provider (alphabetical), which is the only one in a single-tracker setup.
  default_provider = nil,
  -- With several providers each is a tab of the tracker window (1, 2, …).
  -- Their order: this list, e.g. { "gitlab", "jira" }; nil = Jira first, then
  -- the repository trackers (GitLab, GitHub — the one the repository's
  -- remote is on applies, so its issues are tab 2), then by name.
  -- `default_provider` always comes first.
  provider_order = nil,
  -- The providers of a git repository, in tab order: a directory name or a
  -- path (with a slash) → instance names, e.g. { ["my-service"] = { "gitlab",
  -- "jira" } }. A repository missing here gets every provider that applies
  -- to it.
  repo_providers = {},
  -- Per-provider options, merged over the provider module's own defaults.
  -- A provider counts as configured once its table has a `base_url`. `type`
  -- (default: the entry's name) picks the provider module, so a second
  -- instance is `work = { type = "gitlab", base_url = … }`.
  providers = {
    -- jira = {
    --   base_url = "https://<site>.atlassian.net",
    --   project = "ABC",
    --   queries = { { name = "sprint", jql = "project = {project} AND sprint in openSprints()" } },
    --   -- several boards, and which ones a git repository uses (main first)
    --   boards = { ABC = { board = 12 }, XYZ = { project = "XYZ", board = 34 } },
    --   repos = { ["my-repo"] = { "ABC", "XYZ" } },
    -- },
    -- gitlab = { base_url = "https://gitlab.com" },
    -- github = { base_url = "https://github.com" },
  },
  -- Lua pattern for an issue key inside a branch name. The branch is
  -- upper-cased first, so `abc-123-fix` yields ABC-123. For trackers with
  -- `ABC-123` keys (Jira); `providers.<name>.key_pattern` overrides it for
  -- one of them.
  issue_key_pattern = "%u[%u%d]+%-%d+",
  -- Maximum issues fetched for one list view (paged under the hood).
  limit = 200,
  ui = {
    -- Where views open: "float" (centred, width / height below), "split" /
    -- "vsplit" (next to the current window, as 'splitbelow' / 'splitright'
    -- say) or "tab" (a new tab page).
    layout = "float",
    -- The view under the current branch's issue when open() gets no key
    -- (:Tracker on abc-123-fix), so back from the issue lands there, on its
    -- card / row: "board" (the issue's board), "search" (the default query,
    -- as search() with none) or false (just the issue).
    issue_base = "board",
    width = 0.85,   -- fraction of the editor (float)
    height = 0.8,
    border = "rounded",
    -- After a view scrolled (j / k between sections and rows, <C-d>, the
    -- wheel): "window" draws the whole window afresh instead of moving the
    -- rows on screen (no doubled / missing rows under wrapped text, conceal
    -- or images); "full" clears the screen too (`:redraw!`) — needed where
    -- the terminal loses cells while rows move: tmux on Windows drops
    -- single characters from the middle of lines. "auto" = "full" inside
    -- tmux on Windows, "window" elsewhere; false leaves it to Neovim.
    redraw = "auto",
    board_min_column = 22, -- board column width floor (chars)
    -- Inline images (snacks.nvim): "auto" = when snacks is installed and the
    -- terminal supports Kitty graphics; true = skip the terminal check; false.
    images = "auto",
    image_max_height = 20, -- rows
    -- Lists: sub-tasks start unfolded under their parent (<Tab> toggles).
    expand_subtasks = true,
    -- Keys that switch between the provider tabs when a repository has
    -- several trackers: true = 1, 2, … (a count that starts with a tab's
    -- digit, like 2j, then switches tabs instead), a list of keys by tab
    -- (e.g. { "<M-1>", "<M-2>" }), or false for none (require("tracker").tab(n)).
    tab_keys = true,
    -- Overrides: icons.types[<type name lower-cased>] = { glyph, hl_group },
    -- icons.epic_colors = { 14 hex colours for ghx-label-1..14 },
    -- icons.keywords = { { <part of a type name>, <kind> }, … } for type
    -- names that aren't English: checked in order, before the built-in
    -- English ones; kinds: epic story task subtask bug test experiment retro.
    icons = {},
    -- false: drop leading emoji / symbols from status and column names
    -- (ZWJ emoji have no agreed width, so columns can drift).
    status_icons = true,
    -- Lists: "fit" = the summary column only as wide as the longest summary
    -- (right-hand columns follow the text); "fill" = up to the window edge.
    list_width = "fit",
    -- Picking files to upload: a command run in a floating terminal that
    -- writes the chosen paths, one per line, to {file}. nil = yazi when it
    -- is installed, else a path prompt.
    file_chooser = nil, -- e.g. { "yazi", "--chooser-file={file}" }
    -- Pasting from the clipboard (paste(), <C-v> in the editor) takes the
    -- files copied in a file manager, a text that is a file's path, or an
    -- image. Two commands, each nil = a built-in one for the platform
    -- (PowerShell on Windows, wl-paste / xclip on Linux, pbpaste / pngpaste
    -- on macOS):
    -- the clipboard as text — `file://` URIs or paths, one per line — on
    -- stdout, exiting non-zero when it holds no text;
    paste_files = nil,
    -- the clipboard's image as PNG written to {path}, exiting non-zero when
    -- there is none (asked when the text names no file).
    paste_image = nil,
  },
  -- Git work on an issue (gb gr gc gv), in the repository of Neovim's cwd;
  -- see |tracker-git|. Commands are lists with {placeholders} expanded.
  git = {
    -- Per repository: any of the options below, over these ones. A key
    -- without a slash is the repository's directory name, one with a slash
    -- its path: repos = { webapp = { verify = { … } } }.
    repos = nil,
    remote = "origin",
    -- Run before looking for an issue's branch ({remote}); false = none.
    fetch = { "git", "fetch", "--prune", "{remote}" },
    -- Branch name: {key} (ABC-12), {key_lower} (abc-12), {slug} (the summary
    -- in ascii-dashes, ≤ 40 chars), {type} (bug / story / task / …).
    branch = "{key_lower}",
    -- `gb` when the issue has a branch (any with its key, here or on the
    -- remote): check it out ({branch}, without "<remote>/"), then pull it
    -- when it is on the remote (false = no pull).
    checkout = { "git", "switch", "{branch}" },
    pull = { "git", "pull" },
    -- `gb` when it has none: what creates it, {branch} {key} {summary}
    -- {milestone} expanded — e.g. a script that also pushes and opens a
    -- merge request.
    create = { "git", "switch", "-c", "{branch}" },
    -- Before creating, ask for words to add to the branch's name (abc-12 →
    -- abc-12-login-form; none typed: the name as it is). Not asked when the
    -- template has {slug} — the name says it already; false = never.
    describe = true,
    env = nil,       -- extra environment for `create`, e.g. { DEBUG = "true" }
    -- Run `create` in a floating terminal, for a script that asks something
    -- (a milestone menu); false = in the background.
    terminal = false,
    -- {milestone}: a string, or function(issue) → string. nil = "".
    milestone = nil,
    -- After `create` succeeded:
    assign_me = true,  -- an unassigned issue goes to you
    -- status (or transition) name(s) to move a still-to-do issue to; a list:
    -- the first one its workflow offers from where it is. By tracker, each
    -- having its own statuses: { jira = { "In Progress" }, gitlab = "Doing" }
    -- (one not named: its issues stay where they are).
    transition = nil,
    -- A merge-request URL in the command's output (…/merge_requests/123)
    -- becomes a web link on the issue.
    mr_link = true,
    -- `gr` / `gc`: function(branch, issue) opening a review / the pipelines
    -- of the issue's branch; false = off.
    review = function(branch) require("review").open({ branch = branch }) end,
    cicd = function(branch) require("cicd").open_pipeline_browser({ branch = branch }) end,
    -- `gm`: function(branch, issue) merging the issue's branch — review.nvim's
    -- merge dialog for its merge request (your :ReviewMerge when there is
    -- one); false = off.
    merge_request = function(branch)
      if vim.fn.exists(":ReviewMerge") == 2 then return vim.cmd({ cmd = "ReviewMerge", args = { branch } }) end
      require("review.actions.merge_mr").run({ branch = branch })
    end,
    -- The remote's web address; nil = from its URL (ssh → https).
    web_url = nil,
    -- {commit_url}: a string ({web_url} {hash}) or function(web_url, hash).
    commit_url = function(web_url, hash)
      return web_url .. (web_url:find("^https://github%.com/") and "/commit/" or "/-/commit/") .. hash
    end,
    -- `gv`: hand an issue over for verification, see |tracker-verify|.
    verify = {
      -- What merges the checked-out issue branch and leaves the target
      -- branch checked out, {branch} {key} {summary} {target} expanded;
      -- nil = `gv` is off for tasks. E.g. { "git", "merge-branch" }.
      merge = nil,
      -- The branch merged into. nil = asked each time (<Tab> completes
      -- branch names); nothing typed = none named, the command merges where
      -- it does by itself. A name = always that one; false = never asked.
      -- It is the command's {target} — its last argument when `merge` has
      -- no such placeholder.
      target = nil,
      env = nil,         -- extra environment for `merge`
      terminal = false,  -- run `merge` in a floating terminal
      -- status (or transition) name(s), the first the workflow offers; or
      -- by tracker, as `git.transition`
      transition = nil,
      unassign = true,
      -- The comment drafted afterwards (an editor opens; closed, it stays as
      -- the issue's comment draft): a string with {placeholders} or
      -- function(ctx) → string; false = none.
      template = table.concat({
        "> [!INFO]",
        "> **Done:**",
        "> - {commits}",
        "",
        "> [!SUCCESS]",
        "> **Commit:** {commit} ({target})",
        "",
        "> [!NOTE]",
        "> **Documentation:**",
        "",
        "> [!WARNING]",
        "> **Watch out for:**",
      }, "\n"),
      -- Epics: no merge; the head of `branch` (on the remote) is named and
      -- the template is added to the description. nil = the remote's
      -- default branch (<remote>/HEAD: main, Production, …).
      epic = {
        branch = nil,
        transition = nil,
        template = table.concat({
          "> [!INFO]",
          "> **Features:**",
          "> - ",
          "",
          "> [!SUCCESS]",
          "> **Location:**",
          "> **Program:** {commit} ({branch})",
          "",
          "> [!NOTE]",
          "> **Changelog:**",
          "",
          "> [!WARNING]",
          "> **Watch out for:**",
        }, "\n"),
      },
    },
  },
  -- Per-category notification switches; see |tracker-notify|.
  notify = {
    enabled = true,
    actions = true, -- "ABC-1 → In Progress", "comment added", ...
    errors = true,  -- API / auth failures
  },
  status = {
    -- How long a fetched branch issue stays fresh for |tracker-status|.
    ttl = 300000,
  },
  debug = false,
}

---`over` on top of `base` (copies): tables merge key by key, but a
---non-empty list (and anything that isn't a table) replaces what it lands
---on, so a 3-word command doesn't keep the default's 4th word.
local function merge(base, over)
  if type(over) ~= "table" or (vim.islist(over) and next(over) ~= nil) or type(base) ~= "table" then
    return vim.deepcopy(over)
  end
  local out = vim.deepcopy(base)
  if vim.islist(out) and next(out) ~= nil then out = {} end
  for k, v in pairs(over) do out[k] = merge(out[k], v) end
  return out
end

local options = vim.deepcopy(defaults)
local user = {}

function M.setup(opts)
  user = vim.deepcopy(opts or {})
  options = merge(defaults, user)
end

function M.get()
  return options
end

---What setup() was given, without the defaults: tells "the user set
---`git.branch`" from "it is the default".
---@return table
function M.user()
  return user
end

---`git` options for the repository at `root`: its `git.repos` entry over
---the rest.
---@param root string|nil
---@return table
function M.git(root)
  local entry = root and require("tracker.boards").repo_entry({ repos = options.git.repos }, root)
  if not entry then return options.git end
  return merge(options.git, entry)
end

---Provider options: the provider module's defaults with the user's table on
---top. Lists (e.g. `queries`) are replaced, not merged, so a user list wins
---outright. `name` (the instance) and `type` (its provider module) are set.
---@param name string  instance name
---@return table
function M.provider(name)
  local providers = require("tracker.providers")
  local mod = providers.get(name)
  local own = options.providers[name] or {}
  local merged = vim.tbl_deep_extend("force", vim.deepcopy(mod.defaults or {}), own)
  -- tbl_deep_extend merges lists index by index; a user list must replace
  -- the default one instead (3 default queries + 1 user query ≠ 4 queries).
  for k, v in pairs(own) do
    if type(v) == "table" and vim.islist(v) then merged[k] = vim.deepcopy(v) end
  end
  merged.name = name
  merged.type = providers.type_of(name)
  return merged
end

return M
