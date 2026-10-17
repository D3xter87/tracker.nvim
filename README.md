# tracker.nvim

Issue tracker client for Neovim for **Jira Cloud**, **GitLab** and **GitHub** — side by side: your issues and saved searches, a single issue with its comments, the board, and the everyday actions (status, assignee, comments, editing, creating issues). A repository whose tasks live in Jira and whose issues live in GitLab or GitHub gets both in one window, a tab each (`1` / `2`).

- **Code only.** No commands, keymaps or site data are built in. Your config holds the base URL, project, queries, commands and keys. Tokens come from netrc or env.
- **Provider-agnostic.** Each tracker is a provider behind one interface: Jira Cloud (REST v3 + Agile 1.0), GitLab (REST v4; gitlab.com and self-managed, Free and Premium) and GitHub (REST; github.com and GitHub Enterprise). The same views and keys serve all of them; a key for something a tracker can't do isn't mapped there. Bitbucket fits the same slot.
- **Built to integrate.** The UI only uses the public Lua API (`require("tracker.api")`), and every change emits a `User` event. Other plugins and scripts can hook in without touching the UI.
- Only the system `curl` binary is used. No plenary, no CLI wrappers. Every request goes straight to the tracker's API. (Three programs are asked when they are there: `ssh -G` for the host behind an ssh alias of a git remote, and the tracker's own CLI — GitHub's `gh`, GitLab's `glab` — for its token when none is configured.)

## Install (lazy.nvim)

```lua
{
  "D3xter87/tracker.nvim",
  cmd = { "Tracker" },
  opts = {
    providers = {
      jira = { base_url = "https://<site>.atlassian.net", project = "ABC" },
    },
  },
  config = function(_, opts)
    require("tracker").setup(opts)
    vim.api.nvim_create_user_command("Tracker", function(a) require("tracker").open(a.args) end, {
      nargs = "?",
      complete = function(lead) return require("tracker").complete(lead, "keys") end,
    })
    vim.api.nvim_create_user_command("TrackerPaste", function() require("tracker").paste() end, {})
    vim.api.nvim_create_user_command("TrackerAttach", function() require("tracker").attach() end, {})
  end,
}
```

