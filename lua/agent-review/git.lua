local M = {}

local function run(cwd, args, stdin)
	local res = vim.system(vim.list_extend({ "git" }, args), { cwd = cwd, text = true, stdin = stdin }):wait()
	return res.code == 0, res.stdout or "", res.stderr or ""
end

local function split_lines(text)
	if text == "" then
		return {}
	end
	local lines = vim.split(text, "\n", { plain = true })
	if lines[#lines] == "" then
		table.remove(lines)
	end
	return lines
end

---@param dir string
---@return string|nil
function M.root(dir)
	if vim.fn.isdirectory(dir) == 0 then
		dir = vim.fs.dirname(dir)
	end
	local ok, out = run(dir, { "rev-parse", "--show-toplevel" })
	if not ok then
		return nil
	end
	return vim.fn.resolve(vim.trim(out))
end

---@return string|nil
function M.git_dir(root)
	local ok, out = run(root, { "rev-parse", "--absolute-git-dir" })
	return ok and vim.fn.resolve(vim.trim(out)) or nil
end

---refsやobjectsがある共通のgitディレクトリ。worktreeでは作業フォルダの外（元リポジトリの.git）になる。
---@return string|nil
function M.common_dir(root)
	local ok, out = run(root, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
	return ok and vim.fn.resolve(vim.trim(out)) or nil
end

---作業ツリーのファイル内容のハッシュ。存在しないファイルはnil。
---@param rels string[] root相対パス
---@return table<string, string>
function M.hash_files(root, rels)
	local present = vim.tbl_filter(function(rel)
		return vim.uv.fs_stat(root .. "/" .. rel) ~= nil
	end, rels)
	if #present == 0 then
		return {}
	end
	local ok, out = run(root, vim.list_extend({ "hash-object", "--" }, present))
	if not ok then
		return {}
	end
	local hashes = {}
	for i, h in ipairs(split_lines(out)) do
		hashes[present[i]] = h
	end
	return hashes
end

---@return string|nil sha
function M.resolve_rev(root, rev)
	local ok, out = run(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" })
	return ok and vim.trim(out) or nil
end

---まだ1つもcommitが無い（HEADが生まれていないブランチを指す）か。
---HEADが解決できないだけでは HEAD~1 の打ち間違い等と区別できないので、HEADがブランチを指していることも確かめる。
function M.unborn(root)
	if M.resolve_rev(root, "HEAD") then
		return false
	end
	return (run(root, { "symbolic-ref", "--quiet", "HEAD" }))
end

---空のツリーのオブジェクト名。SHA-256のリポジトリでは値が違うので、決め打ちせずgitに聞く。
---@return string|nil
function M.empty_tree(root)
	local ok, out = run(root, { "hash-object", "-t", "tree", "--stdin" }, "")
	return ok and vim.trim(out) or nil
end

---@return string|nil sha 共通の祖先が無い・refが無ければnil
function M.merge_base(root, a, b)
	local ok, out = run(root, { "merge-base", a, b })
	return ok and vim.trim(out) or nil
end

---@return boolean a が b の祖先（または同じコミット）か
function M.is_ancestor(root, a, b)
	return (run(root, { "merge-base", "--is-ancestor", a, b }))
end

---現在のブランチ名。detached HEAD や unborn ではない通常ブランチ名（unborn でもブランチ名を返す）。
---@return string|nil
function M.current_branch(root)
	local ok, out = run(root, { "symbolic-ref", "--quiet", "--short", "HEAD" })
	local name = ok and vim.trim(out) or ""
	return name ~= "" and name or nil
end

---ブランチごとの git config 値（branch.<branch>.<key>）。
---@return string|nil
function M.branch_config(root, branch, key)
	if not branch then
		return nil
	end
	local ok, out = run(root, { "config", "--get", ("branch.%s.%s"):format(branch, key) })
	local val = ok and vim.trim(out) or ""
	return val ~= "" and val or nil
end

---ブランチ名（"feat/part-1" や "origin/feat/part-1"）を、HEAD との merge-base に解決する。
---リモートとローカルの両方がある時は、HEAD に近い（新しい）分岐点を選ぶ。
---@param name string
---@param remote? string
---@return string|nil ref, string|nil sha
function M.resolve_branch_ref(root, name, remote)
	remote = remote or "origin"
	local candidates
	if vim.startswith(name, remote .. "/") then
		candidates = { name }
	else
		candidates = { remote .. "/" .. name, name }
	end
	local best_ref, best_sha
	for _, ref in ipairs(candidates) do
		if M.resolve_rev(root, ref) then
			local sha = M.merge_base(root, "HEAD", ref)
			if sha then
				if not best_sha then
					best_ref, best_sha = ref, sha
				elseif sha ~= best_sha and M.is_ancestor(root, best_sha, sha) then
					best_ref, best_sha = ref, sha
				end
			end
		end
	end
	return best_ref, best_sha
end

---ブランチの分岐元として比べる既定のブランチ。リモートのHEAD（clone元の既定ブランチ）を優先する。
---@param remote? string
---@return string|nil ref "origin/main" など
function M.default_branch(root, remote)
	remote = remote or "origin"
	local ok, out = run(root, { "symbolic-ref", "--quiet", "--short", ("refs/remotes/%s/HEAD"):format(remote) })
	if ok and vim.trim(out) ~= "" and M.resolve_rev(root, vim.trim(out)) then
		return vim.trim(out)
	end
	for _, ref in ipairs({ remote .. "/main", remote .. "/master", "main", "master" }) do
		if M.resolve_rev(root, ref) then
			return ref
		end
	end
	return nil
end

---@class AgentReviewFile
---@field path string root相対パス（変更後）
---@field status "M"|"A"|"D"|"R"|"C"|"T"|"?"
---@field old_path? string リネーム・コピー元

---@return AgentReviewFile[]
function M.changed_files(root, base)
	local files = {}
	-- -zで区切ることで、空白や非ASCIIを含むパスもクォートされずに扱える。
	local ok, out = run(root, { "diff", "--name-status", "-z", "-M", base, "--" })
	if ok then
		local fields = vim.split(out, "\0", { plain = true })
		local i = 1
		while i <= #fields and fields[i] ~= "" do
			local status = fields[i]:sub(1, 1)
			if status == "R" or status == "C" then
				table.insert(files, { status = status, old_path = fields[i + 1], path = fields[i + 2] })
				i = i + 3
			else
				table.insert(files, { status = status, path = fields[i + 1] })
				i = i + 2
			end
		end
	end

	local ok_u, out_u = run(root, { "ls-files", "--others", "--exclude-standard", "-z" })
	if ok_u then
		for _, path in ipairs(vim.split(out_u, "\0", { plain = true })) do
			if path ~= "" then
				table.insert(files, { status = "?", path = path })
			end
		end
	end

	table.sort(files, function(a, b)
		return a.path < b.path
	end)
	return files
end

---@return string[]|nil base時点に存在しなければnil
function M.show(root, base, path)
	local ok, out = run(root, { "show", base .. ":" .. path })
	if not ok then
		return nil
	end
	return split_lines(out)
end

return M
