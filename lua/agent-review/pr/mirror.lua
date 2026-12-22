local config = require("agent-review.config")
local paths = require("agent-review.pr.paths")

-- PRのコードを置く場所の管理。リポジトリごとに専用の複製（bare）を state ディレクトリに作り、
-- PRごとにそこから worktree を出す。ユーザーのリポジトリ（.git・worktree一覧・ref）には何も書かない。
local M = {}

local function git(args, cwd, cb)
	vim.system(vim.list_extend({ "git" }, args), { cwd = cwd, text = true }, function(res)
		vim.schedule(function()
			cb(res.code == 0, vim.trim(res.stdout or ""), vim.trim(res.stderr or ""))
		end)
	end)
end

---コルーチンの中で git を順に呼ぶための小さな仕組み。コールバックの入れ子を避ける。
local function run(body, cb)
	local co
	local function await_git(args, cwd)
		git(args, cwd, function(...)
			local ok, err = coroutine.resume(co, ...)
			if not ok then
				cb(tostring(err))
			end
		end)
		return coroutine.yield()
	end
	co = coroutine.create(function()
		local err, value = body(await_git)
		cb(err, value)
	end)
	local ok, err = coroutine.resume(co)
	if not ok then
		cb(tostring(err))
	end
end

---手元のチェックアウトで無視されている依存ディレクトリ（node_modules 等）を、PRのworktreeの同じ場所へリンクする。
---PRのworktreeには git 管理外のものが無く、LSPが import を解決できずエラーだらけになるため。
---PR側で install を走らせないのは、他人のPRの postinstall スクリプトを実行することになるから。
---@param await fun(args: string[], cwd: string): boolean, string, string
local function link_dirs(await, user_root, dir, mirror_dir)
	local names = config.options.pr.link_dirs
	if not names or #names == 0 then
		return
	end
	local wanted = {}
	for _, name in ipairs(names) do
		wanted[name] = true
	end
	local ok, out = await({ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z" }, user_root)
	if not ok then
		return
	end
	local real_dir = vim.uv.fs_realpath(dir)
	local linked = {}
	for _, entry in ipairs(vim.split(out, "\0", { trimempty = true })) do
		local rel = entry:gsub("/$", "")
		-- 親フォルダはPRのコードの一部。PRがコミットしたシンボリックリンクを辿って外に書かないよう実パスで確かめる。
		local parent = real_dir and vim.uv.fs_realpath(dir .. "/" .. vim.fs.dirname(rel))
		if
			wanted[vim.fs.basename(rel)]
			and parent
			and (parent == real_dir or vim.startswith(parent, real_dir .. "/"))
			and vim.fn.isdirectory(parent) == 1
		then
			local target = parent .. "/" .. vim.fs.basename(rel)
			local source = user_root .. "/" .. rel
			local stat = vim.uv.fs_lstat(target)
			-- 以前のリンクが別のチェックアウトを指していたら付け替える（リンク以外の実体には触らない）。
			if stat and stat.type == "link" and vim.uv.fs_readlink(target) ~= source then
				vim.uv.fs_unlink(target)
				stat = nil
			end
			if not stat then
				vim.uv.fs_symlink(source, target)
			end
			if vim.uv.fs_lstat(target) then
				-- info/exclude はパターンなので、パスに含まれる glob 文字をエスケープする。
				table.insert(linked, "/" .. rel:gsub("[%[%]%*%?\\]", "\\%0"))
			end
		end
	end
	if #linked == 0 then
		return
	end
	-- PRのコミットに .gitignore が無くても、リンクがPRの変更（未追跡ファイル）として一覧に出ないようにする。
	-- info/exclude は複製の共通ディレクトリにあり、全PRのworktreeに効く。
	local exclude = mirror_dir .. "/info/exclude"
	local have = vim.fn.filereadable(exclude) == 1 and vim.fn.readfile(exclude) or {}
	local seen = {}
	for _, line in ipairs(have) do
		seen[line] = true
	end
	local added = false
	for _, rel in ipairs(linked) do
		if not seen[rel] then
			table.insert(have, rel)
			added = true
		end
	end
	if added then
		-- 書けなくてもPRは開ける（リンクが未追跡ファイルとして見えるだけ）ので、失敗は無視する。
		pcall(function()
			vim.fn.mkdir(mirror_dir .. "/info", "p")
			vim.fn.writefile(have, exclude)
		end)
	end
end

---@class AgentReviewPrMeta
---@field number integer
---@field base_ref string マージ先のブランチ名
---@field base_sha? string GitHubが記録しているマージ先のコミット（マージ済み・クローズ済みのPRで使う）
---@field state string OPEN|CLOSED|MERGED

---@class AgentReviewPrCheckout
---@field root string worktreeのディレクトリ
---@field head string PRの先頭のコミット
---@field base string 比較元（GitHubの "Files changed" と同じ merge-base）

---PRを取ってきて worktree をその先頭に合わせる。2回目以降は同じディレクトリを使い回す。
---@param repo AgentReviewRepo
---@param meta AgentReviewPrMeta
---@param cb fun(err: string|nil, checkout: AgentReviewPrCheckout|nil)
function M.prepare(repo, meta, cb)
	local dirs = paths.for_key(repo.key)
	local n = meta.number
	run(function(await)
		if vim.fn.isdirectory(dirs.mirror) == 0 then
			vim.fn.mkdir(dirs.repo, "p")
			-- 手元のリポジトリからのcloneはネットワークを使わず、オブジェクトはハードリンクになる。
			-- ハードリンクは独立した参照なので、元のリポジトリのgcで消えることもない。
			local ok, _, e = await({ "clone", "--bare", "--quiet", repo.root, dirs.mirror }, dirs.repo)
			if not ok then
				vim.fn.delete(dirs.mirror, "rf")
				return "could not create the mirror: " .. e
			end
			await({ "remote", "set-url", "origin", repo.url }, dirs.mirror)
		end

		local pr_ref = ("refs/agent-review/pr/%d"):format(n)
		local base_ref = ("refs/agent-review/base/%d"):format(n)
		-- PRの先頭とマージ先が前回取ってきたものと同じなら、通信（fetch）を省く。開き直しが速くなる。
		local have_pr_ok, have_pr = await({ "rev-parse", "--verify", "--quiet", pr_ref }, dirs.mirror)
		local have_base_ok, have_base = await({ "rev-parse", "--verify", "--quiet", base_ref }, dirs.mirror)
		local pr_fresh = meta.head_sha and have_pr_ok and have_pr == meta.head_sha
		local base_fresh = have_base_ok and (not meta.base_sha or have_base == meta.base_sha)
		if not base_fresh and meta.state ~= "OPEN" and meta.base_sha then
			-- マージ済み・クローズ済みのPRは記録済みの base_sha を使うので、ローカルにあれば再fetchしない。
			base_fresh = await({ "cat-file", "-e", meta.base_sha .. "^{commit}" }, dirs.mirror)
		end
		local base_ref_current = have_base_ok
		local ok, e
		if not (pr_fresh and base_fresh) then
			ok, _, e = await({
				"fetch",
				"--quiet",
				"--no-tags",
				"origin",
				("+refs/pull/%d/head:%s"):format(n, pr_ref),
				("+refs/heads/%s:%s"):format(meta.base_ref, base_ref),
			}, dirs.mirror)
			if ok then
				base_ref_current = true
			elseif meta.base_sha then
				-- stacked PRの親ブランチがマージ後に削除済み等の場合、PRの先頭と記録済みbase_shaを取る。
				base_ref_current = false
				await({ "update-ref", "-d", base_ref }, dirs.mirror)
				ok, _, e = await({
					"fetch",
					"--quiet",
					"--no-tags",
					"origin",
					("+refs/pull/%d/head:%s"):format(n, pr_ref),
				}, dirs.mirror)
				if ok then
					local has_base = await({ "cat-file", "-e", meta.base_sha .. "^{commit}" }, dirs.mirror)
					if not has_base then
						await({ "fetch", "--quiet", "--no-tags", "origin", meta.base_sha }, dirs.mirror)
					end
				end
			end
			if not ok then
				return ("could not fetch PR #%d: %s"):format(n, e)
			end
		end
		local _, head = await({ "rev-parse", pr_ref }, dirs.mirror)

		-- マージ済みのPRはマージ先がPRを含むので、今のマージ先とのmerge-baseでは差分が消える。
		-- また、ベースブランチが削除済みのstacked PRでもGitHubが記録しているマージ先のコミットを使う。
		local target = base_ref
		if (meta.state ~= "OPEN" or not base_ref_current) and meta.base_sha then
			local has = await({ "cat-file", "-e", meta.base_sha .. "^{commit}" }, dirs.mirror)
			if has then
				target = meta.base_sha
			end
		end
		local mb_ok, base, mb_err = await({ "merge-base", head, target }, dirs.mirror)
		if not mb_ok then
			return ("could not find the base of PR #%d: %s"):format(n, mb_err)
		end

		local dir = dirs.pr(n)
		if vim.uv.fs_stat(dir .. "/.git") then
			-- このworktreeはagent-review専用なので、手元の変更があっても上書きしてPRの先頭に合わせる。
			ok, _, e = await({ "checkout", "--quiet", "--force", "--detach", head }, dir)
		else
			vim.fn.delete(dir, "rf")
			await({ "worktree", "prune" }, dirs.mirror)
			ok, _, e = await({ "worktree", "add", "--quiet", "--force", "--detach", dir, head }, dirs.mirror)
		end
		if not ok then
			return ("could not check out PR #%d: %s"):format(n, e)
		end
		link_dirs(await, repo.root, dir, dirs.mirror)
		return nil, { root = dir, head = head, base = base }
	end, cb)
end

---PRのworktreeを消す。
---@param cb fun(err: string|nil)
function M.remove(repo, number, cb)
	local dirs = paths.for_key(repo.key)
	local dir = dirs.pr(number)
	run(function(await)
		local ok = vim.fn.isdirectory(dirs.mirror) == 1
			and await({ "worktree", "remove", "--force", dir }, dirs.mirror)
		if not ok then
			vim.fn.delete(dir, "rf")
			if vim.fn.isdirectory(dirs.mirror) == 1 then
				await({ "worktree", "prune" }, dirs.mirror)
			end
		end
		return nil
	end, cb)
end

---このリポジトリで取ってきてあるPRの番号。
---@return integer[]
function M.checkouts(repo)
	local dirs = paths.for_key(repo.key)
	local numbers = {}
	if vim.fn.isdirectory(dirs.repo) == 0 then
		return numbers
	end
	for _, name in ipairs(vim.fn.readdir(dirs.repo)) do
		if name:match("^%d+$") and vim.uv.fs_stat(dirs.repo .. "/" .. name .. "/.git") then
			table.insert(numbers, tonumber(name))
		end
	end
	table.sort(numbers)
	return numbers
end

return M
