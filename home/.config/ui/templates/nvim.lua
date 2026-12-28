-- Desktop theme for Neovim, synced by apply-ui and live-reloaded on SIGUSR1.
local theme = "@theme_name@"
local c = {
	bg_main = "@bg_main@",
	bg_card = "@bg_card@",
	bg_hover = "@bg_hover@",
	bg_deep = "@bg_deep@",
	border = "@border@",
	selection = "@selection@",
	diff_add_bg = "@diff_add_bg@",
	diff_del_bg = "@diff_del_bg@",
	diff_chg_bg = "@diff_chg_bg@",
	diff_txt_bg = "@diff_txt_bg@",
	accent = "@accent_blue@",
	accent2 = "@accent_purple@",
	green = "@accent_green@",
	teal = "@teal@",
	pink = "@pink@",
	orange = "@orange@",
	warning = "@warning@",
	critical = "@critical@",
	text = "@text_main@",
	dim = "@text_dim@",
	muted = "@text_muted@",
}

local native = {
	github = "github_dark_default",
	catppuccin = "catppuccin-mocha",
	["tokyo-night"] = "tokyonight-night",
	gruvbox = "gruvbox",
	everforest = "everforest",
	kanagawa = "kanagawa",
	nord = "nord",
}

local function apply_palette()
	vim.cmd("highlight clear")
	if vim.fn.exists("syntax_on") == 1 then
		vim.cmd("syntax reset")
	end
	vim.o.termguicolors = true
	vim.o.background = "dark"
	vim.g.colors_name = "desktop-" .. theme

	-- Editor UI, syntax, Treesitter, LSP, Git/diffs, and plugin highlights grouped by shared spec
	-- (Ghostty's background-opacity-cells handles glass uniformly).
	for _, entry in ipairs({
		{ { "Normal", "NormalNC" }, { fg = c.text, bg = c.bg_main } },
		{
			{
				"NormalSB", "NormalFloat", "SnacksPicker", "SnacksPickerList", "SnacksPickerInput",
				"NeoTreeNormal", "NeoTreeNormalNC", "TelescopeNormal",
			},
			{ fg = c.text, bg = c.bg_deep },
		},
		{ { "FloatBorder", "SnacksPickerBorder", "SnacksPickerInputBorder", "TelescopeBorder" }, { fg = c.border, bg = c.bg_deep } },
		{ { "FloatTitle" }, { fg = c.accent, bg = c.bg_deep, bold = true } },
		{ { "CursorLine", "CursorColumn", "ColorColumn", "PmenuSbar" }, { bg = c.bg_card } },
		{ { "CursorLineNr", "Directory", "Title", "@markup.heading", "SnacksDashboardHeader" }, { fg = c.accent, bold = true } },
		{ { "LineNr", "NonText", "Whitespace", "SpecialKey", "Conceal" }, { fg = c.muted } },
		{ { "SignColumn", "EndOfBuffer", "FoldColumn" }, { fg = c.muted, bg = c.bg_main } },
		{ { "Visual" }, { bg = c.selection } },
		{ { "Search" }, { fg = c.bg_main, bg = c.warning } },
		{ { "IncSearch", "CurSearch" }, { fg = c.bg_main, bg = c.accent, bold = true } },
		{ { "MatchParen" }, { fg = c.orange, bg = c.bg_hover, bold = true } },
		{ { "Pmenu", "StatusLine" }, { fg = c.text, bg = c.bg_card } },
		{ { "PmenuSel" }, { fg = c.accent, bg = c.bg_hover, bold = true } },
		{ { "PmenuThumb" }, { bg = c.border } },
		{ { "StatusLineNC" }, { fg = c.muted, bg = c.bg_deep } },
		{ { "TabLine" }, { fg = c.dim, bg = c.bg_deep } },
		{ { "TabLineSel" }, { fg = c.accent, bg = c.bg_card, bold = true } },
		{ { "TabLineFill" }, { bg = c.bg_deep } },
		{ { "WinSeparator", "VertSplit" }, { fg = c.border } },
		{ { "Folded" }, { fg = c.dim, bg = c.bg_card } },
		{ { "ModeMsg" }, { fg = c.dim, bold = true } },
		{ { "ErrorMsg" }, { fg = c.critical, bold = true } },
		{ { "WarningMsg" }, { fg = c.warning, bold = true } },
		{ { "Comment", "LspInlayHint" }, { fg = c.muted, italic = true } },
		{ { "@comment" }, { link = "Comment" } },
		{ { "Question", "MoreMsg", "String", "Character", "@string", "@markup.raw", "@diff.plus", "Added", "GitSignsAdd" }, { fg = c.green } },
		{
			{ "Constant", "Number", "Boolean", "Float", "SpecialChar", "@string.escape", "@number", "@boolean", "@constant", "@constant.builtin" },
			{ fg = c.orange },
		},
		{ { "Identifier", "@variable", "SnacksDashboardDesc", "WhichKeyDesc" }, { fg = c.text } },
		{ { "Function", "Tag", "@function", "@function.method", "WhichKey", "NeoTreeDirectoryName", "NeoTreeDirectoryIcon" }, { fg = c.accent } },
		{
			{
				"Statement", "Conditional", "Repeat", "Label", "Keyword", "Include", "StorageClass",
				"@keyword", "@keyword.return", "@keyword.function", "@keyword.operator", "@tag", "WhichKeyGroup",
			},
			{ fg = c.pink },
		},
		{ { "Operator", "Special", "@function.builtin", "@variable.member", "@property", "@string.special", "@operator", "DiagnosticInfo" }, { fg = c.teal } },
		{ { "Exception", "Error", "@variable.builtin", "@diff.minus", "DiagnosticError", "Removed", "GitSignsDelete" }, { fg = c.critical } },
		{ { "PreProc", "Define", "Macro", "DiagnosticHint", "SnacksDashboardIcon" }, { fg = c.accent2 } },
		{
			{ "Type", "Structure", "Typedef", "@type", "@type.builtin", "@constructor", "@tag.attribute", "@diff.delta", "DiagnosticWarn", "Changed", "GitSignsChange" },
			{ fg = c.warning },
		},
		{ { "Delimiter", "@variable.parameter", "@punctuation.delimiter", "@punctuation.bracket", "@tag.delimiter", "SnacksDashboardFooter" }, { fg = c.dim } },
		{ { "Underlined", "@markup.link" }, { fg = c.teal, underline = true } },
		{ { "Todo" }, { fg = c.bg_main, bg = c.warning, bold = true } },
		{ { "@markup.strong" }, { bold = true } },
		{ { "@markup.italic" }, { italic = true } },
		{ { "DiagnosticUnderlineError" }, { sp = c.critical, undercurl = true } },
		{ { "DiagnosticUnderlineWarn" }, { sp = c.warning, undercurl = true } },
		{ { "DiagnosticUnderlineInfo" }, { sp = c.teal, undercurl = true } },
		{ { "DiagnosticUnderlineHint" }, { sp = c.accent2, undercurl = true } },
		{ { "LspReferenceText", "LspReferenceRead", "LspReferenceWrite" }, { bg = c.bg_hover } },
		-- Git & diffs (tinted backgrounds only so syntax highlighting stays intact)
		{ { "DiffAdd" }, { bg = c.diff_add_bg } },
		{ { "DiffChange" }, { bg = c.diff_chg_bg } },
		{ { "DiffDelete" }, { bg = c.diff_del_bg } },
		{ { "DiffText" }, { bg = c.diff_txt_bg } },
		{ { "SnacksDashboardKey" }, { fg = c.orange, bold = true } },
		{ { "NeoTreeEndOfBuffer" }, { fg = c.bg_deep, bg = c.bg_deep } },
	}) do
		for _, group in ipairs(entry[1]) do
			vim.api.nvim_set_hl(0, group, entry[2])
		end
	end

	-- Terminal ANSI palette
	local term = {
		c.muted, c.critical, c.green, c.warning, c.accent, c.accent2, c.teal, c.dim,
		c.dim, c.critical, c.green, c.warning, c.accent, c.accent2, c.teal, c.text,
	}
	for i, hex in ipairs(term) do
		vim.g["terminal_color_" .. (i - 1)] = hex
	end

	vim.api.nvim_exec_autocmds("ColorScheme", { modeline = false })
end

local cs = native[theme]
if not (cs and (vim.g.colors_name == cs or pcall(vim.cmd.colorscheme, cs))) then
	apply_palette()
end

-- Live reload when apply-ui switches themes.
local aug = vim.api.nvim_create_augroup("DesktopUiTheme", { clear = true })
vim.api.nvim_create_autocmd("Signal", {
	group = aug,
	pattern = "SIGUSR1",
	callback = function()
		vim.schedule(function()
			local path = vim.fn.stdpath("config") .. "/after/plugin/ui.lua"
			if vim.uv.fs_stat(path) then
				pcall(dofile, path)
			end
		end)
	end,
})