Auth goes in netrc (`%USERPROFILE%\_netrc` on Windows), using your Atlassian e-mail and an [API token](https://id.atlassian.com/manage-profile/security/api-tokens):

```
machine <site>.atlassian.net
  login you@example.com
  password <api-token>
```

Then run `:checkhealth tracker`.

## Several trackers: Jira, GitLab and GitHub

```lua
providers = {
  jira = { base_url = "https://<site>.atlassian.net", projects = { "ABC" } },
  gitlab = { base_url = "https://gitlab.com" },   -- or your own instance
  github = { base_url = "https://github.com" },   -- or GitHub Enterprise
},
```

GitLab and GitHub are the trackers that live with the code: a repository is on one of them, and only that one applies there. With all three configured the issues are always the second tab — ` 1 Jira  2 GitLab ` in a repository whose remote is on GitLab, ` 1 Jira  2 GitHub ` in one on GitHub.

GitLab needs no project in the config: in a repository whose git remote is on that host, the project is the remote's path (`group/sub/project`). Its token (scope `api`) comes from netrc — `machine gitlab.com login <anything> password <token>` — or `$TRACKER_GITLAB_TOKEN` — or, without one, the token GitLab's CLI is logged in with (`glab config get token --host <host>`; `glab = false` turns that off).

- **Tabs.** With both configured, the tracker window has a tab per provider — ` 1 Jira  2 GitLab ` in its title — and `1` / `2` switch between them in every view. Each tab keeps its own views: its query, its cursor, the issue it has open. A tab opened for the first time shows the kind of view you came from (list → its default list, board → its board). The order is Jira, then the repository trackers; `provider_order = { "gitlab", "jira" }` or `default_provider` change it, `repo_providers = { ["my-service"] = { "gitlab" } }` sets it per repository, and without Jira GitLab is `1`. `ui.tab_keys` names other keys or turns them off (`require("tracker").tab(2)` does the same). A digit typed inside a count still counts (`31j`); only a count that *starts* with a tab's digit (`2j`) is taken by the tab.
- **Which tracker a branch means.** `:Tracker` on `abc-123-fix` opens ABC-123 on the Jira tab, on `issue-1234-fix` (or `1234-fix`, `feature/1234-fix`) issue #1234 on the GitLab tab. Next to another tracker Jira only reads the project keys it was given (`projects` / `boards`) as its branches — otherwise every `fix-12` would be a Jira issue. `:Tracker ABC-12`, `:Tracker #34` and `:Tracker gitlab:#34` go to the key's tracker.
- **GitLab's branches.** `providers.gitlab.branch.patterns` are Lua patterns over the lower-cased branch with one capture, the issue number (first match wins; default: `123-fix`, `issue-123-fix`, `issue/123`, `feature/123-fix`, `feature/issue-123-fix`), and `branch.ignore` lists what never is one (`release-2`, `17-0-stable`). `gb` names a new branch by `branch.template` (default `{id}-{slug}`, e.g. `"issue-{id}-{slug}"` or `"issue-{id}-{slug_camel}"`). A template you set there is GitLab's own — Jira's branches keep `git.branch` — and only the repository's `git.repos[…].branch` goes before it; the default one gives way to a `git.branch` you set.
- **Status.** GitLab only knows open and closed, so the lists of the project's issue board are the workflow: Open → its label lists → Closed are the board's columns and the statuses to move between (`s`, `<` / `>`). An issue shows the right-most list whose label it carries; a transition swaps that label and closes or reopens. `board` picks another board than the first.
- **Queries** are filter lines: `assignee=@me labels=bug,ui order=updated_at login form` (`state`, `author`, `milestone`, `iteration`, `weight`, `type`, `not.labels=…`, `project=…`, `group=…`; bare words search the text). Defaults: `all` (the default list: `mine`, `open` and `closed`, one under another), `mine`, `open`, `closed`, `created`, `sprint`, `backlog`.
- **Closed issues** have a section of their own under the open ones: the default list ends with `closed`, the 50 most recently updated closed issues under their own header (`50+ issues` when there are more), so they can be browsed (`]]` jumps there, `<Tab>` folds it) without mixing with the open ones. It is a saved query like any other — `{ name = "closed", query = "state=closed order=updated_at", limit = 50 }`, named in `sections`; a `queries` list of your own replaces the defaults, so add it there too.
- **Sprints and points.** `sprints = "auto"` uses iterations where the licence has them (listed, filtered, issues moved between them; they are created and closed in GitLab) and milestones otherwise (create, edit, close, move issues); `"milestone"` forces those, `false` turns the sprint views off when milestones are releases. Story points are the issue weight (Premium). What the licence offers is found out once per project (`tier = "free"` / `"premium"` skips the probe). `priority_labels = { "priority::high", … }` makes those labels the priority.
- **Text** is GitLab Flavored Markdown as it is. Callouts are saved as GitLab alerts (`[!INFO]` → `[!NOTE]`), mentions are `@username`, and an `(upload:…)` line is uploaded to the project and becomes GitLab's own link; `U` uploads files and posts them as a comment.
- **The issue view is GitLab's own.** Its rows are what GitLab's sidebar has — Status, Type, Assignee(s), Author, Labels, Milestone, Due date, Time (estimate / spent), Confidential, and once set Start date, Locked, Subscribed, the task-list count and the reactions — and `e` / `E` edit them: a milestone and the labels are picked from the project's own (labels in their colours; the board's list labels and the priority labels stay out of it, so an edit never moves the issue), a date is typed, time is `3h 30m`, the flags toggle. Nothing of Jira's that GitLab has no word for is shown (story points, reporter, epic link on Free).
- **Discussion.** Comments are threads: a reply (`R`) goes into the thread of the comment under the cursor and shows under it (`↳`). `+` reacts with an emoji to the comment under the cursor (elsewhere to the issue) and takes your reaction back; `H` shows the history — label, state, milestone and other changes GitLab noted — between the comments.
- **Merge requests.** An issue lists the merge requests that name it (`!12 [merged] title  branch → target`, `· closes it` when merging closes the issue): `<CR>` / `o` open one in the browser, `gr` / `gc` on its row review it / show its pipelines. `gm` on a row opens review.nvim's merge dialog for it. `e` on the section's header opens the merge request of the issue's branch, or creates one (asks first; the branch must be pushed) as a draft into the default branch that says `Related to #12` — `merge_request = { draft = true, closes = false, target = nil }`; `closes = true` writes `Closes #12` instead, for teams that don't verify after the merge. A merge request your `git.create` script opened gets `Related to #12` added to its description when it doesn't name the issue (`git.mr_link`, on by default; branches like `issue-12-fix` aren't tied to the issue by GitLab itself).
- **Tasks.** Where the instance's GraphQL API has work items, the tasks under an issue are its sub-tasks: a `Tasks` section, `S` creates one, a task shows its `Parent` (`e` changes it, `gp` opens it) and `M` → Parent… moves it. `M` → Project… moves an issue to another project (it gets a new key there). `work_items = false` never asks GraphQL.
- **What the licence adds.** Free: everything above. Premium / Ultimate (self-managed or gitlab.com), found out by itself: several assignees (`a` adds / removes one, `A` only you), Weight as the points, Iteration (picked, and the sprint views move issues between iterations), the Epic an issue is in (shown; `gp` opens it in the browser), Health status, `blocks` links. Those parts are written against GitLab's documentation and tested against recorded answers only — expect rough edges on the first real use.
- Not there: epics as rows of a list and the timeline, creating / closing iterations, changing an issue's epic, archiving, web links. A second instance is `work = { type = "gitlab", base_url = "https://git.corp.example" }` (token: `$TRACKER_WORK_TOKEN`).

