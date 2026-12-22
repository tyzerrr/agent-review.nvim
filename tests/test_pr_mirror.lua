local H = dofile("tests/helpers.lua")
local eq = MiniTest.expect.equality

local fx, repo, state_dir, saved_gitconfig

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			saved_gitconfig = vim.env.GIT_CONFIG_GLOBAL
			fx = H.github_fixture(7)
			vim.env.GIT_CONFIG_GLOBAL = fx.gitconfig
			state_dir = vim.fn.tempname()
			require("agent-review.config").setup({ pr = { gh = H.FAKE_GH, state_dir = state_dir } })
			repo = { root = fx.user, url = fx.url, host = "github.com", owner = "o", name = "r", nwo = "o/r", key = "github.com/o/r" }
		end,
		post_case = function()
			vim.env.GIT_CONFIG_GLOBAL = saved_gitconfig
		end,
	},
})

local function mirror()
	return require("agent-review.pr.mirror")
end

local function prepare(meta)
	local done, err, wt = false, nil, nil
	mirror().prepare(repo, vim.tbl_extend("force", { number = 7, base_ref = "main", state = "OPEN" }, meta or {}), function(e, w)
		done, err, wt = true, e, w
	end)
	eq(done, false)
	eq(vim.wait(20000, function()
		return done
	end, 20), true)
	return err, wt
end

local function lines(path)
	return vim.fn.readfile(path)
end

local function git(dir, args)
	return vim.trim(H.git(dir, args))
end

T["prepare() checks the PR out under the state directory at its head"] = function()
	local err, wt = prepare()
	eq(err, nil)
	eq(wt.root, state_dir .. "/github.com/o/r/7")
	eq(wt.head, fx.head)
	eq(git(wt.root, { "rev-parse", "HEAD" }), fx.head)
	eq(lines(wt.root .. "/app.go"), { "package app", "func A() int { return 2 }" })
	eq(vim.fn.filereadable(wt.root .. "/gone.go"), 0)
	eq(vim.fn.isdirectory(state_dir .. "/github.com/o/r/repo.git"), 1)
end

T["prepare() uses the merge-base with the target branch, like GitHub"] = function()
	local _, wt = prepare()
	-- main はPRの分岐後に進んでいるが、比較元は分岐点になる
	eq(wt.base, fx.fork_point)
end

