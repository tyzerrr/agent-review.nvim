local api = vim.api

local M = {}

---win のスクロールに他の diff 窓を揃える。
---:syncbind は setpcmark() で jumplist に現在位置を積み（<C-o> の途中で使うと戻れなくなる）、
---カーソルが動くと <C-o> を先行入力に入れる。'diffopt' を設定し直すと Neovim は
---check_scrollbind(0, 0) で diff_set_topline による位置合わせだけを行うので、それを使う。
---@param win integer
function M.align(win)
	if not (api.nvim_win_is_valid(win) and vim.wo[win].diff) then
		return
	end
	api.nvim_win_call(win, function()
		vim.cmd("noautocmd let &diffopt = &diffopt")
	end)
end

return M
