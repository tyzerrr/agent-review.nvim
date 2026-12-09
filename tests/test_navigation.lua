local H = dofile("tests/helpers.lua")
local eq = MiniTest.expect.equality
local child = H.new_child()

local T = MiniTest.new_set({
	hooks = {
		pre_case = child.setup,
		post_once = child.stop,
	},
})

local function setup_repo()
	local root = H.make_repo({
		["a.lua"] = { "a1", "a2", "a3", "a4", "a5" },
		["b.lua"] = { "b1", "b2" },
		["c.lua"] = { "c1" },
		["d.lua"] = { "gone" },
	})
	H.write(root, "a.lua", { "a1", "a2", "a3", "A4", "a5" })
	H.write(root, "b.lua", { "b1", "b2", "b3" })
	vim.fn.delete(root .. "/d.lua")
	child.lua("vim.cmd.cd(...)", { root })
	return root
end

local function right_name()
	return child.lua_get(
		[[vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(require("agent-review")._session.right_win))]]
	)
end

local function left_lines()
	return child.lua_get(
		[[vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(require("agent-review")._session.left_win), 0, -1, false)]]
	)
end

T["hunk jump"] = MiniTest.new_set()

local function setup_multi_hunk_repo()
	local root = H.make_repo({
		["a.lua"] = { "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10" },
		["b.lua"] = { "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8" },
		["c.lua"] = { "unchanged" },
		["d.lua"] = { "gone1", "gone2" },
	})
	-- a.lua: ハンク1 (3..4行目), ハンク2 (9行目)
	H.write(root, "a.lua", { "a1", "a2", "A3", "A4", "a5", "a6", "a7", "a8", "A9", "a10" })
	-- b.lua: ハンク1 (2行目), ハンク2 (7..8行目)
	H.write(root, "b.lua", { "b1", "B2", "b3", "b4", "b5", "b6", "B7", "B8" })
	-- d.lua: 削除ファイル
	vim.fn.delete(root .. "/d.lua")
	child.lua("vim.cmd.cd(...)", { root })
	return root
end

local function right_pos()
	return child.lua([[
		local s = require("agent-review")._session
		local buf = vim.api.nvim_win_get_buf(s.right_win)
		return { vim.api.nvim_buf_get_name(buf), vim.api.nvim_win_get_cursor(s.right_win)[1] }
	]])
end

T["hunk jump"]["]c and [c jump across hunks and cross file boundaries with wrap-around"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	-- a.lua の1行目から開始
	eq(right_pos(), { root .. "/a.lua", 1 })
	child.type_keys("]c")
	eq(right_pos(), { root .. "/a.lua", 3 })
	child.type_keys("]c")
	eq(right_pos(), { root .. "/a.lua", 9 })
	-- a.lua の末尾ハンクから次のファイル b.lua の最初のハンクへ跨ぐ
	child.type_keys("]c")
	eq(right_pos(), { root .. "/b.lua", 2 })
	child.type_keys("]c")
	eq(right_pos(), { root .. "/b.lua", 7 })
	-- 削除ファイル d.lua へ跨ぐ
	child.type_keys("]c")
	eq(right_pos(), { "agent-review://deleted/d.lua", 1 })
	-- 最後から最初へ折り返す
	child.type_keys("]c")
	eq(right_pos(), { root .. "/a.lua", 3 })
	-- 最初から最後へ逆向き折り返す
	child.type_keys("[c")
	eq(right_pos(), { "agent-review://deleted/d.lua", 1 })
	child.type_keys("[c")
	eq(right_pos(), { root .. "/b.lua", 7 })
	child.type_keys("[c")
	eq(right_pos(), { root .. "/b.lua", 2 })
	child.type_keys("[c")
	eq(right_pos(), { root .. "/a.lua", 9 })
end

T["hunk jump"]["from inside a multi-line hunk, ]c goes to the next hunk and [c goes to the previous hunk"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	-- a.lua のハンク1 (3..4行目) の途中である4行目に置く
	child.lua([[vim.api.nvim_win_set_cursor(require("agent-review")._session.right_win, { 4, 0 })]])
	child.type_keys("]c")
	eq(right_pos(), { root .. "/a.lua", 9 })
	-- b.lua のハンク2 (7..8行目) の途中である8行目から [c すると b.lua のハンク1 (2行目) へ戻る
	child.lua([[require("agent-review")._session:show("b.lua")]])
	child.lua([[vim.api.nvim_win_set_cursor(require("agent-review")._session.right_win, { 8, 0 })]])
	child.type_keys("[c")
	eq(right_pos(), { root .. "/b.lua", 2 })
end

T["hunk jump"]["accepts a count (2]c / 2[c)"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	child.lua([[vim.api.nvim_win_set_cursor(require("agent-review")._session.right_win, { 3, 0 })]])
	child.type_keys("2]c")
	eq(right_pos(), { root .. "/b.lua", 2 })
	child.type_keys("2[c")
	eq(right_pos(), { root .. "/a.lua", 3 })
end

T["hunk jump"]["works from the base window and moves its cursor to the base line"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	child.lua([[
		local s = require("agent-review")._session
		vim.api.nvim_set_current_win(s.left_win)
		vim.api.nvim_win_set_cursor(s.left_win, { 1, 0 })
	]])
	child.type_keys("]c")
	eq(child.lua_get([[vim.api.nvim_get_current_win() == require("agent-review")._session.left_win]]), true)
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(require("agent-review")._session.left_win)[1] ]]), 3)
	child.type_keys("]c")
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(require("agent-review")._session.left_win)[1] ]]), 9)
	child.type_keys("]c")
	eq(right_name(), root .. "/b.lua")
	eq(child.lua_get([[vim.api.nvim_get_current_win() == require("agent-review")._session.left_win]]), true)
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(require("agent-review")._session.left_win)[1] ]]), 2)
end

