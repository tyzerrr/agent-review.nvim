local H = dofile("tests/helpers.lua")
local eq = MiniTest.expect.equality
local child = H.new_child()

local fx, state_dir, gh_dir

local function pull(number, head)
	return {
		number = number,
		title = "Feature " .. number,
		html_url = "https://github.com/o/r/pull/" .. number,
		state = "open",
		merged_at = vim.NIL,
		user = { login = "alice" },
		head = { ref = "feature", sha = head },
		base = { ref = "main", sha = fx.main },
	}
end

local THREAD = {
	id = "T1",
	path = "app.go",
	line = 2,
	startLine = vim.NIL,
	originalLine = 2,
	diffSide = "RIGHT",
	startDiffSide = vim.NIL,
	isResolved = false,
	isOutdated = false,
	subjectType = "LINE",
	comments = {
		nodes = {
			{
				id = "C1",
				databaseId = 1,
				author = { login = "bob" },
				body = "Why 2?",
				createdAt = "2026-10-01T00:00:00Z",
				url = "u",
				replyTo = vim.NIL,
			},
		},
	},
}

local FILE_THREAD = {
	id = "TF",
	path = "app.go",
	line = vim.NIL,
	startLine = vim.NIL,
	originalLine = vim.NIL,
	diffSide = "RIGHT",
	startDiffSide = vim.NIL,
	isResolved = false,
	isOutdated = false,
	subjectType = "FILE",
	comments = {
		nodes = {
			{
				id = "CF",
				databaseId = 2,
				author = { login = "carol" },
				body = "Split this file?",
				createdAt = "2026-10-01T00:00:00Z",
				url = "u",
				replyTo = vim.NIL,
			},
		},
	},
}

local function comments_body(threads)
	return {
		data = {
			repository = {
				pullRequest = {
					id = "PR_node_7",
					title = "Feature 7",
					body = "desc",
					createdAt = "2026-09-30T00:00:00Z",
					updatedAt = "2026-10-01T00:00:00Z",
					author = { login = "alice" },
					reviewThreads = { pageInfo = { hasNextPage = false }, nodes = threads or { THREAD } },
					reviews = { nodes = {} },
					comments = { nodes = {} },
				},
			},
		},
	}
end

local function set_gh(rules)
	gh_dir = H.fake_gh(rules)
	child.lua("vim.env.FAKE_GH_DIR = ...", { gh_dir })
end

-- 送信（mutation）への応答。data は alias ごとの結果、errors は失敗した alias。
local function rules(mutation, threads)
	return {
		{ match = { "repos/o/r/pulls/7" }, headers = { ETag = '"h1"' }, body = pull(7, fx.head) },
		{
			match = { "graphql", "mutation" },
			body = mutation or {
				data = {
					review = { pullRequestReview = { id = "R1", url = "https://github.com/o/r/pull/7#pullrequestreview-1" } },
					reply1 = { comment = { id = "C9" } },
					resolve1 = { thread = { id = "T1", isResolved = true } },
				},
			},
		},
		{ match = { "graphql", "reviewThreads" }, body = comments_body(threads) },
	}
end

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			child.setup()
			fx = H.github_fixture(7)
			state_dir = vim.fn.resolve(vim.fn.tempname())
			child.lua(
				[[
				local user, gitconfig, gh, state = ...
				vim.env.GIT_CONFIG_GLOBAL = gitconfig
				vim.cmd.cd(user)
				vim.g.mapleader = " "
				require("agent-review").setup({ pr = { gh = gh, state_dir = state } })
				_G.msgs = {}
				vim.notify = function(m, l) table.insert(_G.msgs, { m, l }) end
			]],
				{ fx.user, fx.gitconfig, H.FAKE_GH, state_dir }
			)
			set_gh(rules())
		end,
		post_once = child.stop,
	},
})

local function open_pr()
	child.cmd("AgentReviewPR 7")
	eq(child.lua([[return vim.wait(20000, function()
		local s = require("agent-review")._session
		return s ~= nil and s:valid() and s.pr.threads ~= nil
	end, 20)]]), true)
	child.lua("vim.wait(50)")
end

local function show(rel)
	child.lua([[require("agent-review")._session:show(...)]], { rel })
	child.lua("vim.wait(50)")
end

