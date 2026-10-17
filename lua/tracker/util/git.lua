-- Git helpers: the issue key a branch belongs to, the branches of an issue,
-- what a merge brought in.

local M = {}

---`git <args>` in `cwd`, waited for.
---@param args string[]
---@param cwd string|nil
---@return integer code  -1 when git couldn't run
---@return string out    trimmed stdout (with stderr when it failed)
function M.run(args, cwd)
  local ok, res = pcall(function()
    return vim.system(vim.list_extend({ "git" }, args), { cwd = cwd, text = true }):wait(10000)
  end)
  if not ok or not res then return -1, "" end
  local out = vim.trim(res.stdout or "")
  if res.code ~= 0 and res.stderr and res.stderr ~= "" then out = vim.trim(out .. "\n" .. res.stderr) end
  return res.code, out
end

---Lines of a successful `git <args>`; {} on a failure.
local function lines(args, cwd)
  local code, out = M.run(args, cwd)
  if code ~= 0 or out == "" then return {} end
  return vim.split(out, "\n", { plain = true })
end

---@param cwd string|nil
---@return string|nil branch  nil outside a repo or on a detached HEAD
function M.current_branch(cwd)
  local ok, res = pcall(function()
    return vim.system({ "git", "rev-parse", "--abbrev-ref", "HEAD" }, { cwd = cwd, text = true }):wait(2000)
  end)
  if not ok or not res or res.code ~= 0 then return nil end
  local branch = vim.trim(res.stdout or "")
  if branch == "" or branch == "HEAD" then return nil end
  return branch
end

---Top directory of the repository `cwd` is in.
---@return string|nil
function M.root(cwd)
  local ok, res = pcall(function()
    return vim.system({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd, text = true }):wait(2000)
  end)
  if not ok or not res or res.code ~= 0 then return nil end
  local root = vim.trim(res.stdout or "")
  return root ~= "" and root or nil
end

---A command's program, runnable by vim.system. On Windows `bash` / `sh`
---become Git for Windows' own when they aren't on PATH (Neovim usually only
---has Git\cmd there) or are WSL's launcher, which can't run Windows paths.
---@param prog string
---@return string
function M.program(prog)
  if vim.fn.has("win32") == 0 or (prog ~= "bash" and prog ~= "sh") then return prog end
  local found = vim.fn.exepath(prog):lower():gsub("\\", "/")
  if found ~= "" and not found:find("/windows/system32/", 1, true) and not found:find("/windowsapps/", 1, true) then
    return prog
  end
  local ok, res = pcall(function()
    return vim.system({ "git", "--exec-path" }, { text = true }):wait(2000)
  end)
  if not ok or not res or res.code ~= 0 then return prog end
  -- <Git>/mingw64/libexec/git-core → <Git>
  local top = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(vim.trim(res.stdout or "")))))
  for _, dir in ipairs({ "/bin/", "/usr/bin/" }) do
    local exe = top .. dir .. prog .. ".exe"
    if vim.fn.executable(exe) == 1 then return exe end
  end
  return prog
end

-- Latin letters with diacritics (U+00C0 – U+017F, lower case) → ascii.
local ASCII = {}
for ascii, letters in pairs({
  a = "àáâãäåāăą", c = "çćĉċč", d = "ðďđ", e = "èéêëēĕėęě", g = "ĝğġģ", h = "ĥħ",
  i = "ìíîïĩīĭįı", j = "ĵ", k = "ķ", l = "ĺļľŀł", n = "ñńņňŉ", o = "òóôõöøōŏő",
  r = "ŕŗř", s = "śŝşšſ", t = "ţťŧ", u = "ùúûüũūŭůűų", w = "ŵ", y = "ýÿŷ", z = "źżž",
  ae = "æ", oe = "œ", ss = "ß", th = "þ", ij = "ĳ",
}) do
  for letter in letters:gmatch("[\195-\197][\128-\191]") do ASCII[letter] = ascii end
end

