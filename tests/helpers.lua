local M = {}

function M.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%s\nexpected: %s\n  actual: %s"):format(msg or "values differ", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function M.truthy(v, msg)
  if not v then error(msg or "expected a truthy value", 2) end
end

---Load a JSON fixture from tests/fixtures (null → nil, like the HTTP client).
function M.fixture(name)
  local root = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))
  local f = assert(io.open(root .. "/fixtures/" .. name, "r"))
  local s = f:read("*a")
  f:close()
  return vim.json.decode(s, { luanil = { object = true, array = true } })
end

---Drop volatile attrs (task localIds) so ADF trees compare structurally.
function M.strip_ids(node)
  if type(node) ~= "table" then return node end
  local out = {}
  for k, v in pairs(node) do
    if k ~= "localId" then out[k] = M.strip_ids(v) end
  end
  return out
end

---Run `fn(asked)` with no token in netrc or `$<env>` and a tracker's CLI
---that prints `answer` (a string, or a function of the argv): `asked` lists
---the command lines it was run with.
---@param env string  "TRACKER_GITLAB_TOKEN"
---@param answer string|nil|fun(argv: string[]): string|nil
---@param fn fun(asked: string[][])
function M.cli(env, answer, fn)
  local auth, netrc = require("tracker.http.auth"), require("tracker.http.netrc")
  local real_run, real_resolve, real_env = auth._run, netrc.resolve, vim.env[env]
  local asked = {}
  auth._run = function(argv)
    table.insert(asked, argv)
    if type(answer) == "function" then return answer(argv) end
    return answer
  end
  netrc.resolve = function() return nil end
  vim.env[env] = nil
  auth.forget_cli()
  local ok, err = pcall(fn, asked)
  auth._run, netrc.resolve, vim.env[env] = real_run, real_resolve, real_env
  auth.forget_cli()
  if not ok then error(err, 0) end
end

return M
