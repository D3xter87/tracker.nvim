-- GitLab transport: REST API v4, token auth, JSON in/out, GitLab's error
-- format and its page-number pagination.

local http = require("tracker.http.client")
local auth = require("tracker.http.auth")

local M = {}

---@param pcfg table
---@return string base URL without trailing slash ("" when unset)
function M.base_url(pcfg)
  return ((pcfg.base_url or ""):gsub("/+$", ""))
end

local function api(pcfg) return M.base_url(pcfg) .. "/api/v4" end

---`/projects/<url-encoded path>`: GitLab takes the path where it takes a
---project id.
---@param project string  "group/sub/project" (or a numeric id)
---@return string
function M.project_path(project)
  return "/projects/" .. http.uri_encode(tostring(project))
end

---GitLab answers `{ message = "…" }`, `{ message = { field = { "…" } } }` or
---`{ error = "…" }`.
local function describe(res)
  local data = http.decode_json(res.body)
  local parts = {}
  if type(data) == "table" then
    local msg = data.message or data.error_description or data.error
    if type(msg) == "string" then
      table.insert(parts, msg)
    elseif type(msg) == "table" then
      for k, v in pairs(msg) do
        local text = type(v) == "table" and table.concat(vim.tbl_map(tostring, v), ", ") or tostring(v)
        table.insert(parts, type(k) == "number" and text or (k .. ": " .. text))
      end
      table.sort(parts)
    end
  end
  if #parts > 0 then return res.err .. " — " .. table.concat(parts, "; ") end
  return res.err
end

---GitLab's CLI, asked for the token it is logged in with for `host` (it has
---no `auth token`; its per-host `token` setting is that token, also when it
---is kept in the system's keyring).
---@return TrackerCliSpec
local function glab(pcfg, host)
  local fallback
  if vim.fn.has("win32") == 1 then
    fallback = {
      (vim.env.LOCALAPPDATA or "") .. "\\Programs\\glab\\glab.exe",
      (vim.env["ProgramFiles(x86)"] or "C:\\Program Files (x86)") .. "\\glab\\glab.exe",
    }
  end
  return { name = "glab", setting = pcfg.glab, args = { "config", "get", "token", "--host", host }, fallback = fallback }
end

---The token and where it came from: the config, netrc, the environment (see
---tracker.http.auth) — and, when none of them has one, GitLab's CLI.
---@return TrackerCredentials|nil, string|nil err
function M.credentials(pcfg)
  local creds, err = auth.credentials(pcfg.name or "gitlab", pcfg)
  if creds then return creds end
  local host = auth.host_of(pcfg.base_url)
  local token = host and auth.cli_token(glab(pcfg, host), host)
  if token then return { token = token, scheme = "bearer", source = "glab (" .. host .. ")", cli = "glab" } end
  if pcfg.glab == false then return nil, err end
  return nil, err and (err .. ", or log in with GitLab's CLI (`glab auth login`)") or err
end

