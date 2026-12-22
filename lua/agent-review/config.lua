local M = {}

---@class AgentReviewConfig
M.defaults = {
	-- 比較元。:AgentReview <rev> で上書きできる。
	base = "HEAD",
	-- セッション中だけ適用し、閉じたら元に戻す。
	diffopt = {
		"internal",
		"filler",
		"closeoff",
		"inline:char",
		"linematch:60",
		"algorithm:histogram",
		"indent-heuristic",
	},
	-- falseなら変更のない領域を畳まず、VSCodeのようにファイル全体を表示する。
	fold_unchanged = false,
	-- 片側にしかない行の反対側に表示する埋め草文字。
	fillchar = "╱",
	winbar = true,
	-- "auto": telescope.nvimがあれば使い、無ければvim.ui.select。"telescope" | "ui_select" で固定もできる。
	picker = "auto",
	-- 画面左の変更ファイルのツリー（VSCodeのエクスプローラー風）。
	tree = {
		enabled = true,
		width = 32,
		-- ツリーでカーソルを動かすと、その行のファイルのdiffを右に出す（フォーカスはツリーに残る）。
		follow_cursor = true,
		-- mini.icons か nvim-web-devicons があればファイルの種類のアイコンを付ける。
		icons = true,
	},
	-- ブランチモード（:AgentReviewBranch、ツリーで m）。ブランチが分岐した地点からの変更を、commit済みも含めて見る。
	branch = {
		-- 分岐元のブランチ。nil なら開いているPRのベース → <remote>/HEAD → <remote>/main → <remote>/master → main → master の順に探す。
		base = nil,
		remote = "origin",
		-- true なら現在のブランチに紐づくオープンなPRのベースブランチを自動で使う（stacked PR 対応）。
		detect_pr_base = true,
	},
	tests = {
		-- true: テストファイルをツリー・]f・ピッカーから外し、実装だけをレビューする。
		hide = false,
		-- テストファイルとみなすパスのLuaパターン（"/" を先頭に付けたroot相対パスに照合）。
		-- nil なら組み込み（Go/JS/TS/Python/Lua/Rust の慣例）。extra_patterns は組み込みに追加する。
		patterns = nil,
		extra_patterns = {},
	},
	-- GitHubのPRレビュー。
	pr = {
		-- gh CLI の実行ファイル。
		gh = "gh",
		-- PRのコード・キャッシュ・下書きの置き場所。nil なら $XDG_STATE_HOME/agent-review（無ければ ~/.local/state/agent-review）。
		state_dir = nil,
		-- PRを探すGitHubリポジトリを決めるgitのリモート。forkで作業しているなら "upstream" 等にする。
		remote = "origin",
		-- :AgentReviewPR で出す一覧。各要素が1つの検索で、結果をまとめて（重複を除いて）表示する。
		-- 使えるキー: author / reviewer（チーム経由の依頼も含む）/ assignee / involves / mentions /
		-- label（文字列か配列）/ base / head / draft（true|false）/ state（下の state を上書き）
		lists = {
			{ author = "@me" },
			{ reviewer = "@me" },
		},
		-- 全リストに共通のPRの状態: "open" | "closed" | "merged" | "all"
		state = "open",
		-- :AgentReviewPR <名前> で使う一覧。値は lists と同じ形の配列か、GitHubの検索クエリの文字列。
		presets = {},
		-- この秒数以内に開き直した一覧はGitHubに問い合わせずキャッシュを使う。
		list_ttl = 60,
		-- 1つの検索で取得するPRの最大数。
		limit = 50,
		-- レビューコメントのある行のサイン（解決済みは resolved_sign）。
		comment_sign = "💬",
		resolved_sign = "✓",
		draft_sign = "📝",
		-- 手元のチェックアウトからPRのコードへリンクする、git管理外の依存ディレクトリの名前。
		-- PRのコードには node_modules 等が無く、LSPが import を解決できないため。false で無効。
		link_dirs = { "node_modules" },
	},
	-- エージェントがファイルを書き換えたら自動でrefreshする。false で無効。
	auto_refresh = {
		enabled = true,
		-- 連続した書き込みを1回のrefreshにまとめる待ち時間(ms)
		debounce = 200,
		-- base（HEAD等）が別のコミットを指したら比較元も移す。commitした変更はレビューから消える。
		-- false で開いた時のコミットに固定する。
		follow_base = true,
	},
	-- 値は "キー" | { "キー", ... } | false（無効）。keymaps = false で全て無効。
	-- 操作名の一覧は lua/agent-review/keymaps.lua の actions を参照。
	-- 未知の名前に { "キー", function(session) end, desc = "", mode = "n" } を渡すと独自の操作を追加できる。
	keymaps = {
		-- どこからでも使えるキー（setup()を呼んだ時に設定される）
		global = {
			toggle = "<leader>dr",
			open_rev = "<leader>dR",
			files = "<leader>dl",
			hunks = "<leader>dh",
			pr_list = "<leader>dp",
		},
		-- レビュータブ内の左右両方のバッファに設定されるキー
		review = {
			next_file = "]f",
			prev_file = "[f",
			next_hunk = "]c",
			prev_hunk = "[c",
			toggle_viewed = "<leader>dv",
			toggle_mode = "<leader>dm",
			tree_focus = "<leader>de",
			pr_thread = "<leader>dc",
			pr_conversation = "<leader>dC",
			pr_comment = "<leader>da",
			pr_file_comment = "<leader>dA",
			pr_submit = "<leader>dS",
			pr_next_comment = "]r",
			pr_prev_comment = "[r",
		},
		-- base側（左）のバッファだけに設定されるキー。
		-- 作業ツリー側にqを置かないのはマクロ記録と衝突するため。
		base = {
			close = "q",
			send_to_claude = "<C-l>",
		},
		-- ファイルツリーの窓だけに設定されるキー（reviewのキーもここで使える）。
		tree = {
			tree_open = { "<CR>", "o" },
			tree_find = "/",
			toggle_viewed = "<Tab>",
			toggle_mode = "m",
			refresh = "R",
			close = "q",
		},
	},
	claude = {
		-- 送信後にClaudeのターミナルへフォーカスしてInsertモードに入る。
		focus_after_send = true,
		-- このパターンにバッファ名がマッチするターミナルをClaudeのウィンドウとみなす。
		terminal_pattern = "claude",
		-- 別タブで表示中のClaudeターミナルをレビュータブへ移し、終了時に元のタブへ戻す。
		follow_terminal = true,
	},
	-- 色を明示したい場合に指定する（nvim_set_hlの引数）。省略時はNormalの背景色から算出する。
	highlights = {},
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
	opts = opts or {}
	local merged = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts)
	if opts.keymaps == false then
		merged.keymaps = false
	elseif type(opts.keymaps) == "table" then
		-- 旧形式（keymaps.next_file 等）を先に正規化してからデフォルトと合わせる。
		local user = require("agent-review.keymaps").normalize(opts.keymaps)
		merged.keymaps = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults.keymaps), user)
	end
	-- 配列は番号ごとに混ざってしまうので、ユーザーが書いた配列はデフォルトを丸ごと置き換える。
	if type(opts.pr) == "table" then
		for _, key in ipairs({ "lists", "link_dirs" }) do
			if opts.pr[key] ~= nil then
				merged.pr[key] = vim.deepcopy(opts.pr[key])
			end
		end
	end
	M.options = merged
	return M.options
end

return M
