require("nvchad.configs.lspconfig").defaults()

-- 诊断渲染：行尾放得下就照旧 inline，放不下就在代码行下方换行显示（不会被行宽裁掉）
require("configs.diagnostics").setup()

-- 使用 Neovim 0.11+ 的 vim.lsp.enable 启动 LSP 服务器。
--
-- ⚠ 这里的名字必须是「lspconfig 的服务器名」，不是 Mason 的包名，写错不会报错，
--   但服务器永远不会启动（vim.lsp.enable 对未知名字静默忽略）。对照表：
--     Markdown → marksman；harper_ls（不是 harper-ls）
--     Bash/Sh  → bashls（Mason 包名是 bash-language-server）
--     Lua      → lua_ls（NvChad 默认已启用，无需在此重复）
--   服务器本体由 Mason 安装，见 plugins/init.lua 的 ensure_installed 列表
--   （那份列表由 configs/mason.lua 在启动后补齐缺失项）。
-- ⚠ 顺序很重要：vim.lsp.enable() 会立刻为当前已打开的 buffer 启动服务器。
--   所以所有 vim.lsp.config(server, ...) 必须写在 enable 之前，
--   否则 cmd/settings 等不会应用到本次启动的服务器（要等下次打开文件才生效）。
--
-- 调整服务器选项见 :h vim.lsp.config

-- clangd 默认把每条 RPC 都打到 stderr，而 Neovim 会把服务器 stderr 记进 lsp.log，
-- 结果日志能涨到几十 MB（实测 59MB），浪费磁盘。把 clangd 日志级别降到 error。
vim.lsp.config("clangd", {
	cmd = { "clangd", "--log=error" },
})

-- harper-ls 要求 settings 是 JSON 对象；不配置时 Neovim 会把空 Lua 表编成 []，
-- 它会在每次编辑时往 stderr 报 "Settings must be an object."（不影响 clangd 等其它 LSP）。
-- 显式传一个空的 JSON 对象把这个报错消掉；以后要加 harper 配置，就在这个表里加键。
vim.lsp.config("harper_ls", {
	settings = { ["harper-ls"] = vim.empty_dict() },
})

vim.lsp.enable({
	"html",
	"clangd",
	"pyright",
	"marksman", -- Markdown
	"harper_ls", -- Markdown 语法/文风检查（注意是下划线）
	"bashls", -- Bash / Sh（配合 shellcheck 出诊断）
})
