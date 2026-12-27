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

-- 顶部那一行（最小 row）的窗口，按 x 分组 = 各列
-- （只取顶行，避免把底部 REPL/console 的窗口也当成独立列算进总和）
local function top_columns()
  local top_row = math.huge
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      top_row = math.min(top_row, vim.api.nvim_win_get_position(w)[1])
    end
  end
  local map, order = {}, {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      local p = vim.api.nvim_win_get_position(w)
      if p[1] == top_row then
        local k = p[2]
        if not map[k] then
          map[k] = { wins = {} }
          order[#order + 1] = map[k]
        end
        table.insert(map[k].wins, w)
      end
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
-- 一旦用户用 <A-r> 调过含文件树的窗口比例，就长期禁止 nvim-tree 的自动 grow
-- （否则它会在切换 buffer 时按内容/初始宽度把宽度改回去，包括 <A-S-r> 复位之后）
local tree_locked = false

local function tree_width_locked()
  return tree_locked
end

local function lock_tree_if_in(units)
  for _, u in ipairs(units) do
    for _, w in ipairs(u.wins) do
      if vim.api.nvim_win_is_valid(w)
        and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "NvimTree" then
        tree_locked = true
        return
      end
    end
  end
end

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
    local cols = top_columns()
    if #cols <= 1 then
      notify("该窗口所在行没有其它同高度窗口，无需调整", vim.log.levels.INFO)
      return
    end
    local cur_col = vim.api.nvim_win_get_position(win)[2]
    local cw = column_wins(win)
    units, key = {}, "col:" .. key_of(cw)
    for _, c in ipairs(cols) do
      local is_cursor = false
      for _, w in ipairs(c.wins) do
        if vim.api.nvim_win_get_position(w)[2] == cur_col then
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

  lock_tree_if_in(units)

  local cursor_idx = 1
  for i, u in ipairs(units) do
    if u.cursor then
      cursor_idx = i
    end
  end

  local st = rows[key]
  if not st then
    st = { widths = {}, level = 0, wins = {}, units = {} }
    for i, u in ipairs(units) do
      st.widths[i] = u.width
      st.units[i] = u.wins
      for _, w in ipairs(u.wins) do
        st.wins[#st.wins + 1] = w
      end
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
  for _, st in pairs(rows) do
    local units = {}
    for i, uwins in ipairs(st.units or {}) do
      local alive = {}
      for _, w in ipairs(uwins) do
        if vim.api.nvim_win_is_valid(w) then
          alive[#alive + 1] = w
        end
      end
      if #alive > 0 then
        units[#units + 1] = { wins = alive, width = vim.api.nvim_win_get_width(alive[1]) }
      end
    end
    if #units == #st.widths and #units > 0 then
      local widths = {}
      for i = 1, #units do
        widths[i] = st.widths[i] or units[i].width
      end
      apply_units(units, widths)
      restored = restored + 1
    end
    st.level = 0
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
local function is_dapui_win(win)
  if not vim.api.nvim_win_is_valid(win) then
    return false
  end
  return vim.bo[vim.api.nvim_win_get_buf(win)].filetype:match "^dapui_" ~= nil
end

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

-- 调试侧栏右侧的「代码窗口」：右侧区域里最上面的非 dapui / 非文件树窗口
local function code_window()
  local best, best_row = nil, math.huge
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative == "" and not is_dapui_win(w) then
      local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
      if ft ~= "NvimTree" then
        local row = vim.api.nvim_win_get_position(w)[1]
        if row < best_row then
          best, best_row = w, row
        end
      end
    end
  end
  return best
end

-- nvim-tree 打开后默认 wincmd H 挪到最左（于是插到调试侧栏左边，把侧栏挤右）。
-- 调试侧栏开着时我们让它保持 :vsp 的原始位置（= 代码区左边、侧栏右侧），只做 resize。
-- 用户用 <A-r> 调过比例的行，不要让 nvim-tree 的「按内容自动 grow」把宽度改回去
-- （update_focused_file 在切到别的 buffer 时会触发 find-file → draw → grow → resize）
local grow_patched = false
local function patch_grow()
  if grow_patched then
    return
  end
  local ok, view = pcall(require, "nvim-tree.view")
  if not ok or type(view.grow_from_content) ~= "function" then
    return
  end
  grow_patched = true
  local orig = view.grow_from_content
  view.grow_from_content = function(...)
    if tree_width_locked() then
      return
    end
    return orig(...)
  end
end

local reposition_patched = false
local function patch_reposition()
  if reposition_patched then
    return
  end
  local ok, view = pcall(require, "nvim-tree.view")
  if not ok or type(view.reposition_window) ~= "function" then
    return
  end
  reposition_patched = true
  local orig = view.reposition_window
  view.reposition_window = function(...)
    if dapui_left_open() then
      if view.resize then
        pcall(view.resize)
      end
      return
    end
    return orig(...)
  end
end

function M.toggle_tree()
  local ok, api = pcall(require, "nvim-tree.api")
  if not ok then
    return
  end
  if api.tree.is_visible() then
    api.tree.toggle()
    return
  end

  patch_grow()
  if dapui_left_open() then
    patch_reposition()
    -- 光标在侧栏/底部面板里时先移到代码窗口，这样 vsplit 的位置才是「代码区左侧」
    local win = vim.api.nvim_get_current_win()
    if is_dapui_win(win) then
      local code = code_window()
      if code then
        vim.api.nvim_set_current_win(code)
      end
    end
    -- 新窗口放到当前窗口左边（splitright=false）
    local splitright = vim.opt.splitright:get()
    vim.opt.splitright = false
    local ok_toggle, err = pcall(api.tree.toggle)
    vim.opt.splitright = splitright
    if not ok_toggle then
      notify("打开文件树失败：" .. tostring(err), vim.log.levels.WARN)
    end
    return
  end

  api.tree.toggle()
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
