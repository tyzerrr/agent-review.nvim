local H = dofile("tests/helpers.lua")
local eq = MiniTest.expect.equality
local child = H.new_child()

local root

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			child.setup()
			root = H.make_repo({ ["a.txt"] = { "a1", "a2" }, ["sub/b.txt"] = { "b1", "b2", "b3" } })
			H.write(root, "a.txt", { "a1", "A2" })
			H.write(root, "sub/b.txt", { "b1", "B2", "b3" })
			child.lua(
				[[
				vim.cmd.cd(...)
				require("agent-review").setup({})
			]],
				{ root }
			)
		end,
		post_once = child.stop,
	},
})

---エージェントの入口を呼ぶ（スクリプトが --remote-expr で呼ぶのと同じ形）。
local function cli(args, cwd)
	local out = child.lua([[return require("agent-review.agent").cli(...)]], { args, cwd or root })
	eq(type(out), "string")
	return vim.json.decode(out)
end

local function status()
	return cli({ "status" })
end

T["status says when no review is open"] = function()
	local s = status()
	eq({ s.ok, s.open }, { true, false })
end

T["open starts a review and status describes it"] = function()
	local r = cli({ "open" })
	eq(r.ok, true)
	local s = status()
	eq({ s.open, s.root, s.mode, s.base }, { true, root, "working", "HEAD" })
	eq(
		vim.tbl_map(function(f)
			return { f.path, f.status, f.viewed }
		end, s.files),
		{ { "sub/b.txt", "M", false }, { "a.txt", "M", false } }
	)
	eq(type(s.current.path), "string")
end

T["open jumps to a file and line given relative to the agent's directory"] = function()
	cli({ "open", "b.txt:2" }, root .. "/sub")
	local s = status()
	eq({ s.current.path, s.current.line, s.current.side }, { "sub/b.txt", 2, "work" })
	eq(child.lua_get([[vim.api.nvim_get_current_win() == require("agent-review")._session.right_win]]), true)
end

T["open accepts an absolute path and moves within an open review"] = function()
	cli({ "open" })
	cli({ "open", root .. "/a.txt:2" })
	local s = status()
	eq({ s.current.path, s.current.line }, { "a.txt", 2 })
end

T["open reviews the agent's repository even when Neovim is elsewhere"] = function()
	local other = H.make_repo({ ["x.txt"] = { "x" } })
	H.write(other, "x.txt", { "X" })
	cli({ "open" }, other)
	local s = status()
	eq({ s.root, s.files[1].path }, { other, "x.txt" })
	-- 別のリポジトリを開くと、前のレビューは閉じて開き直す
	cli({ "open" }, root)
	eq(status().root, root)
end

T["open reports why nothing opened"] = function()
	local clean = H.make_repo({ ["c.txt"] = { "c" } })
	local r = cli({ "open" }, clean)
	eq(r.ok, false)
	eq(r.error:find("no changes", 1, true) ~= nil, true)
	eq(status().open, false)
end

T["open refuses a path outside the repository"] = function()
	local r = cli({ "open", "/etc/hosts" })
	eq(r.ok, false)
	eq(r.error:find("outside", 1, true) ~= nil, true)
end

T["open --base compares against another revision"] = function()
	H.git(root, { "commit", "-qam", "second" })
	H.write(root, "a.txt", { "a1", "A2", "a3" })
	cli({ "open", "--base", "HEAD~1" })
	local s = status()
	eq({ s.mode, s.base }, { "rev", "HEAD~1" })
	eq(#s.files, 2)
end

T["branch opens the branch since its base"] = function()
	H.git(root, { "checkout", "-qb", "feature" })
	H.git(root, { "commit", "-qam", "feature work" })
	cli({ "branch", "--base", "main" })
	local s = status()
	eq({ s.mode, #s.files }, { "branch", 2 })
end

T["refresh picks up new changes"] = function()
	cli({ "open" })
	H.write(root, "new.txt", { "n" })
	eq(cli({ "refresh" }).ok, true)
	local paths = vim.tbl_map(function(f)
		return f.path
	end, status().files)
	eq(vim.tbl_contains(paths, "new.txt"), true)
end

T["close ends the review"] = function()
	cli({ "open" })
	eq(cli({ "close" }).ok, true)
	eq(status().open, false)
end

T["unknown commands list the ones that exist"] = function()
	local r = cli({ "dance" })
	eq(r.ok, false)
	eq(r.error:find("status", 1, true) ~= nil and r.error:find("open", 1, true) ~= nil, true)
end

T["status names the pull request under review"] = function()
	local fx = H.github_fixture(7)
	local gh_dir = H.fake_gh({
		{
			match = { "repos/o/r/pulls/7" },
			body = {
				number = 7,
				title = "Feature 7",
				html_url = "https://github.com/o/r/pull/7",
				state = "open",
				merged_at = vim.NIL,
				user = { login = "alice" },
				head = { ref = "feature", sha = fx.head },
				base = { ref = "main", sha = fx.main },
			},
		},
		{ match = { "graphql", "reviewThreads" }, body = { data = { repository = { pullRequest = { id = "PR_7", reviewThreads = { nodes = {} } } } } } },
	})
	child.lua(
		[[
		local user, gitconfig, gh, state, gh_dir = ...
		vim.env.GIT_CONFIG_GLOBAL = gitconfig
		vim.env.FAKE_GH_DIR = gh_dir
		vim.cmd.cd(user)
		require("agent-review").setup({ pr = { gh = gh, state_dir = state } })
		vim.cmd("AgentReviewPR 7")
		vim.wait(20000, function()
			local s = require("agent-review")._session
			return s ~= nil and s:valid() and s.pr ~= nil
		end, 20)
	]],
		{ fx.user, fx.gitconfig, H.FAKE_GH, vim.fn.tempname(), gh_dir }
	)
	local pr = status().pr
	eq({ pr.number, pr.title, pr.url, pr.head, pr.base }, { 7, "Feature 7", "https://github.com/o/r/pull/7", "feature", "main" })
end

T["status shows viewed marks"] = function()
	cli({ "open", "a.txt" })
	child.lua([[require("agent-review").toggle_viewed()]])
	local viewed = {}
	for _, f in ipairs(status().files) do
		viewed[f.path] = f.viewed
	end
	eq(viewed, { ["a.txt"] = true, ["sub/b.txt"] = false })
end

return T