local function focus(side, line)
	child.lua(
		[[local side, line = ...
		local s = require("agent-review")._session
		local win = side == "left" and s.left_win or s.right_win
		vim.api.nvim_set_current_win(win)
		vim.api.nvim_win_set_cursor(win, { line, 0 })]],
		{ side, line }
	)
end

---入力窓に本文を書いて :w する。
local function write_compose(lines)
	eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative ~= ""]]), true)
	child.lua([[vim.api.nvim_buf_set_lines(0, 0, -1, false, ...)]], { lines })
	child.cmd("write")
	child.lua("vim.wait(50)")
end

local function draft()
	return child.lua([[return require("agent-review.pr.draft").load(require("agent-review")._session.pr.repo, 7)]])
end

---ファイル全体へのコメント（1行目の下に、その行へのコメントより先に出す）。
local function file_marks(side)
	return child.lua(
		[[
		local side = ...
		local s = require("agent-review")._session
		local buf = vim.api.nvim_win_get_buf(side == "left" and s.left_win or s.right_win)
		local out = {}
		for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, require("agent-review.pr.threads").ns, 0, -1, { details = true })) do
			for _, l in ipairs(m[4].virt_lines or {}) do
				local text = table.concat(vim.tbl_map(function(c) return c[1] end, l), "")
				if text:find("file · ", 1, true) or text:find("draft (file)", 1, true) then
					table.insert(out, { line = m[2] + 1, text = text })
				end
			end
		end
		return out
	]],
		{ side }
	)
end

local function marks(side)
	return child.lua(
		[[
		local side = ...
		local s = require("agent-review")._session
		local buf = vim.api.nvim_win_get_buf(side == "left" and s.left_win or s.right_win)
		local out = {}
		for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, require("agent-review.pr.threads").ns, 0, -1, { details = true })) do
			table.insert(out, { line = m[2] + 1, text = table.concat(vim.tbl_map(function(c) return c[1] end, (m[4].virt_lines or {})[1] or {}), "") })
		end
		return out
	]],
		{ side }
	)
end

local function last_msg()
	return child.lua_get("_G.msgs[#_G.msgs]")
end

local function mutation_calls()
	return vim.tbl_filter(function(c)
		return c.args[2] == "graphql" and c.stdin:find("mutation", 1, true) ~= nil
	end, H.gh_calls(gh_dir))
end

T["comment"] = MiniTest.new_set()

