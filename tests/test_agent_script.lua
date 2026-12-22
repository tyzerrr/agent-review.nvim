local H = dofile("tests/helpers.lua")
local eq = MiniTest.expect.equality
local child = H.new_child()

local SCRIPT = vim.fn.fnamemodify("skills/agent-review/scripts/agent-review-nvim", ":p")

local root

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			child.setup()
			root = H.make_repo({ ["a.txt"] = { "a1", "a2" }, ["it's.txt"] = { "q" } })
			H.write(root, "a.txt", { "a1", "A2" })
			H.write(root, "it's.txt", { "Q" })
			child.lua([[vim.cmd.cd(...); require("agent-review").setup({})]], { root })
		end,
		post_once = child.stop,
	},
})

---スクリプトを実行する。env は上書きする環境変数（false で消す）。
local function run(args, env, cwd)
	local full = { NVIM = child.job.address, AGENT_REVIEW_NVIM = false }
	for k, v in pairs(env or {}) do
		full[k] = v
	end
	local clean = {}
	for k, v in pairs(vim.fn.environ()) do
		clean[k] = v
	end
	for k, v in pairs(full) do
		clean[k] = v or nil
	end
	local res = vim.system(vim.list_extend({ SCRIPT }, args), { cwd = cwd or root, env = clean, clear_env = true, text = true }):wait()
	local ok, json = pcall(vim.json.decode, vim.trim(res.stdout))
	return res.code, ok and json or nil, res.stdout .. res.stderr
end

T["opens the review in the Neovim it runs inside ($NVIM)"] = function()
	local code, out = run({ "open", "a.txt:2" })
	eq({ code, out.ok }, { 0, true })
	local _, s = run({ "status" })
	eq({ s.open, s.current.path, s.current.line }, { true, "a.txt", 2 })
end

T["passes paths with quotes through unchanged"] = function()
	local code = run({ "open", "it's.txt" })
	eq(code, 0)
	local _, s = run({ "status" })
	eq(s.current.path, "it's.txt")
end

T["status is the default command"] = function()
	local code, out = run({})
	eq({ code, out.ok, out.open }, { 0, true, false })
end

T["exits non-zero with the reason when the command fails"] = function()
	local clean = H.make_repo({ ["c.txt"] = { "c" } })
	local code, out = run({ "open" }, nil, clean)
	eq(code, 1)
	eq(out.error:find("no changes", 1, true) ~= nil, true)
end

T["AGENT_REVIEW_NVIM chooses the server"] = function()
	local code, out = run({ "status" }, { NVIM = false, AGENT_REVIEW_NVIM = child.job.address })
	eq({ code, out.ok }, { 0, true })
end

T["finds a running Neovim whose directory is the repository, skipping stale sockets"] = function()
	local run_dir = vim.fn.resolve(vim.fn.tempname())
	vim.fn.mkdir(run_dir, "p")
	-- 落ちた Neovim が残したソケット（プロセスはもう無い）
	local stale = vim.uv.new_pipe(false)
	stale:bind(run_dir .. "/nvim.999999.0")
	stale:close()
	local addr = vim.fn.tempname()
	local job = vim.fn.jobstart({ "nvim", "--clean", "--headless", "-u", "scripts/minimal_init.lua", "--listen", addr, "-c", "cd " .. vim.fn.fnameescape(root) }, {
		env = { NVIM = "" },
	})
	vim.wait(5000, function()
		return vim.uv.fs_stat(addr) ~= nil
	end, 20)
	-- 既定の場所（stdpath("run")/nvim.<pid>.0）に置かれたように見せる
	vim.uv.fs_symlink(addr, ("%s/nvim.%d.0"):format(run_dir, vim.fn.jobpid(job)))
	local code, out = run({ "status" }, { NVIM = false, XDG_RUNTIME_DIR = run_dir, TMPDIR = run_dir })
	local listed = vim.system({ SCRIPT, "servers" }, { env = { XDG_RUNTIME_DIR = run_dir, TMPDIR = run_dir } }):wait().stdout
	vim.fn.jobstop(job)
	eq({ code, out and out.ok }, { 0, true })
	eq(listed:find("999999", 1, true), nil)
end

T["says how to fix it when no Neovim is found"] = function()
	local empty = vim.fn.resolve(vim.fn.tempname())
	vim.fn.mkdir(empty, "p")
	local code, _, raw = run({ "status" }, { NVIM = false, XDG_RUNTIME_DIR = empty, TMPDIR = empty, USER = "nobody-agent-review" })
	eq(code, 1)
	eq(raw:find("AGENT_REVIEW_NVIM", 1, true) ~= nil, true)
end

T["reports when the plugin is not installed in that Neovim"] = function()
	local bare = MiniTest.new_child_neovim()
	bare.start({ "--clean" })
	local code, _, raw = run({ "status" }, { NVIM = bare.job.address })
	bare.stop()
	eq(code, 1)
	eq(raw:find("agent-review.nvim", 1, true) ~= nil, true)
end

return T