### GitHub

GitHub needs no project either: in a repository whose git remote is on github.com (also through an ssh alias such as `git@github-work:owner/repo`, found with `ssh -G`), the project is `owner/repo`. Its token is a netrc entry (`machine github.com login <anything> password <token>`), `$TRACKER_GITHUB_TOKEN` — or, without one, the token GitHub's CLI is logged in with (`gh auth token`; `gh = false` turns that off).

- **Keys and branches** are GitLab's: `#123`, `owner/repo#123`, an issue's address; `123-fix`, `issue-123-fix`, `feature/123-fix` (`branch.patterns` / `ignore` / `template`).
- **Status.** Open or closed, and why it was closed: `s` offers *Close as completed*, *Close as not planned* and *Reopen*.
- **Queries** are the same filter lines: `assignee=@me labels=bug,ui order=updated login form` (`state`, `author`, `mentioned`, `milestone`, `type`, `since`, `not.labels=…`, `project=owner/repo`). The repository's issue list answers them (pull requests left out); text, `not.…` and a milestone by its title go to GitHub's search. Defaults: `all` (`mine`, `open`, `closed`), `mine`, `open`, `closed`, `created`.
- **The issue view** shows Status, Type, Assignees (several), Author, Labels (picked from the repository's, in their colours), Milestone, and once set Locked, the sub-issue count and the reactions. People are known by their login.
- **Discussion.** Comments are a flat list. `+` gives one of GitHub's eight reactions and takes yours back; `H` shows the timeline (labels, assignees, milestones, closing, mentions) between the comments.
- Not there: boards (Projects), sprints, points, priorities, sub-issues as rows, an issue's pull requests, links, deleting an issue, uploading files (GitHub's API takes none — a text with an `(upload:…)` line is refused).

Every API call takes the tracker by name (`{ provider = "gitlab" }`) and every event carries `data.provider`, so a hook on one tracker can act on the other.

## Views

One window holds a stack of views: lists, issue, board and editor. `open()` without a key (`:Tracker` on a branch like `abc-123-fix`) opens the branch's issue on top of its board (`ui.issue_base = "search"`: the default query; `false`: the issue alone), so going back lands on its card / row. It is a float by default; `ui.layout = "split"`, `"vsplit"` or `"tab"` opens it as a split of the current window or in a new tab page instead. There is one tracker window per tab page: opening a view from a tab that has none starts another, independent one (with `"tab"`, a tracker tab per project tab — each keeps the `:tcd` of the tab it came from, so it resolves that repository's boards), while opening one from the tracker's own tab stacks it there. `q`, `<Esc>`, `<BS>` and `<C-o>` go back one view and close the window only from the first one; `h` goes back only when there is somewhere to go, `l` opens the issue under the cursor. `Q` closes the window from anywhere (free mode and the floats over it included), and `?` shows the keys of the current view. In lists `j`/`k` move between issue rows, centred. After a view scrolled it is drawn afresh (`ui.redraw`: `"auto"` is a full `:redraw!` inside tmux on Windows, where tmux drops single characters from lines while rows move, and a window redraw elsewhere). Views refresh when you come back to them, and the list and the board reload after each action in them — repeated a few times (1, 2, 3, 5 s; "syncing…" in the title) while Jira's search index still shows the old state.

