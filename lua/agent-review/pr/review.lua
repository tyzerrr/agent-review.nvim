local changes = require("agent-review.changes")
local compose = require("agent-review.pr.compose")
local draft = require("agent-review.pr.draft")
local gh = require("agent-review.pr.gh")

-- レビューを書く操作。コメント・返信・解決はすべて下書きに溜め、submit でまとめて1回のGraphQLで送る。
local M = {}

local api = vim.api

local function notify(msg, level)
	vim.notify("[agent-review] " .. msg, level or vim.log.levels.INFO)
end

-- GitHubは変更行の前後この行数までをdiffとして表示し、そこにしかコメントを付けられない。
local CONTEXT = 3

---GitHubのdiffに表示される（＝コメントできる）行か。
local function commentable(s, rel, side, line)
	local f = s:file(rel)
	if not f then
		return false
	end
	local c = changes.compute(s.root, s.base_sha, f)
	for _, h in ipairs(c.hunks) do
		local start = side == "LEFT" and h.base_start or h.work_start
		local count = side == "LEFT" and h.base_count or h.work_count
		if line >= start - CONTEXT + (count == 0 and 1 or 0) and line <= start + math.max(count, 1) - 1 + CONTEXT then
			return true
		end
	end
	return false
end

local function refresh_view(s)
	require("agent-review.pr.threads").annotate(s)
end

local function split(body)
	return body ~= "" and vim.split(body, "\n", { plain = true }) or {}
end

local function is_file(c)
	return c.subject == "FILE"
end
M.is_file = is_file

---カーソル行（またはl1〜l2）にコメントを書く。同じ場所の下書きがあればそれを編集する。
---@param s AgentReviewSession
function M.comment(s, win, l1, l2)
	local side = win == s.left_win and "LEFT" or "RIGHT"
	local rel = s.current_rel
	if not (rel and s:file(rel)) then
		return notify("comments can only be added to files changed in the PR", vim.log.levels.WARN)
	end
	if side == "LEFT" and vim.b[api.nvim_win_get_buf(win)].agent_review_side ~= "base" then
		return notify("this file has no base side to comment on", vim.log.levels.WARN)
	end
	if l1 > l2 then
		l1, l2 = l2, l1
	end
	for _, line in ipairs(l1 == l2 and { l1 } or { l1, l2 }) do
		if not commentable(s, rel, side, line) then
			return notify(
				("GitHub only accepts comments on lines shown in the diff (changes and %d lines around them)"):format(CONTEXT),
				vim.log.levels.WARN
			)
		end
	end
	local repo, n = s.pr.repo, s.pr.meta.number
	local start_line = l1 < l2 and l1 or nil
	local function same(c)
		return not is_file(c) and c.path == rel and c.side == side and c.line == l2 and c.start_line == start_line
	end
	local existing
	for _, c in ipairs(draft.load(repo, n).comments) do
		if same(c) then
			existing = c
		end
	end
	local where = start_line and ("%s:%d-%d"):format(rel, l1, l2) or ("%s:%d"):format(rel, l2)
	compose.open({
		title = (" Comment on %s%s "):format(where, side == "LEFT" and " (base)" or ""),
		lines = existing and split(existing.body) or {},
		on_save = function(body)
			local d = draft.load(repo, n)
			d.comments = vim.tbl_filter(function(c)
				return not same(c)
			end, d.comments)
			if body ~= "" then
				table.insert(d.comments, { id = draft.new_id(), path = rel, line = l2, start_line = start_line, side = side, body = body })
			end
			draft.save(repo, n, d)
			refresh_view(s)
		end,
	})
end

