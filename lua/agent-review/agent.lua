local git = require("agent-review.git")

-- コーディングエージェント（Claude Code など）が、ユーザーの起動中の Neovim を操作する入口。
-- skills/agent-review/scripts/agent-review-nvim が `nvim --server <addr> --remote-expr` で cli() を呼ぶ。
-- 返り値はいつも JSON 文字列（--remote-expr は文字列をそのまま標準出力に出すため）。
local M = {}

local api = vim.api

local USAGE = "commands: status | open [<path>[:<line>]] [--base <rev>] | branch [<path>[:<line>]] [--base <branch>] | refresh | close"

local function session()
	local s = require("agent-review")._session
	if s and s:valid() then
		return s
	end
end

---今のレビューの様子。ユーザーが何を見ているかをエージェントが知るためのもの。
function M.status()
	local s = session()
	if not s then
		return { open = false }
	end
	local current
	if s.current_rel then
		local win = api.nvim_get_current_win()
		local on_base = win == s.left_win
		current = {
			path = s.current_rel,
			line = api.nvim_win_get_cursor(on_base and s.left_win or s.right_win)[1],
			side = on_base and "base" or "work",
		}
	end
	local files = vim.tbl_map(function(f)
		return { path = f.path, status = f.status, viewed = s:is_viewed(f.path) }
	end, s.review_files)
	local pr
	if s.pr and s.pr.meta then
		local m = s.pr.meta
		pr = { number = m.number, title = m.title, url = m.url, head = m.head_ref, base = m.base_ref }
	end
	return {
		open = true,
		root = s.root,
		mode = s.mode,
		base = s.base,
		base_sha = s.base_sha,
		label = s.label,
		current = current,
		files = files,
		pr = pr,
	}
end

---"path:line" を分ける。行が無ければ nil。
local function split_location(arg)
	local path, line = arg:match("^(.-):(%d+)$")
	if path and path ~= "" then
		return path, tonumber(line)
	end
	return arg, nil
end

---エージェントの作業フォルダから見たパスを、そのリポジトリの root 相対にする。
local function relative(root, cwd, path)
	local abs = vim.fs.normalize(path:sub(1, 1) == "/" and path or (cwd .. "/" .. path))
	-- 消したファイルは resolve できないので、存在するフォルダまでで実パスにする。
	local dir, name = vim.fs.dirname(abs), vim.fs.basename(abs)
	abs = vim.fn.resolve(dir) .. "/" .. name
	if abs:sub(1, #root + 1) ~= root .. "/" then
		return nil
	end
	return abs:sub(#root + 2)
end

---通知を拾いながら fn を実行する（失敗の理由をエージェントに返すため）。
local function capture(fn)
	local messages = {}
	local orig = vim.notify
	vim.notify = function(msg, level, ...)
		table.insert(messages, { msg = tostring(msg), level = level })
		return orig(msg, level, ...)
	end
	local ok, err = pcall(fn)
	vim.notify = orig
	if not ok then
		table.insert(messages, { msg = tostring(err), level = vim.log.levels.ERROR })
	end
	return messages
end

local function last_message(messages)
	local m = messages[#messages]
	return m and (m.msg:gsub("^%[agent%-review%] ", "")) or nil
end

local function jump(line)
	local s = session()
	if not s then
		return
	end
	api.nvim_set_current_win(s.right_win)
	if line then
		local last = api.nvim_buf_line_count(api.nvim_win_get_buf(s.right_win))
		pcall(api.nvim_win_set_cursor, s.right_win, { math.min(math.max(line, 1), last), 0 })
		vim.cmd("normal! zz")
		require("agent-review.scrollbind").align(s.right_win)
	end
end

---@param mode? "branch"
local function open(args, cwd, mode)
	local root = git.root(cwd)
	if not root then
		return { ok = false, error = "not inside a git repository: " .. cwd }
	end
	local base, location
	local i = 1
	while i <= #args do
		if args[i] == "--base" then
			base = args[i + 1]
			i = i + 2
		else
			location = args[i]
			i = i + 1
		end
	end
	local rel, line
	if location then
		local path
		path, line = split_location(location)
		rel = relative(root, cwd, path)
		if not rel then
			return { ok = false, error = ("%s is outside the repository %s"):format(path, root) }
		end
	end
	local ar = require("agent-review")
	local messages = capture(function()
		if mode == "branch" then
			ar.open(nil, { mode = "branch", branch = base, root = root, path = rel })
		else
			ar.open(base, { root = root, path = rel })
		end
	end)
	if not session() then
		return { ok = false, error = last_message(messages) or "the review did not open" }
	end
	jump(line)
	return { ok = true, message = last_message(messages) }
end

local commands = {
	status = function()
		return vim.tbl_extend("force", { ok = true }, M.status())
	end,
	open = function(args, cwd)
		return open(args, cwd)
	end,
	branch = function(args, cwd)
		return open(args, cwd, "branch")
	end,
	refresh = function()
		if not session() then
			return { ok = false, error = "no review is open" }
		end
		local messages = capture(require("agent-review").refresh)
		return { ok = true, message = last_message(messages) }
	end,
	close = function()
		require("agent-review").close()
		return { ok = true }
	end,
}

---@param args string[] 例: { "open", "src/app.go:42" }
---@param cwd? string エージェントの作業フォルダ（相対パスとリポジトリの判定に使う）
---@return string JSON
function M.cli(args, cwd)
	args = args or {}
	cwd = cwd and cwd ~= "" and cwd or vim.fn.getcwd()
	local name = args[1] or "status"
	local fn = commands[name]
	local result
	if not fn then
		result = { ok = false, error = ("unknown command '%s'; %s"):format(name, USAGE) }
	else
		local ok, res = pcall(fn, vim.list_slice(args, 2), vim.fn.resolve(cwd))
		result = ok and res or { ok = false, error = tostring(res) }
	end
	return vim.json.encode(result)
end

return M