- **List**: laid out like Jira's backlog. Each row has a type icon, key, priority icon, summary and its labels (`#tag`), plus the epic as a chip in its Jira colour, story points (on parents `closed/own`: points of finished or rejected sub-tasks over the story's own estimate, highlighted when the sum exceeds it), assignee and status. Sub-tasks form a foldable sub-list under their parent (`<Tab>`/`za`, `zR`/`zM`). `K` previews the description and details in a float. Other keys: `e` title · `E` field menu · `S` story points · `L` labels · `A` assign me / unassign me (toggle) · `m` mark several, and `s` / `a` / `A` / `S` / `L` / `E` then edit all the marked issues at once (one question, the same value for each; the marks stay for the next edit) · `V` select rows: the keys that act on marked issues (`s` `a` `A` `S` `L` `E` `M` `d` `D`) act on the selection instead, `m` marks it · `y` / `Y` copy the key / URL — of every selected or marked issue, one per line · `p`/`P` put the marked below / above (rank) · `M` move to sprint / backlog / epic / parent, or make a standard issue a sub-task of another (Jira: its bulk move, asks first) · `d` archive · `D` delete (both ask first) · `s` status · `a` assign · `c` comment · a red ⊘ before the summary = blocked by an open issue (also on board cards) · `n` new · `gb` branch: check out + pull (local / remote), else create (+ MR via your script) · `gr` review / `gc` pipelines of its branch (review.nvim / cicd.nvim by default) · `gm` merge its branch (review.nvim's merge dialog) · `gv` hand over for verification · `U` upload files (yazi) · `C` clone (fields, description as is, sub-tasks, a "clones" link; the summary in a popup) · `f` quick filters (epic / assignee / type / status / label, multi-select incl. "No epic"; "Open a whole epic…" lists all its children) · `F` group by epic / assignee / status (section headers with issue count and `closed/total` points, foldable) · `]]`/`[[` next / previous section or group header · `/` text filter (`<Esc>` clears the `/` filter, then the `f` filters, then the marks, and only then goes back) · `J` switch query · `o` browser
- **Issue**: sections like review.nvim's Info panel. `j`/`k` jump between sections (each field, the description, attachments, sub-tasks, links, comments) and `e` edits the one under the cursor: summary, priority, story points, labels, epic (including "+ New epic…"), assignee, reporter, description, your comment. `E` opens a field menu, `V` copies the section's content, `v` switches to free movement and selection (`Esc`/`q` back). A Links section groups linked issues by relation ("blocks", "is blocked by", "clones", …): `e` on it adds a link (relation, then an issue from this session or a search), `D` on a link removes it, `<CR>` opens it. `e` on Attachments uploads files picked in yazi and `D` on one deletes it. `R` reply · `D` on your comment deletes it (asks first; elsewhere it deletes the issue) · `C` clone · `S` sub-task · `gb` `gr` `gc` `gm` `gv` as in lists · `gp` parent · where the tracker has them (GitLab): `+` react · `H` history
- **Board**: `<`/`>` move a card to the previous / next column · `m` only mine · `B` backlog · `S` sprints
- **Sprints**: active, future and (folded) closed sprints with dates and goals. `<CR>` lists a sprint's issues · `n` new sprint (pre-filled: next number, starts where the last one ends, the board's usual length) · `e` edit · `s` start · `C` complete (open issues go to the next future sprint, created when there is none). The form is a popup (`Name`, `Start`, `Duration`, `End`, `Goal`). End follows Start + Duration as you type.
- **Timeline**: like Jira's Timeline. Each epic is a bar from Start date to Due date, filled by progress (█ done ▓ in progress ░ to do, plus a %). `<Tab>` unfolds its issues. A missing date comes from the sprint (an epic spans its issues), and such a bar is drawn dimmed. `<`/`>` move a bar by a week and `[`/`]` move only its end; the change is saved once you stop pressing. `e` edits both dates · `H`/`L` scroll · `t` today · `+`/`-` zoom days / weeks / months · `d` adds epics done in the last 90 days
- **Editor**: a popup with review.nvim-style keys. `<C-s>` (or `<CR>` in normal mode) submits, and `<Esc>`/`q` closes without asking. On failure it stays open and keeps your text. A comment, reply, comment edit or description closed unsent stays as a draft for the session and comes back when you open it again.
- **Images**: with [snacks.nvim](https://github.com/folke/snacks.nvim)'s image module and a Kitty-graphics terminal, images in descriptions and comments are drawn inline. An image that is only attached to the issue (embedded nowhere) is drawn in the Attachments section, right under the description. `<CR>` on an attachment opens it.

Default saved queries are `mine`, `sprint` and `backlog`. The last two are the active sprint and backlog of `board`, with the same issues in the same rank order as in Jira.

Descriptions and comments are converted between Jira's ADF and Markdown, and the conversion is checked against real Jira Cloud content. Jira panels become callouts (`> [!INFO]`, `[!NOTE]`, `[!SUCCESS]`, `[!WARNING]`, `[!ERROR]`), which render-markdown.nvim draws in colour. In the editor `<C-v>` pastes what the clipboard holds — an image (a screenshot), the files copied in a file manager, a file's path — as `(upload:…)` lines. They are uploaded on submit and embedded like Jira's editor does: images inline, other files as file cards — also inside a panel or quote (`> ![…](upload:…)`). `require("tracker").paste()` does the same from any window and `attach()` picks the files in yazi: in the editor they become such lines, in a list, board or issue view they go to the issue under the cursor, anywhere else to the current branch's issue after a yes / no. Emoji show as characters (✅ for Atlassian's `:check_mark:`), mentions are written `[@Name](mention:<accountId>)` and smart links `<https://…>`. Comments are listed newest first. Images and attachments appear as `[attachment: name](adf:N)` lines. Keep such a line and the file survives the edit. Only elements Markdown can't carry (panels, status lozenges, colours) make the editor ask before saving.

## Branches and review.nvim

`gb` (list or issue) checks out the issue's branch when it exists, locally or on the remote (any branch with its key, after a fetch), and pulls it. Otherwise it creates it (`abc-123` by default; a GitLab issue's by `providers.gitlab.branch.template`, e.g. `issue-12`) in the current repository, after asking for words to add to the name: `login form` gives `abc-123-login-form`, nothing typed leaves it as it is (not asked when the template has `{slug}`, or with `git.describe = false`). `git.create` can point it at a script that also pushes and opens a merge request. Afterwards an unassigned issue goes to you, a to-do issue moves to the first configured status its workflow offers (`git.transition`; by tracker when their statuses differ: `{ jira = { "In Progress" } }`), and the MR URL from the script's output can become a web link on the issue. [review.nvim](https://github.com/D3xter87/review.nvim) shows the issue of an MR's branch in its Info panel. `gr` and `gc` call `git.review` / `git.cicd` with the issue's branch. By default they open review.nvim and [cicd.nvim](https://github.com/D3xter87/cicd.nvim)'s pipelines. `gm` calls `git.merge_request` the same way: by default review.nvim's merge dialog for the branch's merge request (your `:ReviewMerge <branch>`).

The plugin holds only defaults here. The remote, the fetch / checkout / pull / create / merge commands, the integrations, statuses and templates are all `git` options. `git.repos` overrides any of them for one repository, by directory name or path.

`gv` hands an issue over for verification. On its branch it runs `git.verify.merge` (a script that merges the branch into e.g. Develop and leaves that checked out), after asking into which branch: a name (`<Tab>` completes) goes to the command as its `{target}` or last argument (`git merge-branch Production`), nothing typed lets the command merge where it does by itself; `git.verify.target` fixes the branch or turns the question off. If the branch is already merged (a conflict you resolved by hand), only the rest happens. Elsewhere it offers to switch to the branch first. Then the issue moves to the first of `git.verify.transition` its workflow offers and is unassigned, and the comment editor opens with `git.verify.template` filled in: the new commits of the branch as a list, the head of Develop as a link, and the panels your team fills. Closed unsent, it stays as the issue's comment draft. On an epic there is no merge. `gv` names the head of `git.verify.epic.branch` (default: the remote's default branch, e.g. Production) and adds `epic.template` to the description. See `:help tracker-verify`.