---表示中のファイル全体にコメントを書く（1ファイルに下書き1つ）。
---@param s AgentReviewSession
function M.comment_file(s)
	local rel = s.current_rel
	if not (rel and s:file(rel)) then
		return notify("comments can only be added to files changed in the PR", vim.log.levels.WARN)
	end
	local repo, n = s.pr.repo, s.pr.meta.number
	local function same(c)
		return is_file(c) and c.path == rel
	end
	local existing
	for _, c in ipairs(draft.load(repo, n).comments) do
		if same(c) then
			existing = c
		end
	end
	compose.open({
		title = (" Comment on %s (whole file) "):format(rel),
		lines = existing and split(existing.body) or {},
		on_save = function(body)
			local d = draft.load(repo, n)
			d.comments = vim.tbl_filter(function(c)
				return not same(c)
			end, d.comments)
			if body ~= "" then
				table.insert(d.comments, { id = draft.new_id(), path = rel, subject = "FILE", body = body })
			end
			draft.save(repo, n, d)
			refresh_view(s)
		end,
	})
end

---@param t AgentReviewThread
function M.reply(s, t)
	local repo, n = s.pr.repo, s.pr.meta.number
	local existing
	for _, r in ipairs(draft.load(repo, n).replies) do
		if r.thread_id == t.id then
			existing = r
		end
	end
	compose.open({
		title = (" Reply to %s on %s:%d "):format((t.comments[1] or {}).author or "thread", t.path, t.line or t.original_line or 0),
		lines = existing and split(existing.body) or {},
		on_save = function(body)
			local d = draft.load(repo, n)
			d.replies = vim.tbl_filter(function(r)
				return r.thread_id ~= t.id
			end, d.replies)
			if body ~= "" then
				table.insert(d.replies, { thread_id = t.id, body = body })
			end
			draft.save(repo, n, d)
			refresh_view(s)
		end,
	})
end

---スレッドの解決／解決の取り消しを下書きに入れる（もう一度押すと取り消す）。
---@param t AgentReviewThread
function M.toggle_resolve(s, t)
	local repo, n = s.pr.repo, s.pr.meta.number
	local d = draft.load(repo, n)
	if d.resolve[t.id] ~= nil then
		d.resolve[t.id] = nil
	else
		d.resolve[t.id] = not t.resolved
	end
	draft.save(repo, n, d)
	refresh_view(s)
	return d.resolve[t.id]
end

local EVENTS = { approve = "APPROVE", request_changes = "REQUEST_CHANGES", comment = "COMMENT" }

