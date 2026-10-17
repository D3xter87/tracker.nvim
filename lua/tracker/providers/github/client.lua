-- GitHub transport: the REST API (github.com, GitHub Enterprise), token
-- auth, JSON in/out, GitHub's error format and its `Link` pagination.

local http = require("tracker.http.client")
local auth = require("tracker.http.auth")

local M = {}

---@param pcfg table
---@return string base URL without trailing slash ("" when unset)
function M.base_url(pcfg)
  return ((pcfg.base_url or ""):gsub("/+$", ""))
end

---Where the REST API is: `api_url` when set; api.github.com for github.com,
---api.<name>.ghe.com for GitHub Enterprise Cloud with data residency,
---<base>/api/v3 on a GitHub Enterprise Server.
---@return string
function M.api_url(pcfg)
  if type(pcfg.api_url) == "string" and pcfg.api_url ~= "" then return (pcfg.api_url:gsub("/+$", "")) end
  local base = M.base_url(pcfg)
  local scheme, host = base:match("^(%a[%w+.-]*)://([^/]+)$")
  host = host and host:lower() or ""
  if host == "github.com" or host == "www.github.com" then return "https://api.github.com" end
  if host:match("%.ghe%.com$") then return scheme .. "://api." .. host end
  return base .. "/api/v3"
end

---`/repos/<owner>/<repo>`.
---@param project string  "owner/repo"
---@return string
function M.repo_path(project)
  local owner, repo = tostring(project):match("^([^/]+)/(.+)$")
  if not owner then return "/repos/" .. http.uri_encode(tostring(project)) end
  return "/repos/" .. http.uri_encode(owner) .. "/" .. http.uri_encode(repo)
end

---GitHub answers `{ message = "…", errors = { { resource, field, code,
---message? } } }`.
local function describe(res)
  local data = http.decode_json(res.body)
  local parts = {}
  if type(data) == "table" then
    if type(data.message) == "string" and data.message ~= "" then table.insert(parts, data.message) end
    for _, e in ipairs(type(data.errors) == "table" and data.errors or {}) do
      if type(e) == "string" then
        table.insert(parts, e)
      elseif type(e) == "table" then
        table.insert(parts, e.message or table.concat(vim.tbl_filter(function(v) return v ~= nil end,
          { e.resource, e.field, e.code }), " "))
      end
    end
  end
  if #parts > 0 then return res.err .. " — " .. table.concat(parts, "; ") end
  return res.err
end

---GitHub's CLI, asked for the token it is logged in with for `host`.
---@return TrackerCliSpec
local function gh(pcfg, host)
  local fallback
  if vim.fn.has("win32") == 1 then
    fallback = { (vim.env.ProgramFiles or "C:\\Program Files") .. "\\GitHub CLI\\gh.exe" }
  end
  return { name = "gh", setting = pcfg.gh, args = { "auth", "token", "--hostname", host }, fallback = fallback }
end

---The token and where it came from: the config, netrc, the environment (see
---tracker.http.auth) — and, when none of them has one, GitHub's CLI.
---@return TrackerCredentials|nil, string|nil err
function M.credentials(pcfg)
  local creds, err = auth.credentials(pcfg.name or "github", vim.tbl_extend("keep", { auth = pcfg.auth or "bearer" }, pcfg))
  if creds then return creds end
  local host = auth.host_of(pcfg.base_url)
  local token = host and auth.cli_token(gh(pcfg, host), host)
  if token then return { token = token, scheme = "bearer", source = "gh auth token (" .. host .. ")", cli = "gh" } end
  if pcfg.gh == false then return nil, err end
  return nil, err and (err .. ", or log in with GitHub's CLI (`gh auth login`)") or err
end

---@return table<string, string>|nil headers, string|nil err
---@return fun(res: table)|nil refused  to call with the answer: a token of the CLI that
---  the server no longer takes is asked for again
local function auth_headers(pcfg)
  local creds, err = M.credentials(pcfg)
  if not creds then return nil, err end
  return { Authorization = auth.header(creds) }, nil, function(res)
    if creds.cli and res.status == 401 then auth.forget_cli(creds.cli, auth.host_of(pcfg.base_url)) end
  end
