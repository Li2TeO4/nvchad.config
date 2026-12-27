require "nvchad.autocmds"

-- 在所有插件 setup() 完成后，重新应用 hl_add 高亮
-- 这样可以防止被插件的 setup() 覆盖
vim.api.nvim_create_autocmd("User", {
  pattern = "LazyDone",
  once = true,
  callback = function()
    -- 重新编译并加载所有 base46 高亮（包含 hl_add）
    require("base46").load_all_highlights()
    -- tabufline 背景透明（那条顶部栏不要黑底）：
    -- base46 的 tbline 编译缓存可能没跟上 hl_override，这里直接按「保留 fg、去掉 bg」强制。
    for _, name in ipairs({
      "Tabline",
      "TbFill",
      "TbBufOn",
      "TbBufOff",
      "TbBufOnModified",
      "TbBufOffModified",
      "TbBufOnClose",
      "TbBufOffClose",
    }) do
      local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
      if next(hl) ~= nil then
        hl.bg = nil
        vim.api.nvim_set_hl(0, name, hl)
      end
    end
  end,
})

-- nvdash 启动仪表盘会通过 winopts 把窗口的 number/relativenumber 关掉，
-- 从仪表盘打开普通文件后该窗口设置仍会保留，导致行号消失。
-- 这里在普通文件的 filetype 建立时恢复行号显示。
vim.api.nvim_create_autocmd("FileType", {
  callback = function(ev)
    if ev.match ~= "nvdash" and vim.bo.buftype == "" then
      vim.wo.number = true
      vim.wo.relativenumber = true
    end
  end,
})

-- 启动完成后在后台补齐 Mason 缺失的工具（mason.nvim 不支持 ensure_installed，见 configs/mason.lua）
vim.api.nvim_create_autocmd("User", {
  pattern = "VeryLazy",
  once = true,
  callback = function()
    require("configs.mason").ensure_installed()
  end,
})

-- 预加载 which-key：它平时靠按键懒加载，第一次按 ' 时来不及接管，标记列表提示要按第二次才出现。
-- 提前加载好，第一次按 ' / ` 就能看到提示（启动开销很小）。
vim.api.nvim_create_autocmd("User", {
  pattern = "VeryLazy",
  once = true,
  callback = function()
    pcall(function()
      require("lazy").load({ plugins = { "which-key.nvim" } })
    end)
  end,
})