---@return table<string, string>|nil headers, string|nil err
---@return fun(res: table)|nil refused  to call with the answer: a token of the CLI that
---  the server no longer takes (an OAuth login's expires) is asked for again
local function auth_headers(pcfg)
  local creds, err = M.credentials(pcfg)
  if not creds then return nil, err end
  return { Authorization = auth.header(creds) }, nil, function(res)
    if creds.cli and res.status == 401 then auth.forget_cli(creds.cli, auth.host_of(pcfg.base_url)) end
  end
end

---@param pcfg table
---@param method string
---@param path string  below /api/v4, e.g. "/projects/g%2Fp/issues"
---@param opts { query: table?, body: any?, form: table?, timeout: integer? }|nil
---@param cb fun(data: any|nil, err: string|nil, status: integer|nil, headers: table|nil, raw: string|nil)
function M.request(pcfg, method, path, opts, cb)
  opts = opts or {}
  if M.base_url(pcfg) == "" then
    return vim.schedule(function()
      cb(nil, ("gitlab: providers.%s.base_url is not set"):format(pcfg.name or "gitlab"))
    end)
  end
  local headers, err, refused = auth_headers(pcfg)
  if not headers then
    return vim.schedule(function() cb(nil, err) end)
  end
  headers.Accept = "application/json"
  local body
  if opts.body ~= nil then
    headers["Content-Type"] = "application/json"
    body = vim.json.encode(opts.body)
  end
  http.request({ url = api(pcfg) .. path, method = method, headers = headers, query = opts.query, body = body,
                 form = opts.form, timeout = opts.timeout },
    function(res)
      if refused then refused(res) end
      if not res.ok then return cb(nil, describe(res), res.status, res.headers) end
      if res.status == 204 or not res.body or res.body:match("^%s*$") then
        return cb({}, nil, res.status, res.headers, "")
      end
      local data, derr = http.decode_json(res.body)
      if data == nil then return cb(nil, derr, res.status, res.headers) end
      cb(data, nil, res.status, res.headers, res.body)
    end)
end

---A GraphQL query: what REST has no endpoint for (or needs a request per
---item for). An answer with `errors` is a failure, whatever came with it.
---@param query string
---@param variables table|nil
---@param cb fun(data: table|nil, err: string|nil, refused: boolean|nil)  refused: GraphQL
---  itself said no (a field the schema doesn't have), as opposed to no answer
function M.graphql(pcfg, query, variables, cb)
  if M.base_url(pcfg) == "" then
    return vim.schedule(function()
      cb(nil, ("gitlab: providers.%s.base_url is not set"):format(pcfg.name or "gitlab"))
    end)
  end
  local headers, err, refused = auth_headers(pcfg)
  if not headers then
    return vim.schedule(function() cb(nil, err) end)
  end
  headers.Accept, headers["Content-Type"] = "application/json", "application/json"
  local body = vim.json.encode({ query = query, variables = variables and next(variables) and variables or vim.empty_dict() })
  http.request({ url = M.base_url(pcfg) .. "/api/graphql", method = "POST", headers = headers, body = body }, function(res)
    if refused then refused(res) end
    if not res.ok then return cb(nil, describe(res)) end
    local data = http.decode_json(res.body)
    if type(data) ~= "table" then return cb(nil, "gitlab: GraphQL answered something else than JSON") end
    if type(data.errors) == "table" and #data.errors > 0 then
      local messages = vim.tbl_map(function(e) return type(e) == "table" and tostring(e.message) or tostring(e) end, data.errors)
      return cb(nil, "gitlab: " .. table.concat(messages, "; "), true)
    end
    cb(type(data.data) == "table" and data.data or {})
  end)
end

---Collect a list endpoint page by page (`page` / `per_page`, the next page
---from the `x-next-page` header) up to `limit` items.
---@param cb fun(items: table[]|nil, err: string|nil, meta: { truncated: boolean }|nil)
function M.paged(pcfg, path, query, limit, cb)
  local out = {}
  local function page(n)
    local q = vim.tbl_extend("force", query or {}, { page = n, per_page = math.max(1, math.min(100, limit - #out)) })
    M.request(pcfg, "GET", path, { query = q }, function(data, err, _, headers)
      if not data then return cb(nil, err) end
      for _, item in ipairs(data) do
        if #out < limit then table.insert(out, item) end
      end
      local next_page = tonumber(headers and headers["x-next-page"] or "")
      if next_page and #out < limit and #data > 0 then return page(next_page) end
      cb(out, nil, { truncated = next_page ~= nil })
    end)
  end
  page(1)
end

---Download a file: `target` is a path below /api/v4 (authenticated) or an
---absolute URL (fetched without credentials).
---@param cb fun(path: string|nil, err: string|nil)
function M.download(pcfg, target, path, cb)
  if target:match("^https?://") then
    return http.download({ url = target }, path, cb)
  end
  local headers, err = auth_headers(pcfg)
  if not headers then
    return vim.schedule(function() cb(nil, err) end)
  end
  http.download({ url = api(pcfg) .. target, headers = headers }, path, cb)
end

return M
