-- GitHub issue keys and the branches that name them.
--
-- An issue is `#123` inside the provider's project (the repository's own)
-- and `owner/repo#123` anywhere else — GitHub's own reference forms, which
-- are GitLab's too. So are the branches (`123-fix-login`, `issue-123`,
-- `feature/123-fix`; `providers.<name>.branch`): everything but reading an
-- issue's address is GitLab's rule (see providers/gitlab/keys.lua).

local gitlab = require("tracker.providers.gitlab.keys")

local M = setmetatable({}, { __index = gitlab })

---@return string|nil
function M.parse(pcfg, text)
  text = vim.trim(text or "")
  local iid = text:match("^#?(%d+)$")
  if iid then return "#" .. iid end
  local project, n = text:match("^([%w_.-]+/[%w_.-]+)#(%d+)$")
  if project then return M.make(pcfg, project, n) end
  -- an issue's address on this instance: <base>/<owner>/<repo>/issues/<n>
  local base = (pcfg.base_url or ""):gsub("/+$", "")
  if base ~= "" and text:sub(1, #base + 1) == base .. "/" then
    project, n = text:sub(#base + 2):gsub("[?#].*$", ""):match("^([^/]+/[^/]+)/issues/(%d+)$")
    if project then return M.make(pcfg, project, n) end
  end
  return nil
end

function M.normalize(pcfg, text)
  return M.parse(pcfg, text) or vim.trim(text)
end

---The first `#12` / `owner/repo#12` in a line.
function M.find(pcfg, text)
  for word in (text or ""):gmatch("[%w_./-]*#%d+") do
    local key = M.parse(pcfg, word)
    if key then return key end
  end
  return nil
end

return M