---下書きを1回のGraphQLにまとめる。返り値の parts は alias と下書きの対応。
---@param d AgentReviewDraft
local function build(s, d, event, body)
	local decls, fields, vars, parts = {}, {}, {}, {}
	if event or next(d.viewed or {}) then
		table.insert(decls, "$prId: ID!")
		vars.prId = s.pr.pr_id
	end
	if event then
		vim.list_extend(decls, {
			"$commit: GitObjectID!",
			"$event: PullRequestReviewEvent!",
			"$body: String",
			"$threads: [DraftPullRequestReviewThread]",
		})
		local files = vim.tbl_filter(is_file, d.comments)
		vars.commit = s.pr.head
		vars.event = event
		vars.body = body
		vars.threads = vim.tbl_map(function(c)
			local t = { path = c.path, line = c.line, side = c.side, body = c.body }
			if c.start_line then
				t.startLine = c.start_line
				t.startSide = c.side
			end
			return t
		end, vim.tbl_filter(function(c)
			return not is_file(c)
		end, d.comments))
		if #files == 0 then
			table.insert(
				fields,
				"review: addPullRequestReview(input: {pullRequestId: $prId, commitOID: $commit, event: $event, body: $body, threads: $threads}) { pullRequestReview { id url } }"
			)
			parts.review = { kind = "review" }
		else
			-- addPullRequestReview の threads はファイル全体へのコメントを受け付けない。
			-- 保留中のレビューを作り、そこにファイルへのスレッドを足してから出す（mutation は上から順に実行される）。
			table.insert(
				fields,
				"review: addPullRequestReview(input: {pullRequestId: $prId, commitOID: $commit, threads: $threads}) { pullRequestReview { id url } }"
			)
			parts.review = { kind = "review", pending = true }
			for i, c in ipairs(files) do
				local alias = "file" .. i
				table.insert(decls, ("$%s: AddPullRequestReviewThreadInput!"):format(alias))
				table.insert(fields, ("%s: addPullRequestReviewThread(input: $%s) { thread { id } }"):format(alias, alias))
				vars[alias] = { pullRequestId = s.pr.pr_id, path = c.path, body = c.body, subjectType = "FILE" }
				parts[alias] = { kind = "file", id = c.id }
			end
			table.insert(
				fields,
				"submit: submitPullRequestReview(input: {pullRequestId: $prId, event: $event, body: $body}) { pullRequestReview { id url } }"
			)
			parts.submit = { kind = "submit" }
		end
	end
	for i, r in ipairs(d.replies) do
		local alias = "reply" .. i
		table.insert(decls, ("$%s: AddPullRequestReviewThreadReplyInput!"):format(alias))
		table.insert(fields, ("%s: addPullRequestReviewThreadReply(input: $%s) { comment { id } }"):format(alias, alias))
		vars[alias] = { pullRequestReviewThreadId = r.thread_id, body = r.body }
		parts[alias] = { kind = "reply", thread_id = r.thread_id }
	end
	local i = 0
	for thread_id, resolve in pairs(d.resolve) do
		i = i + 1
		local alias = (resolve and "resolve" or "unresolve") .. i
		table.insert(decls, ("$%s: ID!"):format(alias))
		table.insert(
			fields,
			("%s: %s(input: {threadId: $%s}) { thread { id isResolved } }"):format(alias, resolve and "resolveReviewThread" or "unresolveReviewThread", alias)
		)
		vars[alias] = thread_id
		parts[alias] = { kind = "resolve", thread_id = thread_id }
	end
	local v = 0
	for path, on in pairs(d.viewed or {}) do
		v = v + 1
		local alias = "viewed" .. v
		table.insert(decls, ("$%s: String!"):format(alias))
		table.insert(
			fields,
			("%s: %s(input: {pullRequestId: $prId, path: $%s}) { clientMutationId }"):format(alias, on and "markFileAsViewed" or "unmarkFileAsViewed", alias)
		)
		vars[alias] = path
		parts[alias] = { kind = "viewed", path = path }
	end
	return ("mutation(%s) { %s }"):format(table.concat(decls, ", "), table.concat(fields, " ")), vars, parts
end

---@param only_viewed? boolean 閉じる時など、Viewed の付け外しだけを送る
local function send(s, event, body, only_viewed)
	local repo, n = s.pr.repo, s.pr.meta.number
	local d = draft.load(repo, n)
	if only_viewed then
		d = { comments = {}, replies = {}, resolve = {}, summary = "", viewed = d.viewed }
	end
	if (event or next(d.viewed)) and not s.pr.pr_id then
		return notify("PR details are still loading; try again in a moment", vim.log.levels.WARN)
	end
	local query, vars, parts = build(s, d, event, body)
	notify(("submitting %s…"):format(draft.describe(d)))
	gh.graphql_raw(query, vars, function(err, data, errors)
		if err then
			return notify("submit failed: " .. err.message, vim.log.levels.ERROR)
		end
		data = data or {}
		-- 成功したものだけを下書きから外す。失敗したものは残して送り直せるようにする。
		local current = draft.load(repo, n)
		local sent = 0
		for alias, part in pairs(parts) do
			if data[alias] ~= nil then
				sent = sent + 1
				if part.kind == "review" then
					current.comments = vim.tbl_filter(is_file, current.comments)
					if not part.pending then
						current.summary = ""
					end
				elseif part.kind == "file" then
					current.comments = vim.tbl_filter(function(c)
						return c.id ~= part.id
					end, current.comments)
				elseif part.kind == "submit" then
					current.summary = ""
				elseif part.kind == "viewed" then
					current.viewed[part.path] = nil
				elseif part.kind == "reply" then
					current.replies = vim.tbl_filter(function(r)
						return r.thread_id ~= part.thread_id
					end, current.replies)
				else
					current.resolve[part.thread_id] = nil
				end
			end
		end
		local final = parts.submit and "submit" or "review"
		if event and data[final] == nil then
			current.summary = body
		end
		draft.save(repo, n, current)
		if sent > 0 then
			require("agent-review.pr.open").load_comments(s)
		end
		if errors and errors[1] then
			local messages = vim.tbl_map(function(e)
				return e.message
			end, errors)
			local msg = "submit failed: " .. table.concat(messages, "; ")
			if parts.submit and data.review ~= nil and data.submit == nil then
				msg = msg .. " (the review is left pending on GitHub; submit or discard it there)"
			end
			return notify(msg, vim.log.levels.ERROR)
		end
		local review = (data.submit or data.review or {}).pullRequestReview
		if review then
			notify(("review submitted%s"):format(review.url and (": " .. review.url) or ""))
		else
			notify(("submitted %s"):format(draft.describe(d)))
		end
	end, { hostname = repo.host })
