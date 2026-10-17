-- Credential lookup and the Authorization header.
--
-- Lookup order for the token (first hit wins):
--   1. providers.<name>.token            explicit value from setup()
--   2. netrc (_netrc on Windows)         `password` of the machine named by
--                                        providers.<name>.netrc_machine, or of
--                                        the base_url host when unset
--   3. $TRACKER_<NAME>_TOKEN             e.g. $TRACKER_JIRA_TOKEN
--   4. the tracker's own CLI             GitHub: `gh`, GitLab: `glab` — the
--                                        token it is logged in with, when
--                                        nothing above has one (cli_token;
--                                        asked by the provider's client)
--
-- The login (Jira Cloud: the account e-mail) comes from providers.<name>.login,
-- then the netrc entry's `login`, then $TRACKER_<NAME>_LOGIN. Nothing here is
-- logged or written anywhere; only a CLI's answer is kept, in memory, for a
-- few minutes.

local M = {}

local netrc = require("tracker.http.netrc")

---@param url string|nil
---@return string|nil
function M.host_of(url)
  return url and url:match("^%a[%w+.-]*://([^/:]+)") or nil
end

---@class TrackerCredentials
---@field token string
---@field login string|nil
---@field scheme "basic"|"bearer"
---@field source string  where the token came from, for :checkhealth
---@field cli string|nil  the CLI that gave it ("gh", "glab")

---@param name string  provider name ("jira")
---@param pcfg table   resolved provider config
---@return TrackerCredentials|nil, string|nil err
function M.credentials(name, pcfg)
  pcfg = pcfg or {}
  local env = "TRACKER_" .. name:upper()
  local scheme = pcfg.auth or "basic"
  local token, login, source = pcfg.token, pcfg.login, "config"

  if not token or token == "" then
    local machine = pcfg.netrc_machine or M.host_of(pcfg.base_url)
    local t, l = netrc.resolve(machine)
    if t and t ~= "" then
      token, source = t, "netrc (" .. machine .. ")"
      if not login or login == "" then login = l end
    end
  end

  if not token or token == "" then
    local t = vim.env[env .. "_TOKEN"]
    if t and t ~= "" then token, source = t, "$" .. env .. "_TOKEN" end
  end

  if not login or login == "" then login = vim.env[env .. "_LOGIN"] end

  if not token or token == "" then
    return nil, ("%s: no token — add `machine %s login <e-mail> password <token>` to netrc or set $%s_TOKEN")
      :format(name, pcfg.netrc_machine or M.host_of(pcfg.base_url) or "<host>", env)
  end
  if scheme == "basic" and (not login or login == "") then
    return nil, ("%s: no login (e-mail) for basic auth — set providers.%s.login or the netrc `login` field")
      :format(name, name)
  end
  return { token = token, login = login, scheme = scheme, source = source }
end

-- region A CLI's token

local CLI_TTL = 10 * 60 * 1000
---@type table<string, { token: string|false, at: number }>  "<cli>\n<host>" → what it said
local cli_tokens = {}

---Run `argv` and give what it printed, nil when it failed. Tests replace it:
---no test may ask a CLI that is logged in somewhere.
---@param argv string[]
---@return string|nil
function M._run(argv)
  local ok, res = pcall(function() return vim.system(argv, { text = true }):wait(5000) end)
  if not (ok and res and res.code == 0) then return nil end
  return res.stdout
end

---@class TrackerCliSpec
---@field name string             the program: "gh", "glab"
---@field setting any             the provider's option of that name: false = never asked, a string = its path
---@field args string[]           the arguments that print the token
---@field fallback string[]|nil   where it is installed, for a shell whose PATH doesn't have it yet (Windows)

---The token the tracker's own CLI is logged in with for `host`, when the
---program is installed and not turned off. Kept in memory for a few minutes
---(a CLI may renew its token), never written anywhere.
---@param spec TrackerCliSpec
---@param host string|nil
---@return string|nil
function M.cli_token(spec, host)
  if spec.setting == false or not host then return nil end
  local key = spec.name .. "\n" .. host
  local now = (vim.uv or vim.loop).now()
  local hit = cli_tokens[key]
  if hit and now - hit.at < CLI_TTL then return hit.token or nil end
  local exe = type(spec.setting) == "string" and spec.setting or vim.fn.exepath(spec.name)
  if exe == "" then
    for _, path in ipairs(spec.fallback or {}) do
      if exe == "" and vim.fn.executable(path) == 1 then exe = path end
    end
  end
  local token = false ---@type string|false
  if exe ~= "" then
    local out = vim.trim(M._run(vim.list_extend({ exe }, spec.args)) or "")
    -- a token is one word; anything else is the program saying something
    if out ~= "" and not out:find("%s") then token = out end
  end
  cli_tokens[key] = { token = token, at = now }
  return token or nil
end

---Forget what a CLI said (everything without arguments): the server refused
---its token, so the next request asks again.
---@param name string|nil
---@param host string|nil
function M.forget_cli(name, host)
  if not name then
    cli_tokens = {}
  elseif host then
    cli_tokens[name .. "\n" .. host] = nil
  end
end

-- endregion

---@param creds TrackerCredentials
---@return string
function M.header(creds)
  if creds.scheme == "bearer" then
    return "Bearer " .. creds.token
  end
  return "Basic " .. vim.base64.encode(creds.login .. ":" .. creds.token)
end

return M