```lua
git = {
  verify = {
    merge = { "git", "merge-branch" }, terminal = true,
    transition = { "In Verification" },
    template = "> [!INFO]\n> **Done:**\n> - {commits}\n\n> [!SUCCESS]\n> **Commit:** {commit} ({target})",
    epic = { transition = { "Verification" } }, -- branch = nil: <remote>/HEAD
  },
  repos = {
    backend = { verify = { epic = { branch = "Production" } } }, -- directory name
    ["~/work/web"] = { remote = "upstream", review = false },     -- or path
  },
},
```

## Several boards

One provider can serve several boards, and each git repository picks the ones it works with:

```lua
jira = {
  base_url = "https://<site>.atlassian.net",
  project = "ABC", board = 12,              -- outside the repositories below
  boards = {
    ABC = { board = 12 },                    -- project defaults to the name
    XYZ = { project = "XYZ", board = 34, default_query = "project = XYZ AND assignee = currentUser()" },
  },
  repos = {
    ["web-app"] = { "ABC", "XYZ" },          -- directory name of the repository
    ["~/work/api"] = { "XYZ" },              -- or its path
  },
}
```

In `web-app` the branch `abc-123` opens ABC-123 and `xyz-45` opens XYZ-45. A branch with no key of the repository's boards opens the default query (`default_query`, else the first saved one). Board, sprints, backlog, timeline, new issues and `{project}` in queries use the repository's first board. The board view lets you pick when it has several, and the queries of boards with `queries` of their own are listed as `XYZ/sprint`. A board's `tags` (default `{ project }`) are the key prefixes it owns in branch names.

