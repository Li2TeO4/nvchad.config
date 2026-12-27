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

-- 单元签名：一行/一列里的窗口 filetype（窗口重建后不变，用它当 key 更稳）
local function sig_of(w)
  if not vim.api.nvim_win_is_valid(w) then return "?" end
  return vim.bo[vim.api.nvim_win_get_buf(w)].filetype
end

-- 根据「模式 + 各单元签名」在当前布局里找回对应单元（窗口可能被重建过）
local function resolve_units(mode, sigs)
  local wins = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      wins[#wins + 1] = w
    end
  end
  local out = {}
  if mode == "row" then
    local top1, h1
    for _, s in ipairs(sigs) do
      local found
      for _, w in ipairs(wins) do
        if sig_of(w) == s then
          local p = vim.api.nvim_win_get_position(w)
          local h = vim.api.nvim_win_get_height(w)
          if top1 == nil then
            top1, h1 = p[1], h
          end
          if p[1] == top1 and h == h1 then
            found = w
            break
          end
        end
      end
      if not found then return nil end
      out[#out + 1] = { wins = { found }, width = vim.api.nvim_win_get_width(found) }
    end
    return out
  elseif mode == "col" then
    local cols = top_columns()
    for _, s in ipairs(sigs) do
      local found
      for _, c in ipairs(cols) do
        if sig_of(c.wins[1]) == s then
          found = c
          break
        end
      end
      if not found then return nil end
      out[#out + 1] = { wins = found.wins, width = vim.api.nvim_win_get_width(found.wins[1]) }
    end
    return out
  end
  return nil
end

-- 把某个状态按当前 level 应用到（可能是重建后的）新窗口上
local function apply_level(st, units)
  if not units then return false end
  local widths = {}
  if st.level == 0 then
    for i, u in ipairs(units) do
      widths[i] = st.widths[i] or u.width
    end
  else
    -- compute_targets 需要 cursor 单元下标；重建后按 widths 快照中最宽的那个当它不合适，
    -- 这里直接用快照里上次的 cursor_idx
    widths = compute_targets(units, st.cursor_idx or 1, LEVEL_RATIO[st.level]) or {}
  end
  if #widths == #units then
    apply_units(units, widths)
    return true
  end
  return false
end

-- 窗口布局发生变化（文件树开合、调试启停、新开窗口）后，把已有的比例状态重新应用到新窗口
function M.reapply()
  for _, st in pairs(rows) do
    if st.level and st.level ~= 0 then
      local units = resolve_units(st.mode, st.sigs)
      if units then
        apply_level(st, units)
      end
    end
  end
end

function M.cycle()
  local win = vim.api.nvim_get_current_win()
  local wins = row_wins(win)

  local units, mode, sigs
  if #wins > 1 then
    -- 同一行的同高度窗口：每个窗口一个单元
    units, mode, sigs = {}, "row", {}
    for _, w in ipairs(wins) do
      units[#units + 1] = { wins = { w }, width = vim.api.nvim_win_get_width(w), cursor = w == win }
      sigs[#sigs + 1] = sig_of(w)
    end
  else
    -- 只有自己：按「列」分组（堆叠列窗口共享列宽，如调试侧栏）
    local cols = top_columns()
    if #cols <= 1 then
      notify("该窗口所在行没有其它同高度窗口，无需调整", vim.log.levels.INFO)
      return
    end
    local cur_col = vim.api.nvim_win_get_position(win)[2]
    units, mode, sigs = {}, "col", {}
    for _, c in ipairs(cols) do
      local is_cursor = false
      for _, w in ipairs(c.wins) do
        if vim.api.nvim_win_get_position(w)[2] == cur_col then
          is_cursor = true
        end
      end
      units[#units + 1] = { wins = c.wins, width = vim.api.nvim_win_get_width(c.wins[1]), cursor = is_cursor }
    end
    table.sort(units, function(a, b)
      return a.wins[1] < b.wins[1]
    end)
    sigs = {}
    for _, u in ipairs(units) do
      sigs[#sigs + 1] = sig_of(u.wins[1])
    end
  end

  lock_tree_if_in(units)

  local cursor_idx = 1
  for i, u in ipairs(units) do
    if u.cursor then
      cursor_idx = i
    end
  end

  local key = mode .. "|" .. table.concat(sigs, "|")
  local st = rows[key]
  if not st then
    st = { mode = mode, sigs = sigs, widths = {}, level = 0, cursor_idx = cursor_idx }
    for i, u in ipairs(units) do
      st.widths[i] = u.width
    end
    rows[key] = st
  end
  st.cursor_idx = cursor_idx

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

-- <A-S-r>：重建式彻底重置
-- 不依赖保存的快照：关掉文件树/调试侧栏再按默认参数重新打开，剩下的窗口用 wincmd =
function M.reset()
  rows = {}
  local api_ok, api = pcall(require, "nvim-tree.api")
  local tree_was_open = api_ok and api.tree.is_visible()
  local has_dapui = false
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(w)].filetype:match "^dap" then
      has_dapui = true
      break
    end
  end

  if api_ok and tree_was_open then
    api.tree.close()
  end
  if has_dapui then
    local dapui_ok, dapui = pcall(require, "dapui")
    if dapui_ok then
      pcall(dapui.close)
      pcall(dapui.open, { reset = true })
    end
  end
  if has_dapui then
    local cols = vim.opt.columns:get()
    local target = math.floor(cols * 0.33) -- 与 dap-ui 的 size=0.33 一致
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
      if ft:match "^dapui_" and vim.api.nvim_win_get_config(w).relative == ""
        and vim.api.nvim_win_get_position(w)[2] == 0 then
        pcall(vim.api.nvim_win_set_width, w, target)
      end
    end
  end
  if api_ok and tree_was_open then
    vim.schedule(function()
      M.toggle_tree()
      vim.cmd("wincmd =")
    end)
  else
    vim.cmd("wincmd =")
  end
  notify("已重置所有窗口布局", vim.log.levels.INFO)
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

  -- 窗口增减（开合文件树、启停调试）后把已设置的比例重新应用回去
  local reapply_timer = nil
  vim.api.nvim_create_autocmd("WinNew", {
    group = vim.api.nvim_create_augroup("WinLayoutReapply", { clear = true }),
    callback = function()
      if reapply_timer then
        reapply_timer:stop()
      end
      reapply_timer = vim.uv.new_timer()
      reapply_timer:start(80, 0, vim.schedule_wrap(function()
        pcall(M.reapply)
      end))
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