end

---下書きをまとめてGitHubへ送る。event を付けるとレビュー（Approve等）として送り、本文を書く窓を開く。
---@param s AgentReviewSession
---@param name? "approve"|"request_changes"|"comment"
function M.submit(s, name)
	local event = name and EVENTS[name]
	if name and not event then
		return notify(("unknown review type '%s' (approve, request_changes, comment)"):format(name), vim.log.levels.ERROR)
	end
	local repo, n = s.pr.repo, s.pr.meta.number
	local d = draft.load(repo, n)
	-- 行へのコメントはレビューの一部としてしか送れないので、種類の指定が無ければ Comment として送る。
	if not event and #d.comments > 0 then
		event = "COMMENT"
	end
	if not event then
		if draft.is_empty(d) then
			return notify("nothing to submit")
		end
		return send(s, nil, nil)
	end
	compose.open({
		title = (" Submit review: %s · %s "):format(event, draft.describe(d)),
		lines = d.summary ~= "" and vim.split(d.summary, "\n", { plain = true }) or {},
		on_save = function(body)
			send(s, event, body)
		end,
	})
end

M.EVENT_NAMES = { "approve", "request_changes", "comment" }

---Viewed の付け外しを下書きに積む（GitHubへは submit か、レビューを閉じる時にまとめて送る）。
function M.queue_viewed(s, rel, on)
	local repo, n = s.pr.repo, s.pr.meta.number
	local d = draft.load(repo, n)
	if s.pr.remote_viewed and (s.pr.remote_viewed[rel] == "VIEWED") == on then
		-- GitHubの状態に戻っただけなら送る必要はない。
		d.viewed[rel] = nil
	else
		d.viewed[rel] = on
	end
	draft.save(repo, n, d)
end

---積んである Viewed の付け外しだけを送る。
function M.flush_viewed(s)
	if not (s.pr and s.pr.pr_id) then
		return
	end
	if next(draft.load(s.pr.repo, s.pr.meta.number).viewed) then
		send(s, nil, nil, true)
	end
end

---GitHubの Viewed の状態を手元の印に反映する。送っていない手元の変更があれば、そちらを優先する。
---@param remote table<string, string> path -> VIEWED|UNVIEWED|DISMISSED
function M.apply_remote_viewed(s, remote)
	s.pr.remote_viewed = remote
	local pending = draft.load(s.pr.repo, s.pr.meta.number).viewed
	local changed = false
	for _, f in ipairs(s.files) do
		local want = remote[f.path] == "VIEWED"
		if pending[f.path] ~= nil then
			want = pending[f.path]
		end
		if want ~= s:is_viewed(f.path) then
			s:set_viewed(f.path, want)
			changed = true
		end
	end
	return changed
end

return M