Queries can span the boards and be made of other queries. Each part gets its own foldable header:

```lua
queries = {
  { name = "all", sections = { "mine", "sprints", "backlogs" } },  -- first = default
  { name = "mine", jql = "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC" },
  { name = "sprints", sprints = true },   -- every active sprint of the repository's boards, one section each
  { name = "backlogs", backlogs = true }, -- the backlog of each board
},
```

## API & events

```lua
local tracker = require("tracker.api")
tracker.current_issue_key()                       -- "ABC-12" from branch "abc-12-fix"
tracker.branch_issue()                            -- { key = "#34", provider = "gitlab" } from "issue-34-fix"
tracker.transition("ABC-12", "Done", function(t, err) end)
tracker.comment("ABC-12", "**Deployed** to staging", function(c, err) end)
tracker.comment("#34", "see ABC-12", function(c, err) end, { provider = "gitlab" })

vim.api.nvim_create_autocmd("User", {
  pattern = "TrackerTransitioned",
  callback = function(ev) print(ev.data.key, ev.data.status.name) end,
})
```

`require("tracker.status")` exposes the current branch's issue for statuslines. The full reference is in `:help tracker`.

In the editor, `:` and two letters (`:thu`) suggest emoji like Jira's editor does (nvim-cmp, else `<C-x><C-u>`). A picked or typed emoji is saved as a real Jira emoji.

## Credits

Emoji names come from [gemoji](https://github.com/github/gemoji), Copyright (c) 2019 GitHub, Inc., MIT License — the full notice is in [`lua/tracker/data/LICENSE-gemoji`](lua/tracker/data/LICENSE-gemoji). `scripts/gen_emoji.lua` regenerates `lua/tracker/data/emoji.lua`. tracker.nvim itself is MIT licensed, see [LICENSE](LICENSE).

## Tests

```
nvim -l tests/run.lua [filter]
```

The tests cover the ADF ↔ Markdown conversion, the Jira, GitLab and GitHub providers against a stubbed transport, the issue-key and branch rules, which providers a repository works with, and the API events. They also run headless UI flows on in-memory providers, the provider tabs included. Nothing in the suite touches the network.
