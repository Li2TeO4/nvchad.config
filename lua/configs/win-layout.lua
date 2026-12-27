-- 窗口布局辅助：
--   1) 文件树开合时固定在「代码阅读区左侧」：布局始终是 调试侧栏｜文件树｜代码
--   2) <A-r>：在光标窗口所在「行」（同 top 行、同高度的窗口）里循环切换比例
--        默认 → 1/2 → 2/3 → 默认（比例指占本行总宽度的比例）
--      不同高度的窗口（如左侧调试栏）不受影响
--   3) <A-S-r>：把所有窗口恢复到初始布局（各行第一次被 <A-r> 调整前的宽度）
--
-- 左侧调试侧栏（dap-ui layout 1）固定占窗口宽度的 1/3（见 configs/dap-ui.lua 的 size = 0.33），
-- 并用 winfixwidth 保证开合文件树 / 调整右侧比例时它不会被连带缩放。

local M = {}

local notify = vim.notify

-- 每行状态：key = 该行窗口 id 列表 的拼接串
--   { widths = { [winid] = 宽度 }, level = 0|1|2 }  level: 0=默认 1=1/2 2=2/3
local rows = {}

local LEVEL_RATIO = { [1] = 0.5, [2] = 2 / 3 }

--------------------------------------------------------------------------------
-- 行（同高窗口）识别
--------------------------------------------------------------------------------
local function row_wins(win)
  local pos = vim.api.nvim_win_get_position(win)
  local h = vim.api.nvim_win_get_height(win)
  local out = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative == "" then
      local p = vim.api.nvim_win_get_position(w)
      if p[1] == pos[1] and vim.api.nvim_win_get_height(w) == h then
        out[#out + 1] = w
      end
    end
  end
  table.sort(out)
  return out
end

-- 光标窗口所在「列」的所有窗口（同 x 范围、同宽度 → 同一列，堆叠窗口共享列宽）
local function column_wins(win)
  local pos = vim.api.nvim_win_get_position(win)
  local wd = vim.api.nvim_win_get_width(win)
  local out = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative == "" then
      local p = vim.api.nvim_win_get_position(w)
      if p[2] == pos[2] and vim.api.nvim_win_get_width(w) == wd then
        out[#out + 1] = w
      end
    end
  end
  table.sort(out)
  return out
end

-- 所有列（用于「光标在堆叠列里」时的比例调整）
local function all_columns()
  local map, order = {}, {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative == "" then
      local p = vim.api.nvim_win_get_position(w)
      local k = p[2] .. ":" .. vim.api.nvim_win_get_width(w)
      if not map[k] then
        map[k] = { wins = {} }
        order[#order + 1] = map[k]
      end
      table.insert(map[k].wins, w)
    end
  end
  return order
end

local function key_of(wins)
  return table.concat(wins, ",")
end

local function snapshot(wins)
  local w = {}
  for _, win in ipairs(wins) do
    w[win] = vim.api.nvim_win_get_width(win)
  end
  return w
end

local function own_row(wins)
  local alive = {}
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_is_valid(w) then
      alive[#alive + 1] = w
    end
  end
  return alive
end

--------------------------------------------------------------------------------
-- 应用宽度
--------------------------------------------------------------------------------
-- 把 wins 的宽度设为 targets（targets 之和 = 当前总宽）；最后一个窗口自动补齐
local function apply_widths(wins, targets, fix)
  local valid = own_row(wins)
  if #valid == 0 then
    return
  end
  for i = 1, #valid - 1 do
    local w = valid[i]
    local target = targets[w]
    if target then
      pcall(vim.api.nvim_win_set_width, w, target)
    end
  end
  local last = valid[#valid]
  if targets[last] then
    pcall(vim.api.nvim_win_set_width, last, targets[last])
  end
end

-- 按比例算目标宽度：光标窗口占 ratio*总宽，其它「单元」按现有宽度比例分剩余
-- units: { {wins={...}, width=n}, ... }（每个单元是一个可调宽度的整体：
--        行内是单个窗口；光标在堆叠列里时，一列 = 一个单元）
local function compute_targets(units, cursor_idx, ratio)
  local total = 0
  for _, u in ipairs(units) do
    total = total + u.width
  end
  if total <= 0 then
    return nil
  end

  local target = math.floor(total * ratio + 0.5)
  target = math.max(1, math.min(total - (#units - 1), target))

  local others_total = total - target
  local other_sum = 0
  for i, u in ipairs(units) do
    if i ~= cursor_idx then
      other_sum = other_sum + u.width
    end
  end

  local widths = {}
  local acc = 0
  local other_ids = {}
  for i, u in ipairs(units) do
    if i == cursor_idx then
      widths[i] = target
    else
      local share = other_sum > 0 and math.floor(others_total * u.width / other_sum) or 0
      share = math.max(1, share)
      widths[i] = share
      acc = acc + share
      other_ids[#other_ids + 1] = i
    end
  end
  if #other_ids > 0 then
    local last = other_ids[#other_ids]
    widths[last] = widths[last] + (others_total - acc)
  end
  return widths
end

-- 把 widths 应用到 units（每个单元取第一个窗口设宽度）
-- 注意：NvimTree 窗口自带 winfixwidth，会让 set_width 的重新分配跑偏，
-- 所以调整期间临时关掉这些窗口的 winfixwidth，调完再恢复。
local function apply_units(units, widths)
  local saved = {}
  for _, u in ipairs(units) do
    for _, w in ipairs(u.wins) do
      if vim.api.nvim_win_is_valid(w) then
        saved[#saved + 1] = { w = w, v = vim.wo[w].winfixwidth }
        vim.wo[w].winfixwidth = false
      end
    end
  end
  for i, u in ipairs(units) do
    local w = u.wins[1]
    if w and widths[i] and vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_win_set_width, w, widths[i])
    end
  end
  for _, sv in ipairs(saved) do
    if vim.api.nvim_win_is_valid(sv.w) then
      vim.wo[sv.w].winfixwidth = sv.v
    end
  end
end

--------------------------------------------------------------------------------
-- <A-r> / <A-S-r>
--------------------------------------------------------------------------------
function M.cycle()
  local win = vim.api.nvim_get_current_win()
  local wins = row_wins(win)

  local units, key
  if #wins > 1 then
    -- 同一行的同高度窗口：每个窗口一个单元
    units = {}
    for _, w in ipairs(wins) do
      units[#units + 1] = { wins = { w }, width = vim.api.nvim_win_get_width(w), cursor = w == win }
    end
    key = "row:" .. key_of(wins)
  else
    -- 只有自己：按「列」分组（堆叠列窗口共享列宽，如调试侧栏）
    local cols = all_columns()
    if #cols <= 1 then
      notify("该窗口所在行没有其它同高度窗口，无需调整", vim.log.levels.INFO)
      return
    end
    local cw = column_wins(win)
    units, key = {}, "col:" .. key_of(cw)
    for _, c in ipairs(cols) do
      local is_cursor = false
      for _, w in ipairs(c.wins) do
        if w == win then
          is_cursor = true
        end
      end
      units[#units + 1] = { wins = c.wins, width = vim.api.nvim_win_get_width(c.wins[1]), cursor = is_cursor }
    end
    -- 排序保证 key 稳定
    table.sort(units, function(a, b)
      return a.wins[1] < b.wins[1]
    end)
  end

  local cursor_idx = 1
  for i, u in ipairs(units) do
    if u.cursor then
      cursor_idx = i
    end
  end

  local st = rows[key]
  if not st then
    st = { widths = {}, level = 0 }
    for i, u in ipairs(units) do
      st.widths[i] = u.width
    end
    rows[key] = st
  end

  st.level = (st.level + 1) % 3

  if st.level == 0 then
    local widths = {}
    for i, u in ipairs(units) do
      widths[i] = st.widths[i] or u.width
    end
    apply_units(units, widths)
    notify("窗口比例：已恢复默认", vim.log.levels.INFO)
    return
  end

  local widths = compute_targets(units, cursor_idx, LEVEL_RATIO[st.level])
  if not widths then
    return
  end
  apply_units(units, widths)
  notify(("窗口比例：%s"):format(st.level == 1 and "1/2" or "2/3"), vim.log.levels.INFO)
end

function M.reset()
  local restored = 0
  for key, st in pairs(rows) do
    -- 从 key 还原窗口列表
    local wins = {}
    for _, id in ipairs(vim.split(key:gsub("^%a+:", ""), ",")) do
      local n = tonumber(id)
      if n and vim.api.nvim_win_is_valid(n) then
        wins[#wins + 1] = n
      end
    end
    if #wins > 0 then
      local units = {}
      local i = 0
      if key:sub(1, 4) == "row:" then
        for _, w in ipairs(wins) do
          i = i + 1
          units[i] = { wins = { w }, width = vim.api.nvim_win_get_width(w) }
        end
      else
        -- 列模式：用其中一个窗口的 x 范围拼出所有真实列
        local cols = all_columns()
        for _, c in ipairs(cols) do
          units[#units + 1] = { wins = c.wins, width = vim.api.nvim_win_get_width(c.wins[1]) }
        end
        if #units == #st.widths then
          -- 与记录一致才恢复
          apply_units(units, st.widths)
          restored = restored + 1
        end
        st.level = 0
        goto continue
      end
      local ok = true
      for j = 1, #units do
        if not st.widths[j] then
          ok = false
        end
      end
      if ok and #units == #st.widths then
        apply_units(units, st.widths)
        restored = restored + 1
      end
    end
    st.level = 0
    ::continue::
  end
  rows = {}
  if restored == 0 then
    notify("没有可恢复的窗口比例", vim.log.levels.INFO)
  else
    notify("已恢复全部窗口的初始宽度", vim.log.levels.INFO)
  end
end

--------------------------------------------------------------------------------
-- 文件树：固定在代码区左侧（调试侧栏｜文件树｜代码）
--------------------------------------------------------------------------------
local function dapui_left_open()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
    if ft:match "^dapui_" then
      local cfg = vim.api.nvim_win_get_config(w)
      if cfg.relative == "" and vim.api.nvim_win_get_position(w)[2] == 0 then
        return true
      end
    end
  end
  return false
end

function M.toggle_tree()
  local ok, api = pcall(require, "nvim-tree.api")
  if not ok then
    return
  end
  local opening = not api.tree.is_visible()
  if not opening then
    api.tree.toggle()
    return
  end

  local dapui_ok, dapui = pcall(require, "dapui")
  if dapui_ok and dapui_left_open() then
    -- 先关左侧栏 → 树开在最左 → 再把左侧栏开回来（topleft vsplit，于是回到最左）
    pcall(dapui.close, { layout = 1 })
    api.tree.toggle()
    pcall(dapui.open, { layout = 1 })
  else
    api.tree.toggle()
  end
end

function M.focus_tree()
  local ok, api = pcall(require, "nvim-tree.api")
  if not ok then
    return
  end
  if not api.tree.is_visible() then
    M.toggle_tree()
  end
  pcall(api.tree.focus)
end

--------------------------------------------------------------------------------
-- 调试侧栏窗口：winfixwidth + 1/3 比例
--------------------------------------------------------------------------------
local function setup_dapui_win(win)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
  if not ft:match "^dapui_" then
    return
  end
  -- 侧栏窗口固定宽度：开合文件树、调整右侧比例时不被连带缩放
  vim.wo[win].winfixwidth = true
end

local function is_dapui_win(win)
  if not vim.api.nvim_win_is_valid(win) then
    return false
  end
  return vim.bo[vim.api.nvim_win_get_buf(win)].filetype:match "^dapui_" ~= nil
end

-- dap-ui 的左侧布局窗口（col == 0 且是 dapui_ 窗口）
local function left_sidebar_wins()
  local out = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if is_dapui_win(w) then
      local cfg = vim.api.nvim_win_get_config(w)
      if cfg.relative == "" and vim.api.nvim_win_get_position(w)[2] == 0 then
        out[#out + 1] = w
      end
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- setup
--------------------------------------------------------------------------------
function M.setup()
  if M.did_setup then
    return
  end
  M.did_setup = true

  -- <A-r> / <A-S-r>
  vim.keymap.set("n", "<A-r>", M.cycle, { desc = "窗口比例：默认 → 1/2 → 2/3 循环（仅同高度窗口）" })
  vim.keymap.set("n", "<A-S-r>", M.reset, { desc = "恢复所有窗口的初始宽度" })

  -- 文件树键位（覆盖 NvChad 默认）
  vim.keymap.set("n", "<C-n>", M.toggle_tree, { desc = "文件树开关（固定在代码区左侧）" })
  vim.keymap.set("n", "<leader>e", M.focus_tree, { desc = "聚焦文件树（固定在代码区左侧）" })

  -- 调试侧栏窗口出现时固定宽度
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter", "FileType" }, {
    group = vim.api.nvim_create_augroup("WinLayoutDapui", { clear = true }),
    callback = function(args)
      local win = vim.api.nvim_get_current_win()
      if args.event == "FileType" then
        setup_dapui_win(win)
      else
        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          if is_dapui_win(w) then
            setup_dapui_win(w)
          end
        end
      end
    end,
  })

  -- 窗口尺寸变化时把左侧栏宽度重新对齐到 1/3
  vim.api.nvim_create_autocmd("VimResized", {
    group = vim.api.nvim_create_augroup("WinLayoutResize", { clear = true }),
    callback = function()
      local cols = vim.opt.columns:get()
      local target = math.floor(cols / 3)
      for _, w in ipairs(left_sidebar_wins()) do
        if vim.wo[w].winfixwidth then
          local ok = pcall(vim.api.nvim_win_set_width, w, target)
          if not ok then
            pcall(vim.api.nvim_win_set_width, w, math.max(1, target))
          end
        end
      end
    end,
  })
end

return M