end

---@param pcfg table
---@param method string
---@param path string  below the API root ("/repos/o/r/issues"), or a whole URL (a next page)
---@param opts { query: table?, body: any?, timeout: integer?, accept: string? }|nil
---@param cb fun(data: any|nil, err: string|nil, status: integer|nil, headers: table|nil)
function M.request(pcfg, method, path, opts, cb)
  opts = opts or {}
  if M.base_url(pcfg) == "" then
    return vim.schedule(function()
      cb(nil, ("github: providers.%s.base_url is not set"):format(pcfg.name or "github"))
    end)
  end
  local headers, err, refused = auth_headers(pcfg)
  if not headers then
    return vim.schedule(function() cb(nil, err) end)
  end
  headers.Accept = opts.accept or "application/vnd.github+json"
  headers["X-GitHub-Api-Version"] = "2022-11-28"
  local body
  if opts.body ~= nil then
    headers["Content-Type"] = "application/json"
    body = vim.json.encode(opts.body)
  end
  local url = path:match("^https?://") and path or (M.api_url(pcfg) .. path)
  http.request({ url = url, method = method, headers = headers, query = opts.query, body = body, timeout = opts.timeout },
    function(res)
      if refused then refused(res) end
      if not res.ok then return cb(nil, describe(res), res.status, res.headers) end
      if res.status == 204 or not res.body or res.body:match("^%s*$") then
        return cb({}, nil, res.status, res.headers)
      end
      local data, derr = http.decode_json(res.body)
      if data == nil then return cb(nil, derr, res.status, res.headers) end
      cb(data, nil, res.status, res.headers)
    end)
end

---The address of the next page, from a `Link` header
---(`<https://…&page=2>; rel="next", <…>; rel="last"`).
---@param headers table|nil
---@return string|nil
function M.next_link(headers)
  local link = headers and headers.link
  if type(link) ~= "string" then return nil end
  for url, rel in link:gmatch('<([^>]+)>%s*;%s*rel="([^"]+)"') do
    if rel == "next" then return url end
  end
  return nil
end

-- Pages asked for one list at most: a `keep` that drops most of what comes
-- (pull requests among the issues) mustn't walk a whole repository.
local MAX_PAGES = 10

---Collect a list endpoint page by page — the next page is the one the
---`Link` header names — up to `limit` items.
---@param opts { keep: (fun(item: table): boolean)|nil, items: string|nil }|nil
---  keep: which items count (the rest is skipped, not counted);
---  items: the field the list is in, where the answer is an object (search: "items")
---@param cb fun(items: table[]|nil, err: string|nil, meta: { truncated: boolean }|nil)
function M.paged(pcfg, path, query, limit, opts, cb)
  opts = opts or {}
  local out, pages = {}, 0
  local function page(target, q)
    pages = pages + 1
    M.request(pcfg, "GET", target, { query = q }, function(data, err, _, headers)
      if not data then return cb(nil, err) end
      local list = opts.items and data[opts.items] or data
      local left = false -- something that counts didn't fit
      for _, item in ipairs(type(list) == "table" and list or {}) do
        if not opts.keep or opts.keep(item) then
          if #out < limit then table.insert(out, item) else left = true end
        end
      end
      local next_url = M.next_link(headers)
      if next_url and #out < limit and pages < MAX_PAGES then return page(next_url, nil) end
      cb(out, nil, { truncated = left or (next_url ~= nil and (#out >= limit or pages >= MAX_PAGES)) })
    end)
  end
  -- a filtered list can't ask for exactly what is missing: whole pages then
  local per_page = opts.keep and 100 or math.max(1, math.min(100, limit))
  page(path, vim.tbl_extend("force", query or {}, { per_page = per_page }))
end

---Download a file by its address (an image a text links). GitHub serves
---those without the API token.
---@param cb fun(path: string|nil, err: string|nil)
function M.download(_, url, path, cb)
  http.download({ url = url }, path, cb)
end

return M