---A summary as a branch-safe slug: lower-case ascii, words joined by "-",
---at most `max` characters, cut at a word boundary ("Login form: ACME &
---Partners" → "login-form-acme-partners").
---@param s string
---@param max integer|nil  default 40
---@return string
function M.slug(s, max)
  max = max or 40
  -- two-byte UTF-8 letters: Latin ones with diacritics to ascii ("Crème
  -- brûlée" → "creme-brulee"), the rest dropped
  s = vim.fn.tolower(s or ""):gsub("[\195-\197][\128-\191]", function(c) return ASCII[c] or "" end)
  s = s:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if #s > max then
    s = s:sub(1, max)
    s = s:match("^(.*)%-[^%-]*$") or s
  end
  return s
end

---A slug in camelCase ("login-form-acme" → "loginFormAcme").
---@param slug string
---@return string
function M.camel(slug)
  return (slug:gsub("%-(%w)", function(c) return c:upper() end))
end

---Branch name for an issue from a template ({key} {key_lower} {id} {slug}
---{slug_camel} {type}). `vars` (the provider's, see tracker.keys
---branch_vars) replace or add values: a tracker with `#123` keys gives
---{key} = {id} = "123".
---@param template string
---@param issue { key: string, summary: string?, type: { name: string? }? }
---@param vars table<string, string>|nil
---@return string
function M.branch_name(template, issue, vars)
  local slug = M.slug(issue.summary or "")
  local vals = {
    key = issue.key,
    key_lower = issue.key:lower(),
    id = issue.key:match("(%d+)$") or issue.key,
    slug = slug,
    slug_camel = M.camel(slug),
    type = M.slug(issue.type and issue.type.name or "", 20),
  }
  for k, v in pairs(vars or {}) do vals[k] = v end
  local out = template:gsub("{([%w_]+)}", function(k) return vals[k] end)
  return (out:gsub("%-+$", ""))
end

---Extract an issue key from a branch name. The branch is upper-cased first so
---`abc-123-feat` and `feature/ABC-123` both give ABC-123. With a project
---list, only keys of those projects count — this keeps `release-2` from
---reading as an issue.
---@param branch string|nil
---@param pattern string        Lua pattern, see config.issue_key_pattern
---@param projects string[]|nil allowed project keys
---@return string|nil
function M.issue_key(branch, pattern, projects)
  if not branch or branch == "" then return nil end
  local upper = branch:upper()
  local allowed
  if projects and #projects > 0 then
    allowed = {}
    for _, p in ipairs(projects) do allowed[p:upper()] = true end
  end
  for key in upper:gmatch(pattern) do
    local project = key:match("^(.-)%-%d+$")
    if not allowed or allowed[project] then
      return key
    end
  end
  return nil
end

---Whether `branch` names issue `key` anywhere (`feature/ABC-1-x`, `abc-1`;
---`abc-12` is not ABC-1).
---@param branch string|nil
---@param key string
---@param pattern string  see config.issue_key_pattern
---@return boolean
function M.has_key(branch, key, pattern)
  for k in (branch or ""):upper():gmatch(pattern) do
    if k == key:upper() then return true end
  end
  return false
end

---Whether the repository has a remote called `remote`.
function M.has_remote(root, remote)
  return vim.tbl_contains(lines({ "remote" }, root), remote)
end

---@class TrackerBranchRef
---@field name string        without "<remote>/"
---@field has_local boolean
---@field has_remote boolean  <remote>/<name> exists

---The local and `remote` branches of issue `key`: `preferred` (the
---configured name) first, then local ones, then by name.
---@param root string
---@param key string
---@param pattern string|fun(branch: string): boolean  the key pattern, or what tells a branch of the issue
---@param preferred string|nil
---@param remote string
---@return TrackerBranchRef[]
function M.issue_branches(root, key, pattern, preferred, remote)
  local by_name, list = {}, {}
  local prefix = "refs/remotes/" .. remote .. "/"
  local names = type(pattern) == "function" and pattern or function(b) return M.has_key(b, key, pattern) end
  for _, ref in ipairs(lines({ "for-each-ref", "--format=%(refname)", "refs/heads", prefix }, root)) do
    local name, remote_ref = ref:match("^refs/heads/(.+)$"), false
    if not name and vim.startswith(ref, prefix) then name, remote_ref = ref:sub(#prefix + 1), true end
    if name and name ~= "HEAD" and names(name) then
      local b = by_name[name]
      if not b then
        b = { name = name, has_local = false, has_remote = false }
        by_name[name] = b
        table.insert(list, b)
      end
      if remote_ref then b.has_remote = true else b.has_local = true end
    end
  end
  table.sort(list, function(a, b)
    if (a.name == preferred) ~= (b.name == preferred) then return a.name == preferred end
    if a.has_local ~= b.has_local then return a.has_local end
    return a.name < b.name
  end)
  return list
end

---The branch <remote>/HEAD points at: the remote's default branch.
---@return string|nil
function M.remote_head(root, remote)
  local code, out = M.run({ "symbolic-ref", "--short", "refs/remotes/" .. remote .. "/HEAD" }, root)
  return code == 0 and vim.startswith(out, remote .. "/") and out:sub(#remote + 2) or nil
end

---Full hash of a commit-ish, nil when it doesn't name a commit.
---@return string|nil
function M.rev(root, ref)
  local code, out = M.run({ "rev-parse", "--verify", "--quiet", ref .. "^{commit}" }, root)
  return code == 0 and out ~= "" and out or nil
end

---@return string|nil
function M.short(root, hash)
  local code, out = M.run({ "rev-parse", "--short", hash }, root)
  return code == 0 and out or nil
end

---Whether commit `a` is reachable from `b`.
function M.is_ancestor(root, a, b)
  return (M.run({ "merge-base", "--is-ancestor", a, b }, root)) == 0
end

---Whether `commit` lies on the first-parent line of `head` (committed or
---fast-forwarded there, not brought in by a merge).
function M.on_first_parent(root, commit, head)
  return vim.tbl_contains(lines({ "rev-list", "--first-parent", "--max-count=5000", head }, root), commit)
end

---Whether the commits `tip` has and `head` lacks (merges left out) are all
---in `head` as the same changes under other hashes — cherry-picked, rebased,
---a fast-forward its merge command amended. False when there are none.
function M.copied_into(root, tip, head)
  local code, own = M.run({ "rev-list", "--no-merges", "--count", head .. ".." .. tip }, root)
  if code ~= 0 or (tonumber(own) or 0) == 0 then return false end
  local c, left = M.run({ "rev-list", "--no-merges", "--cherry-pick", "--right-only", head .. "..." .. tip }, root)
  return c == 0 and left == ""
end

---Uncommitted changes to tracked files.
function M.dirty(root)
  local code, out = M.run({ "status", "--porcelain", "--untracked-files=no" }, root)
  return code == 0 and out ~= ""
end

---Commits of HEAD its upstream lacks; nil without an upstream.
---@return integer|nil
function M.unpushed(root)
  local code, out = M.run({ "rev-list", "--count", "@{u}..HEAD" }, root)
  return code == 0 and tonumber(out) or nil
end

---Subjects (newest first, merges left out) of `include` minus `exclude`
---(revisions, or `--` options such as `--branches`).
---@param include string
---@param exclude string[]
---@return string[]
function M.subjects(root, include, exclude)
  local args = { "log", "--no-merges", "--format=%s", include }
  if #exclude > 0 then
    table.insert(args, "--not")
    vim.list_extend(args, exclude)
  end
  return lines(args, root)
end

---Subjects of the commits HEAD (branch `branch`) has and no other local or
---remote branch: what merging it would bring in.
---@return string[]
function M.own_subjects(root, branch, remote)
  return M.subjects(root, "HEAD", {
    "--exclude=refs/heads/" .. branch, "--exclude=refs/remotes/" .. remote .. "/" .. branch, "--branches", "--remotes",
  })
end

---Subjects `tip` brought into HEAD by the oldest merge that took it in; {}
---when a fast-forward did (or it isn't in HEAD).
---@param exclude string[]  more revisions to leave out
---@return string[]
function M.merged_subjects(root, tip, exclude)
  local merges = lines({ "rev-list", "--merges", "--ancestry-path", "--reverse", tip .. "..HEAD" }, root)
  if not merges[1] then return {} end
  return M.subjects(root, tip, vim.list_extend({ merges[1] .. "^1" }, exclude))
end

---Host and path of a remote URL (`git@host:g/p.git`, `host:g/p`,
---`ssh://git@host:22/g/p` and `https://user@host/g/p.git` → host, `g/p`).
---`host` is lower-case; `written` is the host as the URL has it.
---@param url string|nil
---@return { host: string, path: string, written: string }|nil
function M.parse_remote(url)
  if not url or url == "" then return nil end
  url = vim.trim(url):gsub("/+$", ""):gsub("%.git$", ""):gsub("/+$", "")
  local host, path = url:match("^%w[%w+.-]*://[^/]-@?([^/@:]+)[:%d]*/(.+)$")
  if not host then host, path = url:match("^[^@/]+@([^:/]+):(.+)$") end
  -- scp style without a user (`host:group/project`); not a Windows path (`C:/…`)
  if not host and not url:match("^%a:[/\\]") then host, path = url:match("^([%w.-]+%.[%w.-]+):(.+)$") end
  if not host then return nil end
  return { host = host:lower(), path = (path:gsub("^/+", "")), written = host }
end

---Host and path of `remote`'s URL; nil when the repository has no such remote.
---@return { host: string, path: string, written: string }|nil
function M.remote_info(root, remote)
  local code, url = M.run({ "remote", "get-url", remote }, root)
  if code ~= 0 then return nil end
  return M.parse_remote(url)
end

---@type table<string, string|false>  host of a remote → what ssh connects to
local ssh_hosts = {}

---The host ssh really connects to for `host`, lower-case: a remote like
---`git@work-github:owner/repo` names a `Host` of ~/.ssh/config, and
---`ssh -G` says its HostName. Nil when ssh has nothing else for it (or
---isn't there). Asked once per host — as the remote writes it: ssh tells
---`Host Work` from `Host work`.
---@param host string|nil
---@return string|nil
function M.ssh_hostname(host)
  -- only what can be a host name goes on a command line
  if type(host) ~= "string" or not host:match("^%w[%w.-]*$") then return nil end
  if ssh_hosts[host] == nil then
    local found = false
    if vim.fn.executable("ssh") == 1 then
      local ok, res = pcall(function()
        return vim.system({ "ssh", "-G", host }, { text = true }):wait(3000)
      end)
      if ok and res and res.code == 0 then
        local name = ("\n" .. (res.stdout or "")):match("\n[Hh]ost[Nn]ame%s+(%S+)")
        if name and name:lower() ~= host:lower() then found = name:lower() end
      end
    end
    ssh_hosts[host] = found
  end
  return ssh_hosts[host] or nil
end

---Web address of `remote` (`git@host:g/p.git`, `ssh://git@host:22/g/p` and
---`https://user@host/g/p.git` → `https://host/g/p`).
---@return string|nil
function M.web_url(root, remote)
  local info = M.remote_info(root, remote)
  if not info then return nil end
  return "https://" .. info.host .. "/" .. info.path
end
return M