T["hunk jump"]["jumps into the review from an unchanged file"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	child.cmd("edit " .. root .. "/c.lua")
	child.type_keys("]c")
	eq(right_pos(), { root .. "/a.lua", 3 })
	child.cmd("edit " .. root .. "/c.lua")
	child.type_keys("[c")
	eq(right_pos(), { "agent-review://deleted/d.lua", 1 })
end

T["hunk jump"]["skips hidden test files when tests.hide is enabled"] = function()
	local root = H.make_repo({
		["a.go"] = { "package a", "func A() int { return 1 }" },
		["a_test.go"] = { "package a", "func TestA() {}" },
		["b.go"] = { "package a", "func B() int { return 1 }" },
	})
	H.write(root, "a.go", { "package a", "func A() int { return 2 }" })
	H.write(root, "a_test.go", { "package a", "func TestA() { A() }" })
	H.write(root, "b.go", { "package a", "func B() int { return 2 }" })
	child.lua("vim.cmd.cd(...)", { root })
	child.lua([[require("agent-review").setup({ tests = { hide = true } })]])
	child.lua([[require("agent-review").open()]])
	child.lua([[vim.api.nvim_win_set_cursor(require("agent-review")._session.right_win, { 2, 0 })]])
	child.type_keys("]c")
	eq(right_pos(), { root .. "/b.go", 2 })
end

T["hunk jump"]["]c outside the review tab falls back to the global mapping"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[_G.global_c = 0; vim.keymap.set("n", "]c", function() _G.global_c = _G.global_c + 1 end)]])
	child.lua([[require("agent-review").open()]])
	child.cmd("tabprevious")
	child.cmd("edit " .. root .. "/a.lua")
	child.type_keys("]c")
	eq(child.lua_get("_G.global_c"), 1)
end

T["file step"] = MiniTest.new_set()

T["file step"]["]f and [f land on the first changed line of the target file"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	-- a.lua から ]f → b.lua の最初の変更行 (2行目)
	child.type_keys("]f")
	eq(right_pos(), { root .. "/b.lua", 2 })
	-- b.lua から [f → a.lua の最初の変更行 (3行目)
	child.type_keys("[f")
	eq(right_pos(), { root .. "/a.lua", 3 })
	-- 削除ファイル d.lua へ移ってもエラーにならず 1行目に揃う
	child.type_keys("[f")
	eq(right_pos(), { "agent-review://deleted/d.lua", 1 })
end

T["file step"]["]f from the base window aligns the base cursor to the first change"] = function()
	local root = setup_multi_hunk_repo()
	child.lua([[require("agent-review").open()]])
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.left_win)]])
	child.type_keys("]f")
	eq(right_name(), root .. "/b.lua")
	eq(child.lua_get([[vim.api.nvim_get_current_win() == require("agent-review")._session.left_win]]), true)
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(require("agent-review")._session.left_win)[1] ]]), 2)
	child.type_keys("[f")
	eq(right_name(), root .. "/a.lua")
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(require("agent-review")._session.left_win)[1] ]]), 3)
end

