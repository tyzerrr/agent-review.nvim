local changes = require("agent-review.changes")
local config = require("agent-review.config")
local git = require("agent-review.git")
local highlight = require("agent-review.highlight")
local keymaps = require("agent-review.keymaps")
local testfiles = require("agent-review.testfiles")
local tree = require("agent-review.tree")
local tree_view = require("agent-review.tree_view")
local viewed = require("agent-review.viewed")

local api = vim.api

local SCHEME = "agent-review://"

---@class AgentReviewSession
---@field root string
---@field base string ユーザーが指定したrev（ブランチモードなら分岐元のブランチ）
---@field mode? "working"|"branch"|"rev" working: 未commitの変更（HEADと比較）/ branch: 分岐元との merge-base と比較 / rev: 指定したrev
---@field label string winbarやquickfixに出す比較元の名前（PRなら "PR #12"）
---@field base_sha string 比較元のコミット。auto_refresh.follow_base ならbaseが指す先に追従する。
---@field files AgentReviewFile[] baseとの差分がある全ファイル（gdで開いたテストのdiffにも使う）
---@field review_files AgentReviewFile[] レビュー対象（tests.hide ならテストを除く）。quickfix・]f・ピッカーが使う
---@field tab integer
---@field left_win integer
---@field right_win integer
local Session = {}
Session.__index = Session

---@class AgentReviewSessionOptions
---@field label? string 比較元の表示名。省略時は base
---@field follow_base? boolean false なら base が別のコミットを指しても比較元を動かさない
---@field watch? boolean false なら作業ツリーの変更を監視しない
---@field mode? "working"|"branch"|"rev"

---@param opts? AgentReviewSessionOptions
function Session.new(root, base, base_sha, opts)
	local self = setmetatable({}, Session)
	self.opts = opts or {}
	self.root = root
	self.base = base
	self.mode = self.opts.mode
	self.label = self.opts.label or base
	self.base_sha = base_sha
	self.short_sha = base_sha:sub(1, 8)
	self.files = {}
	self.file_index = {}
	self.review_files = {}
	self.review_index = {}
	self.hidden_tests = 0
	self.viewed_path = viewed.path(root)
	self.viewed = viewed.load(self.viewed_path)
	self.base_bufs = {} -- rel -> buf
	self.deleted_bufs = {} -- rel -> buf
	self.saved_maps = {} -- buf -> { lhs -> maparg }
	self.tree_collapsed = {} -- フォルダのパス -> true
	self.base_cache = {} -- "<sha>:<path>" -> base側の行
	self.augroup = api.nvim_create_augroup("AgentReviewSession", { clear = true })
	return self
end

function Session:valid()
	return not self.closed
		and self.tab
		and api.nvim_tabpage_is_valid(self.tab)
		and api.nvim_win_is_valid(self.left_win)
		and api.nvim_win_is_valid(self.right_win)
end

local function signature(files)
	return table.concat(
		vim.tbl_map(function(f)
			return f.status .. f.path
		end, files),
		"\0"
	)
end

function Session:refresh_files()
	local before = signature(self.review_files) .. self:viewed_signature()
	self.files = git.changed_files(self.root, self.base_sha)
	self.file_index = {}
	for i, f in ipairs(self.files) do
		self.file_index[f.path] = i
	end
	local kept
	kept, self.hidden_tests = testfiles.filter(self.files)
	-- ]f やピッカーの順番をツリーの見た目（フォルダが先）に合わせる。
	self.review_files = tree.sort(kept)
	self.review_index = {}
	for i, f in ipairs(self.review_files) do
		self.review_index[f.path] = i
	end
	self:prune_viewed()
	if signature(self.review_files) .. self:viewed_signature() ~= before then
		if self.qf_id then
			self:update_quickfix()
		end
		tree_view.render(self)
	end
end

---@return boolean
function Session:in_review(rel)
	return rel ~= nil and self.review_index[rel] ~= nil
end

function Session:viewed_signature()
	local keys = vim.tbl_keys(self.viewed)
	table.sort(keys)
	return table.concat(keys, "\0")
end

---内容が変わったファイルと、一覧から消えたファイルの印を外す。
function Session:prune_viewed()
	local rels = vim.tbl_keys(self.viewed)
	if #rels == 0 then
		return
	end
	local now = viewed.fingerprints(self.root, rels)
	local changed = false
	for _, rel in ipairs(rels) do
		if not self:file(rel) or now[rel] ~= self.viewed[rel] then
			self.viewed[rel] = nil
			changed = true
		end
	end
	if changed then
		viewed.save(self.viewed_path, self.viewed)
	end
end

function Session:is_viewed(rel)
	return rel ~= nil and self.viewed[rel] ~= nil
end

