local H = dofile("tests/helpers.lua")
local eq = MiniTest.expect.equality
local child = H.new_child()

local T = MiniTest.new_set({
	hooks = {
		pre_case = child.setup,
		post_once = child.stop,
	},
})

-- base: a.go / a_test.go / b.go。作業ツリーで3つとも変更する。
local function setup_repo()
	local root = H.make_repo({
		["a.go"] = { "package a", "func A() int { return 1 }" },
		["a_test.go"] = { "package a", "func TestA() {}" },
		["b.go"] = { "package a", "func B() int { return 1 }" },
	})
	H.write(root, "a.go", { "package a", "func A() int { return 2 }" })
	H.write(root, "a_test.go", { "package a", "func TestA() { A() }" })
	H.write(root, "b.go", { "package a", "func B() int { return 2 }" })
	child.lua("vim.cmd.cd(...)", { root })
	return root
end

local function review_names()
	return child.lua_get([[vim.tbl_map(function(f) return f.path end, require("agent-review")._session.review_files)]])
end

local function is_viewed(rel)
	return child.lua_get([[require("agent-review")._session:is_viewed(...)]], { rel })
end

local function right_name()
	return child.lua_get(
		[[vim.fn.fnamemodify(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(require("agent-review")._session.right_win)), ":t")]]
	)
end

local function right_winbar()
	return child.lua_get([[vim.wo[require("agent-review")._session.right_win].winbar]])
end

local function tree_winbar()
	return child.lua_get([[vim.wo[require("agent-review")._session.tree_win].winbar]])
end

local function focus_tree(line)
	child.lua(
		[[vim.api.nvim_set_current_win(require("agent-review")._session.tree_win)
		vim.api.nvim_win_set_cursor(0, { ..., 0 })]],
		{ line }
	)
end

local function wait_for(expr)
	return child.lua(("return vim.wait(3000, function() return %s end, 20)"):format(expr))
end

T["tests.hide"] = MiniTest.new_set()

T["tests.hide"]["test files are listed by default"] = function()
	setup_repo()
	child.lua([[require("agent-review").open()]])
	eq(review_names(), { "a.go", "a_test.go", "b.go" })
end

T["tests.hide"]["leaves test files out of the tree, ]f and the winbar count"] = function()
	setup_repo()
	child.lua([[require("agent-review").setup({ tests = { hide = true }, tree = { width = 60 } })]])
	child.lua([[require("agent-review").open()]])
	eq(review_names(), { "a.go", "b.go" })
	eq(tree_winbar():match("1 test hidden") ~= nil, true)
	eq(right_name(), "a.go")
	eq(right_winbar():match("%[1/2%]") ~= nil, true)
	child.lua([[require("agent-review").next_file()]])
	eq(right_name(), "b.go")
	child.lua([[require("agent-review").next_file()]])
	eq(right_name(), "a.go")
end

T["tests.hide"]["leaves test files out of the picker"] = function()
	setup_repo()
	child.lua([[require("agent-review").setup({ tests = { hide = true } })]])
	eq(
		child.lua_get([[vim.tbl_map(function(i) return i.path end, require("agent-review.picker").items())]]),
		{ "a.go", "b.go" }
	)
end

T["tests.hide"]["a test file opened directly still shows its diff"] = function()
	local root = setup_repo()
	child.lua([[require("agent-review").setup({ tests = { hide = true } })]])
	child.lua([[require("agent-review").open()]])
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.right_win)]])
	child.cmd("edit " .. root .. "/a_test.go")
	child.lua("vim.wait(50)")
	eq(
		child.lua_get(
			[[vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(require("agent-review")._session.left_win), 0, -1, false)]]
		),
		{ "package a", "func TestA() {}" }
	)
	eq(child.lua_get([[vim.wo[require("agent-review")._session.right_win].diff]]), true)
end

T["tests.hide"]["a change only in tests reports no changes"] = function()
	local root = H.make_repo({ ["a.go"] = { "package a" }, ["a_test.go"] = { "package a" } })
	H.write(root, "a_test.go", { "package a", "// more" })
	child.lua("vim.cmd.cd(...)", { root })
	child.lua([[require("agent-review").setup({ tests = { hide = true } })]])
	child.lua([[_G.msgs = {}; vim.notify = function(m) table.insert(_G.msgs, m) end]])
	child.lua([[require("agent-review").open()]])
	eq(child.lua_get([[require("agent-review")._session]]), vim.NIL)
	eq(child.lua_get([[_G.msgs[#_G.msgs] ]]):match("no changes") ~= nil, true)
end

T["viewed"] = MiniTest.new_set()

T["viewed"]["<leader>dv in the review windows marks the shown file"] = function()
	setup_repo()
	child.lua([[vim.g.mapleader = " "]])
	child.lua([[require("agent-review").open()]])
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.right_win)]])
	child.type_keys(" dv")
	eq(is_viewed("a.go"), true)
	eq(right_winbar():match("viewed") ~= nil, true)
	child.lua([[vim.api.nvim_set_current_win(require("agent-review")._session.left_win)]])
	child.type_keys(" dv")
	eq(is_viewed("a.go"), false)
	eq(right_winbar():match("viewed") == nil, true)
end

T["viewed"]["is cleared when the agent changes the file again"] = function()
	local root = setup_repo()
	child.lua([[require("agent-review").open()]])
	focus_tree(3)
	child.type_keys("<Tab>")
	eq(is_viewed("b.go"), true)
	H.write(root, "b.go", { "package a", "func B() int { return 3 }" })
	eq(wait_for([[not require("agent-review")._session:is_viewed("b.go")]]), true)
end

T["viewed"]["survives closing and reopening the review"] = function()
	setup_repo()
	child.lua([[require("agent-review").open()]])
	focus_tree(3)
	child.type_keys("<Tab>")
	child.lua([[require("agent-review").close()]])
	child.lua([[require("agent-review").open()]])
	eq(is_viewed("b.go"), true)
	eq(is_viewed("a.go"), false)
end

T["viewed"]["is stored inside .git"] = function()
	local root = setup_repo()
	child.lua([[require("agent-review").open()]])
	focus_tree(1)
	child.type_keys("<Tab>")
	local stored = vim.json.decode(table.concat(vim.fn.readfile(root .. "/.git/agent-review/viewed.json"), "\n"))
	eq(stored["a.go"] ~= nil, true)
	eq(vim.trim(H.git(root, { "status", "--porcelain", "--", ".git" })), "")
end

return T