T["fallthrough"] = MiniTest.new_set()

T["fallthrough"]["]f outside the review tab falls back to the global mapping"] = function()
	local root = setup_repo()
	child.lua([[_G.global_f = 0; vim.keymap.set("n", "]f", function() _G.global_f = _G.global_f + 1 end)]])
	child.lua([[require("agent-review").open()]])
	child.cmd("tabprevious")
	child.cmd("edit " .. root .. "/a.lua")
	child.type_keys("]f")
	eq(child.lua_get("_G.global_f"), 1)
end

T["redirect"] = MiniTest.new_set()

T["redirect"]["a file opened in the base window moves to the right window"] = function()
	local root = setup_repo()
	child.lua([[require("agent-review").open()]])
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.left_win)]])
	child.cmd("edit +3 " .. root .. "/b.lua")
	child.lua("vim.wait(50)")
	eq(right_name(), root .. "/b.lua")
	eq(left_lines(), { "b1", "b2" })
	eq(child.lua_get([[vim.bo[vim.api.nvim_win_get_buf(require("agent-review")._session.left_win)].buftype]]), "nofile")
	eq(child.lua_get([[vim.api.nvim_get_current_win() == require("agent-review")._session.right_win]]), true)
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(0)[1] ]]), 3)
end

T["picker"] = MiniTest.new_set()

T["picker"]["items() lists changed files with stats"] = function()
	local root = setup_repo()
	child.lua([[require("agent-review").open()]])
	local items = child.lua(
		[[return vim.tbl_map(function(i) return { i.path, i.lnum, i.display } end, require("agent-review.picker").items())]]
	)
	eq(items[1][1], "a.lua")
	eq(items[1][2], 4)
	eq(items[1][3]:match("%+1 %-1") ~= nil, true)
	eq(root ~= nil, true)
end

T["picker"]["select() opens the review when it is not open yet"] = function()
	local root = setup_repo()
	child.lua([[
		local picker = require("agent-review.picker")
		local item = vim.tbl_filter(function(i) return i.path == "b.lua" end, picker.items())[1]
		picker.select(item)
	]])
	eq(right_name(), root .. "/b.lua")
	eq(left_lines(), { "b1", "b2" })
	eq(child.lua_get([[vim.api.nvim_win_get_cursor(0)[1] ]]), 3)
end

T["picker"]["falls back to vim.ui.select without telescope"] = function()
	local root = setup_repo()
	child.lua([[require("agent-review").setup({ picker = "auto" })]])
	child.lua([[vim.ui.select = function(items, _, cb) _G.ui_count = #items; cb(items[2]) end]])
	child.lua([[require("agent-review").open()]])
	child.lua([[require("agent-review").files()]])
	eq(child.lua_get("_G.ui_count"), 3)
	eq(right_name(), root .. "/b.lua")
end

T["picker"]["telescope extension opens and selects"] = function()
	if vim.fn.isdirectory("deps/telescope.nvim") == 0 then
		MiniTest.skip("telescope.nvim not available")
	end
	local root = setup_repo()
	child.lua(
		[[
		local deps = ...
		vim.opt.rtp:prepend(deps .. "/plenary.nvim")
		vim.opt.rtp:prepend(deps .. "/telescope.nvim")
		vim.cmd("runtime plugin/telescope.lua")
		require("telescope").setup({})
		require("telescope").load_extension("agent_review")
	]],
		{ vim.fn.getcwd() .. "/deps" }
	)
	child.lua([[require("agent-review").open()]])
	child.cmd("Telescope agent_review")
	child.lua("vim.wait(500, function() return vim.bo.filetype == 'TelescopePrompt' end)")
	eq(child.bo.filetype, "TelescopePrompt")
	child.type_keys("b.lua")
	child.lua("vim.wait(300)")
	child.type_keys("<CR>")
	child.lua("vim.wait(300)")
	eq(right_name(), root .. "/b.lua")
	eq(left_lines(), { "b1", "b2" })
end

return T