---印を付ける／外す（quickfix等の表示は呼び出し側で更新する）。
function Session:set_viewed(rel, on)
	if on then
		self.viewed[rel] = viewed.fingerprints(self.root, { rel })[rel]
	else
		self.viewed[rel] = nil
	end
	viewed.save(self.viewed_path, self.viewed)
end

function Session:toggle_viewed(rel)
	self:set_viewed(rel, not self.viewed[rel])
	self:viewed_changed()
end

---印の付け外しを quickfix・ツリー・winbar に反映する。
function Session:viewed_changed()
	tree_view.render(self)
	if self.qf_id then
		self:update_quickfix()
	end
	self:sync()
end

function Session:qf_list_alive()
	return self.qf_id and vim.fn.getqflist({ id = self.qf_id }).id == self.qf_id
end

---@param mode? "files"|"hunks"
---@param opts? { resolve_deleted?: boolean }
function Session:update_quickfix(mode, opts)
	mode = mode or self.qf_mode or config.options.quickfix.mode
	self.qf_mode = mode
	local resolve = (opts or {}).resolve_deleted ~= false
			and function(f)
				if f.status == "D" then
					return self:deleted_buffer(f.path)
				end
			end
		or nil
	local what
	if mode == "comments" then
		what = {
			title = "Agent Review: " .. self.label .. " (comments)",
			items = (self.pr and self.pr.threads) and require("agent-review.pr.threads").qf_items(self) or {},
			context = { agent_review = true },
		}
	else
		local list = changes.collect(self.root, self.base_sha, self.review_files, self.base_cache)
		local n_viewed = #vim.tbl_filter(function(f)
			return self:is_viewed(f.path)
		end, self.review_files)
		local title = "Agent Review: " .. self.label .. (mode == "hunks" and " (hunks)" or "")
		if n_viewed > 0 then
			title = title .. (" (%d/%d viewed)"):format(n_viewed, #self.review_files)
		end
		if self.hidden_tests > 0 then
			title = title .. (" (%d test file%s hidden)"):format(self.hidden_tests, self.hidden_tests == 1 and "" or "s")
		end
		what = {
			title = title,
			items = changes.qf_items(self.root, list, mode, resolve, n_viewed > 0 and function(path)
				return self:is_viewed(path)
			end or nil),
			context = { agent_review = true },
		}
	end
	if self:qf_list_alive() then
		-- 印を付けた時などにquickfix窓のカーソルが選択位置へ飛ばないよう、置き換え後に戻す。
		local qf_win = vim.fn.getqflist({ id = self.qf_id, winid = 0 }).winid
		local qf_cursor = qf_win ~= 0 and api.nvim_win_get_cursor(qf_win) or nil
		-- "r"で置き換えると選択位置が先頭に戻るため、同じファイル（hunksなら同じ行も）の項目を選び直す。
		local old = vim.fn.getqflist({ id = self.qf_id, idx = 0, items = 1 })
		local cur = old.items[old.idx]
		what.id = self.qf_id
		vim.fn.setqflist({}, "r", what)
		if cur then
			local new_idx
			local items = vim.fn.getqflist({ id = self.qf_id, items = 1 }).items
			for i, item in ipairs(items) do
				if item.bufnr == cur.bufnr then
					new_idx = new_idx or i
					if item.lnum == cur.lnum then
						new_idx = i
						break
					end
				end
			end
			-- 選んでいたファイルがcommit等で消えたら、同じ位置にある次の項目を選ぶ。
			new_idx = new_idx or (#items > 0 and math.min(old.idx, #items) or nil)
			if new_idx then
				vim.fn.setqflist({}, "a", { id = self.qf_id, idx = new_idx })
			end
		end
		if qf_cursor and api.nvim_win_is_valid(qf_win) then
			pcall(api.nvim_win_set_cursor, qf_win, qf_cursor)
		end
	else
		vim.fn.setqflist({}, " ", what)
		self.qf_id = vim.fn.getqflist({ id = 0 }).id
	end
end

function Session:open_quickfix_window()
	if not self:valid() then
		return
	end
	local cur = api.nvim_get_current_win()
	api.nvim_set_current_win(self.right_win)
	vim.cmd("botright copen " .. config.options.quickfix.height)
	if api.nvim_win_is_valid(cur) then
		api.nvim_set_current_win(cur)
	end
end

---@return AgentReviewFile|nil
function Session:file(rel)
	local i = self.file_index[rel]
	return i and self.files[i] or nil
end

---右窓のバッファが表すroot相対パス。リポジトリ外や特殊バッファならnil。
function Session:rel_path(buf)
	local tagged = vim.b[buf].agent_review_path
	if tagged then
		return tagged
	end
	if vim.bo[buf].buftype ~= "" then
		return nil
	end
	local name = api.nvim_buf_get_name(buf)
	if name == "" then
		return nil
	end
	local abs = vim.fn.resolve(vim.fn.fnamemodify(name, ":p"))
	local prefix = self.root .. "/"
	if abs:sub(1, #prefix) == prefix then
		return abs:sub(#prefix + 1)
	end
	return nil
end

local function scratch_buf(name)
	local existing = vim.fn.bufnr(name)
	if existing ~= -1 then
		pcall(api.nvim_buf_delete, existing, { force = true })
	end
	local buf = api.nvim_create_buf(false, true)
	api.nvim_buf_set_name(buf, name)
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	return buf
end

local function set_lines(buf, lines)
	vim.bo[buf].modifiable = true
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].modified = false
end

local function set_filetype(buf, rel, lines)
	local ft = vim.filetype.match({ filename = rel, contents = lines })
	if not ft then
		return
	end
	vim.bo[buf].filetype = ft
	-- FileTypeでtreesitterを起動しない設定でも、base側にハイライトを付ける。
	if not vim.treesitter.highlighter.active[buf] then
		local lang = vim.treesitter.language.get_lang(ft)
		if lang then
			pcall(vim.treesitter.start, buf, lang)
		end
	end
end

---@return integer|nil buf base時点で追跡されていなければnil
function Session:base_buffer(rel)
	local cached = self.base_bufs[rel]
	if cached and api.nvim_buf_is_valid(cached) then
		return cached
	end
	local f = self:file(rel)
	if not f then
		-- レビュー開始後にエージェントが作ったファイルかもしれない。
		self:refresh_files()
		f = self:file(rel)
	end
	local base_rel = f and f.old_path or rel
	local lines = git.show(self.root, self.base_sha, base_rel)
	if not lines then
		if not f or (f.status ~= "A" and f.status ~= "?") then
			return nil -- gitignore対象など。差分の対象外。
		end
		lines = {}
	end
	local buf = scratch_buf(SCHEME .. self.short_sha .. "/" .. rel)
	set_lines(buf, lines)
	vim.b[buf].agent_review_side = "base"
	vim.b[buf].agent_review_path = rel
	vim.b[buf].agent_review_base_path = base_rel
	set_filetype(buf, base_rel, lines)
	self:map_base_buffer(buf)
	self.base_bufs[rel] = buf
	return buf
end

function Session:placeholder(message)
	if not (self.placeholder_buf and api.nvim_buf_is_valid(self.placeholder_buf)) then
		self.placeholder_buf = scratch_buf(SCHEME .. "placeholder")
		vim.b[self.placeholder_buf].agent_review_side = "base"
		self:map_base_buffer(self.placeholder_buf)
	end
	set_lines(self.placeholder_buf, message and { "", "  " .. message } or {})
	return self.placeholder_buf
end

---全部commitされて比較するものが無くなった時に右窓へ出す空のバッファ。
function Session:empty_buffer()
	if not (self.empty_buf and api.nvim_buf_is_valid(self.empty_buf)) then
		self.empty_buf = scratch_buf(SCHEME .. "empty")
		set_lines(self.empty_buf, {})
		vim.b[self.empty_buf].agent_review_side = "work"
	end
	return self.empty_buf
end

function Session:showing_empty()
	return self.empty_buf ~= nil and api.nvim_win_get_buf(self.right_win) == self.empty_buf
end

function Session:show_empty()
	api.nvim_win_set_buf(self.right_win, self:empty_buffer())
	self:sync()
end

function Session:deleted_buffer(rel)
	local cached = self.deleted_bufs[rel]
	if cached and api.nvim_buf_is_valid(cached) then
		return cached
	end
	local buf = scratch_buf(SCHEME .. "deleted/" .. rel)
	set_lines(buf, {})
	vim.b[buf].agent_review_path = rel
	vim.b[buf].agent_review_side = "work"
	set_filetype(buf, rel, {})
	self.deleted_bufs[rel] = buf
	return buf
end

local function set_diff(win, on)
	local fold = config.options.fold_unchanged
	api.nvim_win_call(win, function()
		if on then
			if not vim.wo.diff then
				vim.cmd("diffthis")
			end
			if not fold then
				vim.wo.foldenable = false
			end
		elseif vim.wo.diff then
			vim.cmd("diffoff")
		end
	end)
end

local function winbar_escape(s)
	return (s:gsub("%%", "%%%%"))
end

---@param empty? boolean 比較するファイルが無い（全部commitされた）状態
function Session:update_winbar(rel, base_note, empty)
	if not config.options.winbar then
		return
	end
	local left, right
	if empty then
		left = ("%%#AgentReviewWinbarBase# BASE %%* %s  (no changes)"):format(winbar_escape(self.label))
		right = "%#AgentReviewWinbarWork# WORKING %* (no changes)"
	elseif rel then
		local f = self:file(rel)
		local base_rel = f and f.old_path or rel
		local pos = self.review_index[rel] and ("[%d/%d] "):format(self.review_index[rel], #self.review_files) or ""
		local status = f and (f.status .. " ") or ""
		left = ("%%#AgentReviewWinbarBase# BASE %%* %s  %s%s%s"):format(
			winbar_escape(self.label),
			winbar_escape(base_rel),
			base_note and ("  (" .. base_note .. ")") or "",
			self.status_text and ("  " .. winbar_escape(self.status_text)) or ""
		)
		right = ("%%#AgentReviewWinbarWork# WORKING %%* %s%s%s%s"):format(
			pos,
			status,
			winbar_escape(rel),
			self:is_viewed(rel) and "  ✓ viewed" or ""
		)
	else
		left = "%#AgentReviewWinbarBase# BASE %* (not compared)"
		right = "%#AgentReviewWinbarWork# WORKING %* "
			.. winbar_escape(vim.fn.bufname(api.nvim_win_get_buf(self.right_win)))
	end
	vim.wo[self.left_win].winbar = left
	vim.wo[self.right_win].winbar = right
end

---右窓の内容に合わせて左窓（base）を作り直す。追従の中核。
function Session:sync()
	if self.syncing or not self:valid() then
		return
	end
	self.syncing = true
	local ok, err = pcall(function()
		local buf = api.nvim_win_get_buf(self.right_win)
		local rel = self:rel_path(buf)
		local f = rel and self:file(rel)
		if f and f.status == "D" and vim.bo[buf].buftype == "" and not vim.uv.fs_stat(self.root .. "/" .. rel) then
			-- 削除済みファイルを:eで開くと空の実バッファになり、誤って保存すると復活してしまう。
			buf = self:deleted_buffer(rel)
			api.nvim_win_set_buf(self.right_win, buf)
		end
		local left = rel and self:base_buffer(rel)
		local pair = left and (left .. ":" .. buf) or nil
		if pair ~= self.diff_pair then
			-- 'diff'の窓で一度表示したバッファは隠れた後もdiff対象に残り、9個目でE96になる。
			-- 組み合わせが変わるたびに:diffoff!で隠れバッファごと一掃してから張り直す。
			api.nvim_win_call(self.right_win, function()
				vim.cmd("diffoff!")
			end)
			self.diff_pair = pair
		end
		if left then
			if api.nvim_win_get_buf(self.left_win) ~= left then
				api.nvim_win_set_buf(self.left_win, left)
			end
			f = self:file(rel)
			local note = f and (f.status == "A" or f.status == "?") and "new file" or nil
			set_diff(self.left_win, true)
			set_diff(self.right_win, true)
			self:update_winbar(rel, note)
		else
			local empty = buf == self.empty_buf
			local msg = rel and "not tracked by git: " .. rel or "outside of the repository: not compared"
			api.nvim_win_set_buf(self.left_win, self:placeholder(not empty and msg or nil))
			set_diff(self.left_win, false)
			set_diff(self.right_win, false)
			self:update_winbar(nil, nil, empty)
		end
		self.left_base_buf = api.nvim_win_get_buf(self.left_win)
		highlight.apply(self.left_win, "base")
		highlight.apply(self.right_win, "work")
		self:map_work_buffer(buf)
		self.current_rel = rel
		tree_view.mark_current(self)
		if self.pr then
			require("agent-review.pr.threads").annotate(self)
		end
	end)
	self.syncing = false
	if not ok then
		vim.notify("[agent-review] " .. tostring(err), vim.log.levels.ERROR)
		return
	end
	-- LSPジャンプはバッファ表示の後でカーソルを動かすので、その後で左右のスクロールを揃える。
	vim.schedule(function()
		if self:valid() and vim.wo[self.right_win].diff then
			api.nvim_win_call(self.right_win, function()
				vim.cmd("syncbind")
			end)
		end
	end)
end

---@param rel string root相対パス
function Session:show(rel)
	local abs = self.root .. "/" .. rel
	if vim.uv.fs_stat(abs) then
		api.nvim_win_call(self.right_win, function()
			vim.cmd.edit(vim.fn.fnameescape(abs))
		end)
	else
		api.nvim_win_set_buf(self.right_win, self:deleted_buffer(rel))
	end
	self:sync()
end

---見ていたファイルが一覧から消えた時の移り先を出す。quickfixがあればその選択項目、
---無ければ一覧で同じ位置にある（=次の）ファイル。
---@param old_idx? integer 消える前の一覧での位置
function Session:show_qf_selection(old_idx)
	local item
	if self:qf_list_alive() then
		local info = vim.fn.getqflist({ id = self.qf_id, idx = 0, items = 1 })
		item = info.items[info.idx]
	end
	local fallback = self.review_files[math.min(old_idx or 1, #self.review_files)]
	local rel = item and self:rel_path(item.bufnr) or fallback.path
	self:show(rel)
	if item then
		pcall(api.nvim_win_set_cursor, self.right_win, { math.max(item.lnum, 1), 0 })
	end
end

function Session:step(delta)
	self:refresh_files()
	local n = #self.review_files
	if n == 0 then
		vim.notify("[agent-review] no changed files", vim.log.levels.INFO)
		return
	end
	local idx = self.current_rel and self.review_index[self.current_rel]
	local next_idx
	if idx then
		next_idx = (idx - 1 + delta) % n + 1
	else
		next_idx = delta > 0 and 1 or n
	end
	self:show(self.review_files[next_idx].path)
end

function Session:pick()
	require("agent-review.picker").pick()
end

function Session:pick_hunks()
	require("agent-review.picker").pick_hunks()
end

---左窓（base）やツリーの窓に実ファイルが開かれたら右窓へ移す。
---telescopeやquickfixは「直前の窓」に開くため、左窓から操作すると左に入ってしまう。
---@param win? integer 既定は左窓
function Session:redirect_from_left(win)
	win = win or self.left_win
	if not (self:valid() and api.nvim_win_is_valid(win)) then
		return
	end
	local buf = api.nvim_win_get_buf(win)
	local back
	if win == self.left_win then
		if vim.b[buf].agent_review_side == "base" then
			return
		end
		back = self.left_base_buf
		if not (back and api.nvim_buf_is_valid(back)) then
			back = self:placeholder("")
		end
	else
		if buf == self.tree_buf then
			return
		end
		back = self.tree_buf
	end
	local cursor = api.nvim_win_get_cursor(win)
	local focused = api.nvim_get_current_win() == win
	api.nvim_win_set_buf(win, back)
	api.nvim_win_set_buf(self.right_win, buf)
	pcall(api.nvim_win_set_cursor, self.right_win, cursor)
	if focused then
		api.nvim_set_current_win(self.right_win)
	end
	self:sync()
end

---右窓に開かれたbaseのバッファを左へ移し、右には同じファイルの作業ツリー側を出す。
function Session:redirect_base_from_right()
	if not self:valid() then
		return
	end
	local buf = api.nvim_win_get_buf(self.right_win)
	local rel = vim.b[buf].agent_review_path
	if vim.b[buf].agent_review_side ~= "base" or not rel then
		return
	end
	local line = api.nvim_win_get_cursor(self.right_win)[1]
	self:show(rel)
	if api.nvim_win_get_buf(self.left_win) == buf then
		pcall(api.nvim_win_set_cursor, self.left_win, { line, 0 })
		api.nvim_win_call(self.left_win, function()
			vim.cmd("normal! zz")
		end)
	end
end

-- 既存のバッファローカルマッピングを退避してから上書きし、終了時に戻す。
function Session:buf_map(buf, mode, lhs, rhs, desc)
	if not lhs or lhs == "" then
		return
	end
	self.saved_maps[buf] = self.saved_maps[buf] or {}
	local key = mode .. lhs
	if self.saved_maps[buf][key] == nil then
		local prev = vim.fn.maparg(lhs, mode, false, true)
		self.saved_maps[buf][key] = (prev.buffer == 1) and prev or false
	end
	vim.keymap.set(mode, lhs, rhs, { buffer = buf, desc = desc, nowait = true })
end

---@param side "base"|"work"|"quickfix"
function Session:apply_buffer_maps(buf, side)
	for _, spec in ipairs(keymaps.buffer_specs(config.options.keymaps, side)) do
		for _, lhs in ipairs(spec.lhs) do
			for _, mode in ipairs(type(spec.mode) == "table" and spec.mode or { spec.mode }) do
				self:buf_map(buf, mode, lhs, function()
					-- セッション外のタブで同じバッファを開いている場合や、操作が対象外(false)を返した場合は
					-- 本来のキーとして振る舞う。
					if not (self:valid() and api.nvim_get_current_tabpage() == self.tab and spec.fn(self) ~= false) then
						keymaps.fallthrough(mode, lhs)
					end
				end, "Agent Review: " .. spec.desc)
			end
		end
	end
end

function Session:map_work_buffer(buf)
	if self.saved_maps[buf] then
		return
	end
	-- 何も割り当てなくても「設定済み」として記録し、毎回のsyncで再設定しない。
	self.saved_maps[buf] = {}
	self:apply_buffer_maps(buf, "work")
end

function Session:map_tree_buffer(buf)
	self.saved_maps[buf] = self.saved_maps[buf] or {}
	self:apply_buffer_maps(buf, "tree")
end

function Session:map_quickfix_buffer(buf)
	if self.saved_maps[buf] then
		return
	end
	self.saved_maps[buf] = {}
	self:apply_buffer_maps(buf, "quickfix")
end

function Session:map_base_buffer(buf)
	self.saved_maps[buf] = self.saved_maps[buf] or {}
	self:apply_buffer_maps(buf, "base")
end

function Session:open(initial_rel)
	self.saved_diffopt = vim.o.diffopt
	-- inline:char等は0.12以降でのみ有効。未対応の項目は外して適用する。
	local items = {}
	for _, item in ipairs(config.options.diffopt) do
		if
			pcall(function()
				vim.o.diffopt = table.concat(vim.list_extend(vim.deepcopy(items), { item }), ",")
			end)
		then
			table.insert(items, item)
		end
	end
	vim.o.diffopt = table.concat(items, ",")

	self.origin_tab = api.nvim_get_current_tabpage()
	vim.cmd("tabnew")
	self.tab = api.nvim_get_current_tabpage()
	self.right_win = api.nvim_get_current_win()
	local empty_buf = api.nvim_get_current_buf()
	vim.cmd("leftabove vsplit")
	self.left_win = api.nvim_get_current_win()
	api.nvim_win_set_buf(self.left_win, self:placeholder("loading..."))
	api.nvim_set_current_win(self.right_win)

	self:attach_autocmds()
	if config.options.tree.enabled then
		tree_view.open(self)
		require("agent-review.resize").equalize(self)
	end
	self:show(initial_rel)
	local qf = config.options.quickfix
	if qf.auto then
		self:update_quickfix()
		if qf.open then
			self:open_quickfix_window()
		end
	end
	require("agent-review.claude").bring_terminal(self)

	if
		api.nvim_buf_is_valid(empty_buf)
		and api.nvim_buf_get_name(empty_buf) == ""
		and #vim.fn.win_findbuf(empty_buf) == 0
	then
		pcall(api.nvim_buf_delete, empty_buf, {})
	end
end

function Session:attach_autocmds()
	local group = self.augroup
	-- nested: 左窓にfiletypeを設定した時にFileType（treesitter・syntax）を発火させるため。
	api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
		group = group,
		nested = true,
		callback = function()
			local cur_buf = api.nvim_get_current_buf()
			if
				vim.bo[cur_buf].buftype == "quickfix"
				and self:valid()
				and api.nvim_get_current_tabpage() == self.tab
			then
				-- 一覧を見ながら]q/[qを押すことが多いので、quickfix窓でもレビューのキーを使えるようにする。
				self:map_quickfix_buffer(cur_buf)
				return
			end
			if self:valid() and self.tree_win and api.nvim_get_current_win() == self.tree_win then
				if cur_buf ~= self.tree_buf and not self.syncing then
					local win = self.tree_win
					vim.schedule(function()
						self:redirect_from_left(win)
					end)
				end
				return
			end
			if self:valid() and api.nvim_get_current_win() == self.left_win then
				if vim.b[api.nvim_win_get_buf(self.left_win)].agent_review_side ~= "base" and not self.syncing then
					-- 開いた側がカーソル位置を設定し終わってから移す。
					vim.schedule(function()
						self:redirect_from_left()
					end)
				end
				return
			end
			if self:valid() and api.nvim_get_current_win() == self.right_win then
				local buf = api.nvim_win_get_buf(self.right_win)
				if vim.b[buf].agent_review_side == "base" and vim.b[buf].agent_review_path and not self.syncing then
					-- quickfixから比較元側のコメントへ飛ぶと、baseのバッファが右窓に開く。
					-- 開いた側がカーソルを置いてから、右に作業ツリー側・左にbaseを並べ直す。
					vim.schedule(function()
						self:redirect_base_from_right()
					end)
					return
				end
				if buf ~= self.synced_buf or self.current_rel == nil then
					self.synced_buf = buf
					self:sync()
				end
			end
		end,
	})
	for _, win in ipairs({ self.left_win, self.right_win }) do
		api.nvim_create_autocmd("WinClosed", {
			group = group,
			pattern = tostring(win),
			callback = function()
				vim.schedule(function()
					require("agent-review").close()
				end)
			end,
		})
	end
	api.nvim_create_autocmd("TabClosed", {
		group = group,
		callback = function()
			if not api.nvim_tabpage_is_valid(self.tab) then
				vim.schedule(function()
					require("agent-review").close()
				end)
			end
		end,
	})
	api.nvim_create_autocmd("ColorScheme", { group = group, callback = highlight.setup })
	require("agent-review.resize").attach(self)
	self:watch()
end

---作業ツリーの変更を監視して自動でrefreshする。
function Session:watch()
	self.fs_watchers = {}
	local opts = config.options.auto_refresh
	if self.opts.watch == false or not (opts and opts.enabled ~= false) then
		return
	end
	local timer = vim.uv.new_timer()
	self.refresh_timer = timer
	self.head_sha = git.resolve_rev(self.root, "HEAD")
	local pending_full = false
	---@param full boolean falseなら比較元のコミットが動いた時だけrefreshする
	local function schedule_refresh(full)
		if timer:is_closing() then
			return
		end
		pending_full = pending_full or full ~= false
		timer:stop()
		timer:start(
			opts.debounce or 200,
			0,
			vim.schedule_wrap(function()
				local full_now = pending_full
				pending_full = false
				if not (self:valid() and require("agent-review")._session == self) then
					return
				end
				-- ブランチモードではcommitしても比較元は動かないが、状態（未追跡→追加）は変わる。
				if full_now or self:base_moved() or self:head_moved() then
					require("agent-review").refresh()
				end
			end)
		)
	end
	-- recursiveはmacOS/Windowsのみ。Linuxでは直下しか監視できないので下のautocmdで補う。
	local function watch_dir(path, on_change)
		local handle = vim.uv.new_fs_event()
		if handle and handle:start(path, { recursive = true }, function(err, filename)
			if not err then
				on_change(filename)
			end
		end) then
			table.insert(self.fs_watchers, handle)
		elseif handle then
			handle:close()
		end
	end
	watch_dir(self.root, function(filename)
		-- .git内はrefresh中のgit status自身も書き込むので、refreshすると止まらなくなる。
		-- commit等で比較元が動いたかだけを（書き込みの無いrev-parseで）確かめる。
		schedule_refresh(not (filename and (filename == ".git" or filename:sub(1, 5) == ".git/")))
	end)
	-- commit・reset・checkoutで比較元が動いたことに気づくため、gitディレクトリも直接監視する。
	-- Linuxは直下しか見られず作業フォルダの監視では.git内の変更が届かないが、
	-- これらの操作では必ずgitディレクトリ直下のindex・HEAD・ORIG_HEAD等が書き換わる。
	-- worktreeではrefが作業フォルダの外の共通ディレクトリにあるので、そちらも監視する。
	local seen = {}
	for _, dir in ipairs({ git.git_dir(self.root), git.common_dir(self.root) }) do
		if dir and not seen[dir] then
			seen[dir] = true
			watch_dir(dir, function()
				schedule_refresh(false)
			end)
		end
	end
	-- BufEnterはsync()自身が発火させるのでrefreshが止まらなくなる。ここには含めない。
	api.nvim_create_autocmd({ "FocusGained", "TermLeave" }, { group = self.augroup, callback = schedule_refresh })
end

---今の比較元になるべきコミット。ブランチモードは分岐元ブランチとの merge-base（rebaseで動く）。
---@return string|nil
function Session:target_sha()
	if self.mode == "branch" then
		return git.merge_base(self.root, "HEAD", self.base)
	end
	return git.resolve_rev(self.root, self.base)
end

---指定したrev（HEAD等）が開いた時と別のコミットを指しているか。
function Session:base_moved()
	local opts = config.options.auto_refresh
	if self.opts.follow_base == false or (type(opts) == "table" and opts.follow_base == false) then
		return false
	end
	local sha = self:target_sha()
	-- rebase途中などで解決できない時は動いていない扱いにする（refreshを繰り返さないため）。
	return sha ~= nil and sha ~= self.base_sha
end

---HEADが前回確かめた時から別のコミットへ動いたか（commit・reset・checkout）。
---.git内の書き込みでrefreshすると止まらなくなるので、HEADが動いた時だけを拾う。
function Session:head_moved()
	local sha = git.resolve_rev(self.root, "HEAD")
	if sha == nil or sha == self.head_sha then
		return false
	end
	self.head_sha = sha
	return true
end

---commitした変更をレビューから外すため、revが動いたら比較元をそのコミットへ移す。
---@return boolean moved
function Session:follow_base()
	if not self:base_moved() then
		return false
	end
	self:set_base(self:target_sha())
	-- 空ツリーと比べていた（まだcommitが無かった）時の見出しを、最初のcommitで普通の名前に戻す。
	if self.mode == "working" then
		self.label = self.base
	end
	return true
end

---比較のしかた（未commit / ブランチ全体 / 指定rev）を切り替える。
---@param ctx { mode: "working"|"branch"|"rev", base: string, base_sha: string, label: string }
function Session:set_mode(ctx)
	self.mode = ctx.mode
	self.base = ctx.base
	self.label = ctx.label
	self:set_base(ctx.base_sha)
	-- 同じコミットでも見出し（モード名）は変わるので描き直す。
	tree_view.render(self)
end

---比較元を別のコミットに移す（commitへの追従、PRへの新しいpush）。
function Session:set_base(sha)
	if sha == self.base_sha then
		return
	end
	self.base_sha = sha
	self.short_sha = sha:sub(1, 8)
	-- 表示中のバッファを今消すと左窓に別のバッファが入り追従が乱れるので、sync()で差し替えた後に消す。
	self.stale_bufs = vim.list_extend(self.stale_bufs or {}, vim.tbl_values(self.base_bufs))
	self.base_bufs = {}
	self.base_cache = {}
end

function Session:wipe_stale_buffers()
	local remaining = {}
	for _, buf in ipairs(self.stale_bufs or {}) do
		if api.nvim_buf_is_valid(buf) then
			if #vim.fn.win_findbuf(buf) == 0 then
				pcall(api.nvim_buf_delete, buf, { force = true })
			else
				table.insert(remaining, buf)
			end
		end
	end
	self.stale_bufs = remaining
end

function Session:unwatch()
	for _, handle in ipairs(vim.list_extend({ self.refresh_timer }, self.fs_watchers or {})) do
		if handle and not handle:is_closing() then
			handle:close()
		end
	end
end

---レビュータブにあるレビューと無関係な窓（ヘルプ・別ファイル・エージェントのターミナル等）。
---タブを閉じると一緒に消えてしまうので、閉じた後に戻り先のタブで表示し直す。
---@param skip_buf? integer claudecode.nvimのターミナル。claudecode自身のAPIで戻すので除外する。
function Session:foreign_windows(skip_buf)
	local out = {}
	for _, win in ipairs(api.nvim_tabpage_list_wins(self.tab)) do
		local buf = api.nvim_win_get_buf(win)
		local info = vim.fn.getwininfo(win)[1]
		if
			win ~= self.left_win
			and win ~= self.right_win
			and buf ~= skip_buf
			and api.nvim_win_get_config(win).relative == ""
			and info.quickfix == 0
			-- agent-review自身の窓（PRの会話など）はレビューと一緒に閉じる。
			and not api.nvim_buf_get_name(buf):match("^agent%-review://")
		then
			table.insert(out, {
				buf = buf,
				width = api.nvim_win_get_width(win),
				height = api.nvim_win_get_height(win),
				vertical = api.nvim_win_get_width(win) < vim.o.columns,
			})
		end
	end
	return out
end

local function restore_windows(list)
	for _, w in ipairs(list) do
		if api.nvim_buf_is_valid(w.buf) then
			-- win = -1 で現在のタブの端（botright相当）に分割し、フォーカスは動かさない。
			pcall(api.nvim_open_win, w.buf, false, {
				split = w.vertical and "right" or "below",
				win = -1,
				width = w.vertical and w.width or nil,
				height = (not w.vertical) and w.height or nil,
			})
		end
	end
end

function Session:close()
	if self.closed then
		return
	end
	self.closed = true
	self:unwatch()
	pcall(api.nvim_del_augroup_by_id, self.augroup)
	if self.pr then
		require("agent-review.pr.threads").clear_all()
	end
	local claude = require("agent-review.claude")
	local claude_visible = claude.terminal_visible_in(self.tab)

	for buf, maps in pairs(self.saved_maps) do
		if api.nvim_buf_is_valid(buf) then
			for key, prev in pairs(maps) do
				local mode, lhs = key:sub(1, 1), key:sub(2)
				pcall(vim.keymap.del, mode, lhs, { buffer = buf })
				if prev then
					vim.fn.mapset(mode, false, prev)
				end
			end
		end
	end

	local foreign = {}
	if self.tab and api.nvim_tabpage_is_valid(self.tab) then
		if #api.nvim_list_tabpages() > 1 then
			foreign = self:foreign_windows(claude.terminal_buf())
			pcall(vim.cmd.tabclose, api.nvim_tabpage_get_number(self.tab))
			if self.origin_tab and api.nvim_tabpage_is_valid(self.origin_tab) then
				api.nvim_set_current_tabpage(self.origin_tab)
			end
		else
			tree_view.close(self)
			if api.nvim_win_is_valid(self.right_win) then
				set_diff(self.right_win, false)
				vim.wo[self.right_win].winhighlight = ""
				vim.wo[self.right_win].winbar = ""
			end
			if api.nvim_win_is_valid(self.left_win) then
				pcall(api.nvim_win_close, self.left_win, true)
			end
		end
	end

	if self:qf_list_alive() and next(self.deleted_bufs) then
		-- 削除ファイル用のバッファを消すとエントリが壊れるので、パス指定に戻しておく。
		pcall(self.update_quickfix, self, self.qf_mode, { resolve_deleted = false })
	end

	local scratch = vim.list_extend(vim.tbl_values(self.base_bufs), vim.tbl_values(self.deleted_bufs))
	vim.list_extend(scratch, self.stale_bufs or {})
	table.insert(scratch, self.empty_buf)
	table.insert(scratch, self.placeholder_buf)
	table.insert(scratch, self.tree_buf)
	for _, buf in ipairs(scratch) do
		if buf and api.nvim_buf_is_valid(buf) then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
	end

	if self.saved_diffopt then
		vim.o.diffopt = self.saved_diffopt
	end

	claude.restore_terminal(self, claude_visible)
	restore_windows(foreign)
end

return Session