T["comment"]["<leader>da drafts a comment on the cursor line of the PR side"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "Please add a doc comment.", "", "Thanks!" })
	local d = draft()
	eq(#d.comments, 1)
	eq({ d.comments[1].path, d.comments[1].line, d.comments[1].side, d.comments[1].body }, {
		"new.go",
		2,
		"RIGHT",
		"Please add a doc comment.\n\nThanks!",
	})
	-- 入力窓は閉じ、行には下書きの印が出る
	eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
	local m = marks("right")
	eq(#m, 1)
	eq(m[1].line, 2)
	eq(m[1].text:find("draft", 1, true) ~= nil and m[1].text:find("Please add", 1, true) ~= nil, true)
end

T["comment"]["a visual selection drafts a multi-line comment"] = function()
	open_pr()
	show("long.go")
	focus("right", 2)
	child.type_keys("Vj", " da")
	write_compose({ "These two lines" })
	local c = draft().comments[1]
	eq({ c.start_line, c.line }, { 2, 3 })
end

T["comment"]["the base window drafts a comment on the removed side"] = function()
	open_pr()
	show("gone.go")
	focus("left", 4)
	child.type_keys(" da")
	write_compose({ "Was this used?" })
	local c = draft().comments[1]
	eq({ c.path, c.line, c.side }, { "gone.go", 4, "LEFT" })
	eq(#marks("left"), 1)
end

T["comment"]["refuses lines GitHub does not show in the diff"] = function()
	open_pr()
	show("long.go")
	focus("right", 14)
	child.type_keys(" da")
	eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
	eq(last_msg()[1]:find("diff", 1, true) ~= nil, true)
	eq(#draft().comments, 0)
end

T["comment"]["q cancels without saving"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	child.lua([[vim.api.nvim_buf_set_lines(0, 0, -1, false, { "not sent" })]])
	child.type_keys("<Esc>", "q")
	eq(child.lua_get([[vim.api.nvim_win_get_config(0).relative]]), "")
	eq(#draft().comments, 0)
end

T["comment"]["the same line reopens the draft; saving it empty deletes it"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "first" })
	focus("right", 2)
	child.type_keys(" da")
	eq(child.lua_get([[vim.api.nvim_buf_get_lines(0, 0, -1, false)]]), { "first" })
	write_compose({ "second" })
	eq(#draft().comments, 1)
	eq(draft().comments[1].body, "second")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "" })
	eq(#draft().comments, 0)
	eq(#marks("right"), 0)
end

T["comment"]["drafts survive closing and reopening the PR"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "kept" })
	child.lua([[require("agent-review").close()]])
	open_pr()
	show("new.go")
	eq(#marks("right"), 1)
end

T["file comment"] = MiniTest.new_set()

T["file comment"]["<leader>dA drafts a comment on the whole file, shown under the first line"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" dA")
	eq(child.lua_get([[vim.api.nvim_win_get_config(0).title[1][1] ]]):find("new.go", 1, true) ~= nil, true)
	write_compose({ "Needs tests." })
	local d = draft()
	eq(#d.comments, 1)
	eq({ d.comments[1].path, d.comments[1].subject, d.comments[1].body, d.comments[1].line }, { "new.go", "FILE", "Needs tests.", nil })
	local m = file_marks("right")
	eq(#m, 1)
	eq(m[1].line, 1)
	eq(m[1].text:find("Needs tests.", 1, true) ~= nil, true)
	-- 行への下書きは増えない（印はファイルへのコメントの1つだけ）
	eq(#marks("right"), 1)
end

T["file comment"]["works from the base window and reopens the same draft"] = function()
	open_pr()
	show("app.go")
	focus("left", 1)
	child.type_keys(" dA")
	write_compose({ "first" })
	focus("right", 2)
	child.type_keys(" dA")
	eq(child.lua_get([[vim.api.nvim_buf_get_lines(0, 0, -1, false)]]), { "first" })
	write_compose({ "second" })
	eq(#draft().comments, 1)
	eq(draft().comments[1].body, "second")
	focus("right", 2)
	child.type_keys(" dA")
	write_compose({ "" })
	eq(#draft().comments, 0)
	eq(file_marks("right"), {})
end

T["file comment"]["a file comment does not replace a line comment on line 1"] = function()
	open_pr()
	show("new.go")
	focus("right", 1)
	child.type_keys(" da")
	write_compose({ "line one" })
	focus("right", 1)
	child.type_keys(" dA")
	eq(child.lua_get([[vim.api.nvim_buf_get_lines(0, 0, -1, false)]]), { "" })
	write_compose({ "whole file" })
	eq(#draft().comments, 2)
end

T["file comment"]["file threads from GitHub show under the first line and open from line 1"] = function()
	set_gh(rules(nil, { THREAD, FILE_THREAD }))
	open_pr()
	show("app.go")
	local m = file_marks("right")
	eq(#m, 1)
	eq(m[1].line, 1)
	eq(m[1].text:find("carol", 1, true) ~= nil and m[1].text:find("Split this file?", 1, true) ~= nil, true)
	-- 左の対応する行にも同じ行数の空行を足して並びを保つ
	eq(
		child.lua([[local s = require("agent-review")._session
			local buf = vim.api.nvim_win_get_buf(s.left_win)
			local ns = vim.api.nvim_get_namespaces()["agent-review-comment-pad"]
			local out = {}
			for _, x in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
				out[x[2] + 1] = #x[4].virt_lines
			end
			return out[1] ]]),
		1
	)
	focus("right", 1)
	child.type_keys(" dc")
	local float = child.lua_get([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")]])
	eq(float:find("Split this file?", 1, true) ~= nil, true)
	eq(float:find("app.go (file)", 1, true) ~= nil, true)
	child.type_keys("r")
	write_compose({ "Later." })
	eq(draft().replies, { { thread_id = "TF", body = "Later." } })
end

T["file comment"]["]r stops at file comments on the first line"] = function()
	set_gh(rules(nil, { FILE_THREAD }))
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys("]r")
	eq(
		child.lua([[local s = require("agent-review")._session
			local w = vim.api.nvim_get_current_win()
			return { s.current_rel, w == s.right_win and "RIGHT" or "LEFT", vim.api.nvim_win_get_cursor(w)[1] }]]),
		{ "app.go", "RIGHT", 1 }
	)
end

T["thread"] = MiniTest.new_set()

T["thread"]["r in the thread window drafts a reply and R toggles resolving"] = function()
	open_pr()
	show("app.go")
	focus("right", 2)
	child.type_keys(" dc")
	child.type_keys("r")
	write_compose({ "Product asked for it." })
	eq(draft().replies, { { thread_id = "T1", body = "Product asked for it." } })
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.right_win)]])
	child.type_keys(" dc")
	local float = child.lua_get([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")]])
	eq(float:find("Product asked for it.", 1, true) ~= nil, true)
	child.type_keys("R")
	eq(draft().resolve, { T1 = true })
	child.type_keys("q")
	local m = marks("right")
	eq(m[1].text:find("will resolve", 1, true) ~= nil, true)
	eq(m[1].text:find("draft reply", 1, true) ~= nil, true)
end

T["jump"] = MiniTest.new_set()

T["jump"]["]r and [r include drafted comments alongside unresolved threads"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "draft here" })
	-- new.go:2 (draft) から ]r → 折り返して app.go:2 (T1) へ
	child.type_keys("]r")
	eq(
		child.lua([[local s = require("agent-review")._session
			local w = vim.api.nvim_get_current_win()
			return { s.current_rel, w == s.right_win and "RIGHT" or "LEFT", vim.api.nvim_win_get_cursor(w)[1] }]]),
		{ "app.go", "RIGHT", 2 }
	)
	-- app.go:2 から ]r → new.go:2 (draft) へ
	child.type_keys("]r")
	eq(
		child.lua([[local s = require("agent-review")._session
			local w = vim.api.nvim_get_current_win()
			return { s.current_rel, w == s.right_win and "RIGHT" or "LEFT", vim.api.nvim_win_get_cursor(w)[1] }]]),
		{ "new.go", "RIGHT", 2 }
	)
end

T["submit"] = MiniTest.new_set()

local function draft_everything()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "new comment" })
	show("app.go")
	focus("right", 2)
	child.type_keys(" dc", "r")
	write_compose({ "a reply" })
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.right_win)]])
	child.type_keys(" dc", "R", "q")
end

T["submit"][":AgentReviewPRSubmit approve sends everything in one request"] = function()
	draft_everything()
	child.cmd("AgentReviewPRSubmit approve")
	eq(child.lua_get([[vim.api.nvim_win_get_config(0).title[1][1] ]]):find("APPROVE", 1, true) ~= nil, true)
	write_compose({ "LGTM" })
	child.lua("vim.wait(1000, function() return #require('agent-review.pr.draft').load(require('agent-review')._session.pr.repo, 7).comments == 0 end)")
	local calls = mutation_calls()
	eq(#calls, 1)
	local sent = vim.json.decode(calls[1].stdin)
	eq(sent.query:find("addPullRequestReview", 1, true) ~= nil, true)
	eq(sent.query:find("addPullRequestReviewThreadReply", 1, true) ~= nil, true)
	eq(sent.query:find("resolveReviewThread", 1, true) ~= nil, true)
	eq(sent.variables.prId, "PR_node_7")
	eq(sent.variables.commit, fx.head)
	eq(sent.variables.event, "APPROVE")
	eq(sent.variables.body, "LGTM")
	eq(sent.variables.threads, { { path = "new.go", line = 2, side = "RIGHT", body = "new comment" } })
	eq(sent.variables.reply1, { pullRequestReviewThreadId = "T1", body = "a reply" })
	eq(sent.variables.resolve1, "T1")
	-- 送信できたら下書きは空になり、コメントを取り直す
	local d = draft()
	eq({ #d.comments, #d.replies, vim.tbl_count(d.resolve) }, { 0, 0, 0 })
	eq(last_msg()[1]:find("submitted", 1, true) ~= nil, true)
end

T["submit"]["keeps the drafts when GitHub rejects the request"] = function()
	set_gh(rules({ data = vim.NIL, errors = { { message = "Can not approve your own pull request", path = { "review" } } } }))
	draft_everything()
	child.cmd("AgentReviewPRSubmit approve")
	write_compose({ "" })
	child.lua("vim.wait(1000)")
	local d = draft()
	eq({ #d.comments, #d.replies, vim.tbl_count(d.resolve) }, { 1, 1, 1 })
	eq(last_msg()[1]:find("Can not approve your own pull request", 1, true) ~= nil, true)
	eq(last_msg()[2], vim.log.levels.ERROR)
end

T["submit"]["drops only the parts that went through"] = function()
	set_gh(rules({
		data = { review = { pullRequestReview = { id = "R1", url = "u" } }, reply1 = { comment = { id = "C9" } }, resolve1 = vim.NIL },
		errors = { { message = "Resource not accessible", path = { "resolve1" } } },
	}))
	draft_everything()
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "see comments" })
	child.lua("vim.wait(1000)")
	local d = draft()
	eq({ #d.comments, #d.replies, d.resolve }, { 0, 0, { T1 = true } })
end

T["submit"]["without a verdict only replies and resolves are sent"] = function()
	open_pr()
	show("app.go")
	focus("right", 2)
	child.type_keys(" dc", "R", "q")
	child.cmd("AgentReviewPRSubmit")
	child.lua("vim.wait(1000)")
	local sent = vim.json.decode(mutation_calls()[1].stdin)
	eq(sent.query:find("addPullRequestReview(", 1, true), nil)
	eq(sent.variables.resolve1, "T1")
end

---ファイルへのコメントを含む送信の各段階への応答。nil の段階は失敗（errors）にする。
local function file_rules(o)
	local function stage(data, alias)
		return data and { data = data } or { data = { [alias] = vim.NIL }, errors = { { message = alias .. " failed", path = { alias } } } }
	end
	local list = {
		{ match = { "graphql", "deletePullRequestReview" }, body = o.delete == false and { data = vim.NIL, errors = { { message = "nope" } } } or {
			data = { deletePullRequestReview = { clientMutationId = vim.NIL } },
		} },
		{ match = { "graphql", "addPullRequestReviewThread(" }, body = stage(o.file, "file1") },
		{ match = { "graphql", "submitPullRequestReview(" }, body = stage(o.submit, "review") },
		{ match = { "graphql", "addPullRequestReview(" }, body = stage(o.pending, "review") },
	}
	vim.list_extend(list, rules())
	return list
end

local OK = {
	pending = { review = { pullRequestReview = { id = "R1" } } },
	file = { file1 = { thread = { id = "T9" } } },
	submit = { review = { pullRequestReview = { id = "R1", url = "https://github.com/o/r/pull/7#pullrequestreview-1" } } },
}

local function draft_line_and_file()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "line comment" })
	child.type_keys(" dA")
	write_compose({ "file comment" })
end

local function sent_mutations()
	return vim.tbl_map(function(c)
		return vim.json.decode(c.stdin)
	end, mutation_calls())
end

T["submit"]["file comments go into a pending review that is submitted only after they are all in"] = function()
	set_gh(file_rules(OK))
	draft_line_and_file()
	child.cmd("AgentReviewPRSubmit request_changes")
	write_compose({ "please fix" })
	child.lua("vim.wait(2000, function() return #require('agent-review.pr.draft').load(require('agent-review')._session.pr.repo, 7).comments == 0 end)")
	local m = sent_mutations()
	eq(#m, 3)
	-- 1: 行へのコメントと commit を指定した保留中のレビュー（event なし）
	eq(m[1].query:find("addPullRequestReview(", 1, true) ~= nil, true)
	eq(m[1].query:find("event", 1, true), nil)
	eq(m[1].variables.commit, fx.head)
	eq(m[1].variables.threads, { { path = "new.go", line = 2, side = "RIGHT", body = "line comment" } })
	-- 2: そのレビューへのファイルのスレッド
	eq(m[2].variables.file1, { pullRequestReviewId = "R1", path = "new.go", body = "file comment", subjectType = "FILE" })
	-- 3: そのレビューを（pullRequestId ではなくIDで）出す
	eq(m[3].query:find("submitPullRequestReview(input: {pullRequestReviewId: $reviewId", 1, true) ~= nil, true)
	eq({ m[3].variables.reviewId, m[3].variables.event, m[3].variables.body }, { "R1", "REQUEST_CHANGES", "please fix" })
	local d = draft()
	eq({ #d.comments, d.summary }, { 0, "" })
	eq(last_msg()[1]:find("pullrequestreview-1", 1, true) ~= nil, true)
end

T["submit"]["a rejected file comment discards the pending review and keeps every draft"] = function()
	set_gh(file_rules({ pending = OK.pending, submit = OK.submit }))
	draft_line_and_file()
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "summary" })
	child.lua("vim.wait(2000, function() return (_G.msgs[#_G.msgs] or {})[2] == vim.log.levels.ERROR end)")
	local m = sent_mutations()
	eq(#m, 3)
	eq(m[3].query:find("deletePullRequestReview", 1, true) ~= nil, true)
	eq(m[3].variables.id, "R1")
	for _, q in ipairs(m) do
		eq(q.query:find("submitPullRequestReview", 1, true), nil)
	end
	local d = draft()
	eq({ #d.comments, d.summary }, { 2, "summary" })
	eq(last_msg()[1]:find("nothing was sent", 1, true) ~= nil, true)
end

T["submit"]["a file comment GitHub returns no thread for counts as rejected"] = function()
	-- PRに無いパスへのファイルコメントは、エラーではなく thread = null で返ってくる
	set_gh(file_rules({ pending = OK.pending, file = { file1 = { thread = vim.NIL } }, submit = OK.submit }))
	draft_line_and_file()
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "" })
	child.lua("vim.wait(2000, function() return (_G.msgs[#_G.msgs] or {})[2] == vim.log.levels.ERROR end)")
	local m = sent_mutations()
	eq(m[#m].query:find("deletePullRequestReview", 1, true) ~= nil, true)
	eq(#draft().comments, 2)
	eq(last_msg()[1]:find("new.go", 1, true) ~= nil, true)
end

T["submit"]["a failed submit discards the pending review and keeps every draft"] = function()
	set_gh(file_rules({ pending = OK.pending, file = OK.file }))
	draft_line_and_file()
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "summary" })
	child.lua("vim.wait(2000, function() return (_G.msgs[#_G.msgs] or {})[2] == vim.log.levels.ERROR end)")
	local m = sent_mutations()
	eq(#m, 4)
	eq(m[4].variables.id, "R1")
	local d = draft()
	eq({ #d.comments, d.summary }, { 2, "summary" })
	eq(last_msg()[1]:find("nothing was sent", 1, true) ~= nil, true)
end

T["submit"]["stops when the pending review cannot be created"] = function()
	-- 例: GitHub上に自分の保留中のレビューが既にある
	set_gh(file_rules({ file = OK.file, submit = OK.submit }))
	draft_line_and_file()
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "summary" })
	child.lua("vim.wait(2000, function() return (_G.msgs[#_G.msgs] or {})[2] == vim.log.levels.ERROR end)")
	eq(#sent_mutations(), 1)
	eq(#draft().comments, 2)
end

T["submit"]["says so when the pending review could not be discarded"] = function()
	set_gh(file_rules({ pending = OK.pending, file = OK.file, delete = false }))
	draft_line_and_file()
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "" })
	child.lua("vim.wait(2000, function() return (_G.msgs[#_G.msgs] or {})[2] == vim.log.levels.ERROR end)")
	eq(last_msg()[1]:find("pending review is left on GitHub", 1, true) ~= nil, true)
	eq(#draft().comments, 2)
end

T["submit"]["drafts written while a submit is in flight are kept"] = function()
	open_pr()
	show("new.go")
	focus("right", 2)
	child.type_keys(" da")
	write_compose({ "sent" })
	-- 送信の応答が来る前に別の行の下書きを足す
	child.lua([[
		local gh = require("agent-review.pr.gh")
		local orig = gh.graphql_raw
		gh.graphql_raw = function(q, v, cb, o)
			local d = require("agent-review.pr.draft")
			local s = require("agent-review")._session
			local cur = d.load(s.pr.repo, 7)
			table.insert(cur.comments, { id = "late", path = "new.go", line = 1, side = "RIGHT", body = "late" })
			d.save(s.pr.repo, 7, cur)
			return orig(q, v, cb, o)
		end
	]])
	child.cmd("AgentReviewPRSubmit comment")
	write_compose({ "" })
	child.lua("vim.wait(2000, function() return (_G.msgs[#_G.msgs] or {})[1]:find('submitted', 1, true) ~= nil end)")
	local d = draft()
	eq(#d.comments, 1)
	eq(d.comments[1].id, "late")
end

T["submit"]["draft ids differ between Neovim processes"] = function()
	local a = child.lua_get([[require("agent-review.pr.draft").new_id()]])
	local other = H.new_child()
	other.setup()
	local b = other.lua_get([[require("agent-review.pr.draft").new_id()]])
	other.stop()
	eq(a ~= b, true)
end

T["submit"]["nothing to submit says so"] = function()
	open_pr()
	child.cmd("AgentReviewPRSubmit")
	eq(last_msg()[1]:find("nothing to submit", 1, true) ~= nil, true)
	eq(#mutation_calls(), 0)
end

return T
