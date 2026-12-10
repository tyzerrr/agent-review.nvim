local gh = require("agent-review.pr.gh")
local repo_mod = require("agent-review.pr.repo")
local store = require("agent-review.pr.store")

-- ローカルブランチに紐づくオープンなPRのベースブランチを調べる（stacked PR のブランチモード用）。
local M = {}

local QUERY = [[
query($owner: String!, $name: String!, $head: String!) {
  repository(owner: $owner, name: $name) {
    pullRequests(headRefName: $head, states: [OPEN], first: 1, orderBy: { field: UPDATED_AT, direction: DESC }) {
      nodes { number baseRefName }
    }
  }
}
]]

local function cache_key(repo, branch)
	return ("%s/branch-base/%s"):format(repo.key, vim.fn.sha256(branch):sub(1, 16))
end

---@class AgentReviewBranchBase
---@field base_ref string|false false はオープンなPRが無いことを確認済み
---@field number? integer

---前回取得した、このブランチのPRのベースブランチ（無ければ nil）。
---@return AgentReviewBranchBase|nil
function M.cached(root, branch)
	if not branch then
		return nil
	end
	local repo = repo_mod.detect(root)
	if not repo then
		return nil
	end
	local entry = store.get(cache_key(repo, branch))
	return entry and entry.value or nil
end

---現在のブランチに紐づくオープンなPRのベースブランチをGitHubに問い合わせてキャッシュする。
---エラー時（オフライン・未認証・GitHub以外）は通知せず静かに nil, err を返す。
---@param root string
---@param branch string
---@param cb fun(info: AgentReviewBranchBase|nil, err?: table)
function M.fetch(root, branch, cb)
	if not branch then
		return cb(nil)
	end
	local repo = repo_mod.detect(root)
	if not repo then
		return cb(nil)
	end
	gh.graphql(QUERY, { owner = repo.owner, name = repo.name, head = branch }, function(err, data)
		if err then
			return cb(nil, err)
		end
		local nodes = (((data or {}).repository or {}).pullRequests or {}).nodes or {}
		local node = nodes[1]
		if node and node.baseRefName and node.baseRefName ~= "" then
			local val = { base_ref = node.baseRefName, number = node.number }
			store.put(cache_key(repo, branch), val)
			return cb(val)
		end
		store.put(cache_key(repo, branch), { base_ref = false })
		cb(nil)
	end, { hostname = repo.host })
end

return M
