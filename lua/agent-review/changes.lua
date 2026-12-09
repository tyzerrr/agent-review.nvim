local git = require("agent-review.git")

local M = {}

M.STATUS_LABELS = {
	M = "modified",
	A = "added",
	D = "deleted",
	R = "renamed",
	C = "copied",
	T = "type",
	["?"] = "untracked",
}

-- 巨大なファイルや生成物でdiff計算が固まらないようにする。
local MAX_BYTES = 2 * 1024 * 1024

local function to_text(lines)
	if #lines == 0 then
		return ""
	end
	return table.concat(lines, "\n") .. "\n"
end

---@param cache? table<string, string[]> base側の内容。同じコミットの同じファイルは変わらないので使い回す。
---@return string[] base, string[] work
function M.contents(root, base_sha, file, cache)
	local base = {}
	if file.status ~= "A" and file.status ~= "?" then
		local key = base_sha .. ":" .. (file.old_path or file.path)
		base = cache and cache[key] or git.show(root, base_sha, file.old_path or file.path) or {}
		if cache then
			cache[key] = base
		end
	end
	local abs = root .. "/" .. file.path
	local work = {}
	local size = vim.fn.getfsize(abs)
	if size > 0 and size <= MAX_BYTES then
		work = vim.fn.readfile(abs)
	end
	return base, work
end

---@class AgentReviewHunk
---@field base_start integer
---@field base_count integer
---@field work_start integer
---@field work_count integer

---@class AgentReviewChange
---@field file AgentReviewFile
---@field hunks AgentReviewHunk[]
---@field added integer
---@field removed integer
---@field lnum integer 作業ツリー側で最初の変更行
---@field base string[]
---@field work string[]

---@return AgentReviewChange
function M.compute(root, base_sha, file, cache)
	local base, work = M.contents(root, base_sha, file, cache)
	local indices = vim.diff(to_text(base), to_text(work), { result_type = "indices", algorithm = "histogram" }) or {}
	local hunks, added, removed = {}, 0, 0
	for _, h in ipairs(indices) do
		table.insert(hunks, { base_start = h[1], base_count = h[2], work_start = h[3], work_count = h[4] })
		removed = removed + h[2]
		added = added + h[4]
	end
	local lnum = hunks[1] and math.max(hunks[1].work_start, 1) or 1
	return { file = file, hunks = hunks, added = added, removed = removed, lnum = lnum, base = base, work = work }
end

---@return AgentReviewChange[]
function M.collect(root, base_sha, files, cache)
	return vim.tbl_map(function(f)
		return M.compute(root, base_sha, f, cache)
	end, files)
end

---@return string[]
function M.unified(root, base_sha, file)
	local base, work = M.contents(root, base_sha, file)
	local new_file = file.status == "A" or file.status == "?"
	local lines = {
		new_file and "--- /dev/null" or ("--- a/" .. (file.old_path or file.path)),
		file.status == "D" and "+++ /dev/null" or ("+++ b/" .. file.path),
	}
	local body =
		vim.diff(to_text(base), to_text(work), { result_type = "unified", ctxlen = 3, algorithm = "histogram" })
	for _, l in ipairs(vim.split(body or "", "\n", { plain = true, trimempty = true })) do
		table.insert(lines, l)
	end
	return lines
end

function M.describe(change)
	local f = change.file
	local label = M.STATUS_LABELS[f.status] or f.status
	local from = f.old_path and ("  (from " .. f.old_path .. ")") or ""
	return ("%-9s +%d -%d%s"):format(label, change.added, change.removed, from)
end

return M