T["prepare() leaves the user's repository untouched"] = function()
	local refs_before = git(fx.user, { "for-each-ref" })
	prepare()
	eq(git(fx.user, { "for-each-ref" }), refs_before)
	eq(#vim.split(git(fx.user, { "worktree", "list" }), "\n"), 1)
	eq(git(fx.user, { "status", "--porcelain" }), "")
end

-- ユーザーのチェックアウトの .gitignore で無視された依存ディレクトリ（node_modules 等）を作る。
-- .gitignore 自体は未コミットなので、PRのworktreeには無い（無視設定が無くても未追跡に出ないことも確かめる）。
local function user_deps()
	H.write(fx.user, ".gitignore", { "node_modules/", ".venv/" })
	H.write(fx.user, "node_modules/zod/index.d.ts", { "export {}" })
	H.write(fx.user, "apps/api/node_modules/drizzle-orm/index.d.ts", { "export {}" })
	H.write(fx.user, ".venv/bin/python", { "" })
end

T["prepare() links the user's node_modules into the PR checkout"] = function()
	user_deps()
	local _, wt = prepare()
	eq(vim.uv.fs_realpath(wt.root .. "/node_modules"), vim.uv.fs_realpath(fx.user .. "/node_modules"))
	-- PRに無いフォルダの中にはリンクを作らない
	eq(vim.fn.isdirectory(wt.root .. "/apps"), 0)
	-- 既定では node_modules だけ
	eq(vim.uv.fs_lstat(wt.root .. "/.venv"), nil)
	-- リンクはPRの変更として扱われない
	eq(git(wt.root, { "status", "--porcelain" }), "")
	eq(git(fx.user, { "status", "--porcelain" }), "?? .gitignore")
end

T["prepare() keeps the links when the checkout is reused"] = function()
	user_deps()
	local _, first = prepare()
	-- monorepo のパッケージのフォルダ（PRにもある）
	vim.fn.mkdir(first.root .. "/apps/api", "p")
	local _, wt = prepare()
	eq(vim.fn.filereadable(wt.root .. "/node_modules/zod/index.d.ts"), 1)
	eq(vim.fn.filereadable(wt.root .. "/apps/api/node_modules/drizzle-orm/index.d.ts"), 1)
	eq(git(wt.root, { "status", "--porcelain" }), "")
end

T["prepare() never links outside the PR checkout through a symlinked folder"] = function()
	user_deps()
	local _, first = prepare()
	-- PRの作者は worktree の外を指すシンボリックリンクをコミットできる
	local outside = vim.fn.resolve(vim.fn.tempname())
	vim.fn.mkdir(outside .. "/api", "p")
	vim.uv.fs_symlink(outside, first.root .. "/apps")
	prepare()
	eq(vim.uv.fs_lstat(outside .. "/api/node_modules"), nil)
end

T["prepare() points an old link at the current checkout"] = function()
	user_deps()
	local _, first = prepare()
	vim.fn.delete(first.root .. "/node_modules")
	vim.uv.fs_symlink(vim.fn.tempname(), first.root .. "/node_modules")
	local _, wt = prepare()
	eq(vim.fn.filereadable(wt.root .. "/node_modules/zod/index.d.ts"), 1)
end

T["prepare() escapes glob characters in the excluded paths"] = function()
	user_deps()
	H.write(fx.user, "apps/[id]/node_modules/x.d.ts", { "export {}" })
	local _, first = prepare()
	vim.fn.mkdir(first.root .. "/apps/[id]", "p")
	prepare()
	eq(vim.tbl_contains(lines(state_dir .. "/github.com/o/r/repo.git/info/exclude"), "/apps/\\[id\\]/node_modules"), true)
	eq(git(first.root, { "status", "--porcelain" }), "")
end

T["prepare() links the directories named in pr.link_dirs"] = function()
	require("agent-review.config").setup({ pr = { gh = H.FAKE_GH, state_dir = state_dir, link_dirs = { ".venv" } } })
	user_deps()
	local _, wt = prepare()
	eq(vim.fn.filereadable(wt.root .. "/.venv/bin/python"), 1)
	eq(vim.uv.fs_lstat(wt.root .. "/node_modules"), nil)
end

T["prepare() links nothing when pr.link_dirs is false"] = function()
	require("agent-review.config").setup({ pr = { gh = H.FAKE_GH, state_dir = state_dir, link_dirs = false } })
	user_deps()
	local _, wt = prepare()
	eq(vim.uv.fs_lstat(wt.root .. "/node_modules"), nil)
end

T["prepare() reuses the checkout and moves it to a new push"] = function()
	local _, first = prepare()
	local new_head = H.push_pr_update(fx, 7, "app.go", { "package app", "func A() int { return 3 }" })
	local err, second = prepare()
	eq(err, nil)
	eq(second.root, first.root)
	eq(second.head, new_head)
	eq(lines(second.root .. "/app.go"), { "package app", "func A() int { return 3 }" })
end

T["prepare() skips fetching when the PR head is already checked out"] = function()
	local _, first = prepare({ head_sha = fx.head })
	-- GitHubに届かなくても、同じ先頭なら手元のものだけで開ける
	vim.fn.delete(fx.origin, "rf")
	local err, second = prepare({ head_sha = fx.head })
	eq(err, nil)
	eq(second.head, fx.head)
	eq(second.base, first.base)
end

T["prepare() still fetches when GitHub reports a new head"] = function()
	prepare({ head_sha = fx.head })
	local new_head = H.push_pr_update(fx, 7, "app.go", { "package app", "func A() int { return 3 }" })
	local err, wt = prepare({ head_sha = new_head })
	eq(err, nil)
	eq(wt.head, new_head)
end

T["prepare() uses the recorded base commit for merged PRs"] = function()
	-- main にマージコミットで取り込むと、main との merge-base はPRの先頭そのものになり差分が消える
	H.git(fx.work, { "fetch", "-q", "origin", "refs/pull/7/head" })
	H.git(fx.work, { "merge", "-q", "--no-ff", "-m", "merge #7", "FETCH_HEAD" })
	H.git(fx.work, { "push", "-q", "origin", "main" })
	local err, wt = prepare({ state = "MERGED", base_sha = fx.main })
	eq(err, nil)
	eq(wt.base, fx.fork_point)
end

-- main <- parent (part1.go) <- child (PR #8: part2.go) の stacked PR を origin に作る。
local function push_stacked_pr()
	H.git(fx.work, { "switch", "-q", "-c", "parent", fx.main })
	H.write(fx.work, "part1.go", { "package app", "func P1() {}" })
	H.git(fx.work, { "add", "part1.go" })
	H.git(fx.work, { "commit", "-q", "-m", "part 1" })
	local parent_sha = git(fx.work, { "rev-parse", "HEAD" })
	H.git(fx.work, { "push", "-q", "origin", "parent" })

	H.git(fx.work, { "switch", "-q", "-c", "child" })
	H.write(fx.work, "part2.go", { "package app", "func P2() {}" })
	H.git(fx.work, { "add", "part2.go" })
	H.git(fx.work, { "commit", "-q", "-m", "part 2" })
	local child_sha = git(fx.work, { "rev-parse", "HEAD" })
	H.git(fx.work, { "push", "-q", "origin", "HEAD:refs/pull/8/head" })
	H.git(fx.work, { "switch", "-q", "main" })
	return parent_sha, child_sha
end

T["prepare() diffs a stacked PR against its non-default base branch"] = function()
	local parent_sha, child_sha = push_stacked_pr()
	local err, wt = prepare({ number = 8, base_ref = "parent", base_sha = parent_sha, head_sha = child_sha })
	eq(err, nil)
	eq(wt.head, child_sha)
	eq(wt.base, parent_sha)
end

T["prepare() refetches when the PR base changes even if the head stays the same"] = function()
	local parent_sha, child_sha = push_stacked_pr()
	-- 最初は main をベースとして開いた状態にする
	local err1, first = prepare({ number = 8, base_ref = "main", base_sha = fx.main, head_sha = child_sha })
	eq(err1, nil)
	eq(first.base, fx.main)
	-- 同じ head_sha のままベースが parent に変わった時、キャッシュで飛ばさず再取得する
	local err2, second = prepare({ number = 8, base_ref = "parent", base_sha = parent_sha, head_sha = child_sha })
	eq(err2, nil)
	eq(second.base, parent_sha)
end

T["prepare() falls back to base_sha when a stacked PR's base branch was deleted"] = function()
	local parent_sha, child_sha = push_stacked_pr()
	-- 先に mirror を作ってから、origin の parent ブランチを削除（親PRがマージされ削除された状態）
	prepare({ number = 7, base_ref = "main", base_sha = fx.main, head_sha = fx.head })
	H.git(fx.work, { "push", "-q", "origin", "--delete", "parent" })
	local err, wt = prepare({
		number = 8,
		base_ref = "parent",
		base_sha = parent_sha,
		head_sha = child_sha,
		state = "CLOSED",
	})
	eq(err, nil)
	eq(wt.head, child_sha)
	eq(wt.base, parent_sha)
end

T["prepare() reports a PR that cannot be fetched"] = function()
	local done, err = false, nil
	mirror().prepare(repo, { number = 404, base_ref = "main", state = "OPEN" }, function(e)
		done, err = true, e
	end)
	vim.wait(20000, function()
		return done
	end, 20)
	eq(err ~= nil, true)
	eq(err:match("#404") ~= nil, true)
end

T["remove() deletes the checkout"] = function()
	local _, wt = prepare()
	local done = false
	mirror().remove(repo, 7, function()
		done = true
	end)
	vim.wait(10000, function()
		return done
	end, 20)
	eq(vim.fn.isdirectory(wt.root), 0)
	eq(git(state_dir .. "/github.com/o/r/repo.git", { "worktree", "list" }):find("github.com/o/r/7", 1, true), nil)
end

T["checkouts() lists the PRs checked out for the repository"] = function()
	prepare()
	eq(mirror().checkouts(repo), { 7 })
end

return T
