--[[--
VTermView 触摸手势: 方向手势开关与连发状态机、⇕ 翻页层、触摸鼠标(SGR)翻译。
]]--
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local common = require("vterm_common")

local SEQ_UP, SEQ_DOWN = common.SEQ_UP, common.SEQ_DOWN
local SEQ_LEFT, SEQ_RIGHT = common.SEQ_LEFT, common.SEQ_RIGHT
local SEQ_PGUP, SEQ_PGDN = common.SEQ_PGUP, common.SEQ_PGDN
local SEQ_HOME, SEQ_END = common.SEQ_HOME, common.SEQ_END

-- 罗盘制方向→方向键(真机 ges.log 实证全是 south/north/east/west), 对角取主轴
-- 垂直轴优先(终端 ↑/↓ 最常用); 列表顺序即优先级, 收敛成文件局部免每次分配表。
local ARROW_MAP = {
    north = SEQ_UP, south = SEQ_DOWN, east = SEQ_RIGHT, west = SEQ_LEFT,
    up = SEQ_UP, down = SEQ_DOWN, right = SEQ_RIGHT, left = SEQ_LEFT,
}
local ARROW_AXES = { "north", "south", "east", "west", "up", "down", "right", "left" }

local M = {}

function M.install(VTermView)
-- ==================== 触摸鼠标(SGR 序列翻译) ====================
-- 应用(vim mouse=a 等)开启 DECSET 鼠标上报后(pty.lua 跟踪), 触摸手势
-- 翻译成 SGR 鼠标序列: tap=点击(移动光标), 拖动=按住移动, 上下滑=滚轮。
-- ⚠️⇆ 开启时滑动让位普通键(方向/PgUp/PgDn/Shift+翻页), 鼠标只保留 tap
-- 点击——滑动被鼠标滚轮/拖动抢占是冲突, 用户定稿 2026-11-08。

-- Ctrl 挂起状态读写: 经插件单例(_vt_plugin)存取——view 实例会随 dialog 重建
-- 分叉(真机实证), 状态存 view 会被写进旧实例导致 Ctrl+触摸→右键失效。
-- 无插件引用时(测试桩)退回 view 自身字段。
function VTermView:_ctrlPending()
    if self._vt_plugin then return self._vt_plugin._vt_ctrl_pending end
    return self._vt_ctrl_pending
end

function VTermView:_setCtrlPending(v)
    if self._vt_plugin then self._vt_plugin._vt_ctrl_pending = v and true or false end
    self._vt_ctrl_pending = v and true or false
end

function VTermView:_mouseActive()
    return self.pty and (self.pty.mouse_click or self.pty.mouse_drag) and true or false
end


-- 屏幕坐标 → 1-based 网格单元格(SGR 鼠标坐标)
function VTermView:_mouseCell(pos)
    local off = self._inner_off
    local col = math.floor((pos.x - self.dimen.x - off) / self.cell_w) + 1
    local row = math.floor((pos.y - self.dimen.y - off) / self.cell_h) + 1
    col = math.max(1, math.min(self.cols, col))
    row = math.max(1, math.min(self.rows, row))
    return { col = col, row = row }
end

-- 同一格子按下+释放(单击): tap 左键 / "右键"按钮都用这个形状。
function VTermView:_mouseClick(btn, cell)
    self:_mouseSend(btn, true, cell)
    self:_mouseSend(btn, false, cell)
end

-- 拖动/长按结束: 释放按下的键并清空按住态(两处 release 处理器逐字相同)。
-- 返回是否确实释放了一个按住态(调用方据此决定是否吞掉事件)。
function VTermView:_mouseRelease()
    if not (self:_mouseActive() and self._vt_mouse_down) then return false end
    local btn = self._vt_mouse_btn or 0
    self:_mouseSend(btn, false, self._vt_mouse_down)
    self._vt_mouse_down = nil
    self._vt_mouse_btn = nil
    return true
end

function VTermView:_mouseSend(btn, pressed, cell)
    if not cell then return end
    if self.pty and self.pty.mouse_sgr then
        -- SGR 格式(应用开了 ?1006)
        self:sendBytes(string.format("\27[<%d;%d;%d%s", btn, cell.col, cell.row, pressed and "M" or "m"))
    else
        -- X10 兜底(远端旧 vim 只开 ?1000/?1002): ESC[M 前缀 + 单字节编码,
        -- 坐标 +32 偏移, 释放=btn+3; 网格远小于 223, 不会撞 255 哨兵
        self:sendBytes(string.format("\27[M%c%c%c",
            btn + (pressed and 32 or 35), cell.col + 32, cell.row + 32))
    end
end

-- 防止点击终端画布时原生 InputText 移动单行光标;
-- 收起状态(⌨ 把按钮栏+软键盘全收)下 tap 网格 = 唤回(重建路径, 走 main 注入的回调),
-- 唤回前先滚回实时帧(翻看态下打字, shell 回显会被历史帧遮住)。
-- 鼠标模式: tap = 抬起(按下由 touch 发) → vim 收到完整点击(移动光标/选词)。
function VTermView:onTapTextBox(arg, ges)
    if self._vt_collapsed and self._vt_toggle_cb then
        self:_ensureLive()
        self._vt_toggle_cb()
        return true
    end
    -- 鼠标模式点击: touch 事件 pos=nil(真机 ges.log 实证) → _vt_mouse_down
    -- 不会经 onVTermTouch 建立, tap 自带完整坐标 → 在 tap 处直接按下+释放
    if self:_mouseActive() and ges.pos and not self._vt_collapsed then
        local r = self:_gridRegion()
        if r:contains(ges.pos) then
            self:_ensureLive()
            local cell = self:_mouseCell(ges.pos)
            -- 记录最近触摸格子: 功能键区"右键"按钮在此处发右键单击(用户定稿 2026-11-09)
            self._vt_last_cell = cell
            self:_mouseClick(0, cell)
            self._vt_mouse_down = nil
            return true
        end
    end
    return true
end

-- 功能键区"右键"按钮: 在最近触摸格子处发单次右键(按下+释放)。无触摸记录时
-- 退回网格中心(用户定稿 2026-11-09: 彻底废弃 Ctrl/Shift+触摸右键, 改按钮触发)。
function VTermView:sendRightClick()
    if not self:_mouseActive() or self._vt_collapsed then return false end
    self:_ensureLive()
    local cell = self._vt_last_cell
    if not cell then
        cell = { col = math.ceil(self.cols / 2), row = math.ceil(self.rows / 2) }
    end
    self:_mouseClick(2, cell)
    return true
end

-- 长按终端区:
-- 1. 触摸鼠标使能 + Ctrl 挂起 + 在屏幕网格上长按: 定义为按下鼠标右键 (btn = 2)。
--    保持按住状态 (_vt_mouse_down, _vt_mouse_btn = 2), 支持随手指移动拖拽选区 (btn = 34),
--    手指抬起时释放 (btn = 2)。
-- 2. 其余场景: 彻底禁用 InputText 的剪贴板面板(复制/粘贴/全选), 吞掉 hold + 置 _hold_handled
--    避免模态弹窗打断终端手势。
function VTermView:onHoldTextBox(arg, ges)
    return self:holdTextBox(arg, ges)
end

function VTermView:holdTextBox(arg, ges)
    -- 长按终端区: 吞掉 hold(不弹 InputText 剪贴板面板), 置 _hold_handled 让
    -- 随后的 hold_release 一并消费。右键已改由功能键区"右键"按钮触发
    -- (sendRightClick, 用户定稿 2026-11-09: 彻底废弃 Ctrl+触摸右键)。
    self._hold_handled = true
    return true
end

function VTermView:onHoldReleaseTextBox(arg, ges)
    self:_mouseRelease()
    return true
end

-- ==================== 方向手势开关 ====================

-- 开启后: 网格内左/右/上/下滑 = 方向键; 滑完按住不放 = 连续重复
function VTermView:setArrowGestures(enable)
    self._vt_arrows = enable and true or false
    if not self.ges_events then self.ges_events = {} end
    -- ⚠️ 内置 GestureRange 只按终点 pos 判定: 向上滑终点滑出网格顶部(标题区)、
    -- 向下滑终点落进输入框/软键盘 → 手势全丢, ↑/↓ 最常用方向"完全无效"。
    -- 自定义 matcher: 起点或终点任一在网格即命中(起点判定是主力)。
    -- (终点落在 VirtualKey 上时 VK 仍会抢先消费, 那是 window 栈序, 无解。)
    -- ⇆ 关闭分支也要用它注册 swipe(方向键/翻页), 故定义在分支外。
    local function grid_matcher(ges_name)
        return {
            ges = ges_name,
            match = function(_, gs)
                -- ⚠️ 必须先按事件名过滤(内置 GestureRange:match 的第一职责):
                -- 漏掉会把 tap 等其它手势"吃掉"——⇆ 开启后网格区触摸全失灵。
                if gs.ges ~= ges_name then return false end
                local r = self.dimen and self:_gridRegion()
                if not r then return false end
                if gs.pos and r:contains(gs.pos) then return true end
                if gs.start_pos and r:contains(gs.start_pos) then return true end
                if gs.end_pos and r:contains(gs.end_pos) then return true end
                return false
            end,
        }
    end
    -- release 类事件只按名字匹配, 不做网格判定: 终止信号不是方向载体,
    -- 下滑收尾时手指常已落在网格外(键盘区), 挂网格 matcher 会被丢弃 →
    -- 状态机没人叫停 → 1 秒后误连发(真机 SEND 洪流实证 2026-11-08)。
    local function release_matcher(ges_name)
        return { ges = ges_name, match = function(_, gs) return gs.ges == ges_name end }
    end
    if self._vt_arrows then
        self.ges_events.VTermSwipe = { grid_matcher("swipe") }
        self.ges_events.VTermHoldPan = { grid_matcher("hold_pan") }
        -- 单指松手事件名是 hold_release(hold_pan 抬指时必发);
        -- hold_pan_release 是双指变体(two_finger_hold_pan)的释放名, 用错会松手不停
        self.ges_events.VTermHoldPanRelease = { release_matcher("hold_release") }
        -- 慢速拖动 = pan(快速甩动才是 swipe): 墨水屏上用户滑动普遍偏慢,
        -- 不注册 pan 则慢滑完全无反应。pan 是连续事件, 走 hold_pan 同款节流。
        self.ges_events.VTermPan = { grid_matcher("pan") }
        self.ges_events.VTermPanRelease = { release_matcher("pan_release") }
        -- touch(手指按下, 不限位置): 任何新触摸=旧滑动会话死亡——滑完去键盘打字,
        -- 停顿计时不作废会在打字中到期误连发(touch 是手势结束的兜底信号,
        -- 快速抬起的 pan 流可能既没有 pan_release 也没有 swipe)。
        self.ges_events.VTermTouch = {
            { ges = "touch", match = function(_, gs) return gs.ges == "touch" end },
        }
    else
        -- ⇆ 关闭: 一次拖动 = 一发(⇕关=↑/↓, ⇕开=远端 PgUp/PgDn, 见 _pageAction)。
        -- 必须同时注册 pan: 墨水屏上慢速拖动普遍被判成 pan(只有快甩才是 swipe),
        -- 只留 swipe 会让"滑了没反应"; pan 流与收尾 swipe 由 _vt_page_dir 去重。
        self:_stopArrowRepeat()
        self._vt_page_dir = nil
        self.ges_events.VTermSwipe = { grid_matcher("swipe") }
        self.ges_events.VTermPan = { grid_matcher("pan") }
        self.ges_events.VTermPanRelease = { release_matcher("pan_release") }
        self.ges_events.VTermHoldPan = { grid_matcher("hold_pan") }
        self.ges_events.VTermHoldPanRelease = { release_matcher("hold_release") }
        self.ges_events.VTermTouch = {
            { ges = "touch", match = function(_, gs) return gs.ges == "touch" end },
        }
    end
end

function VTermView:_arrowSeq(direction)
    -- ⚠️ GestureDetector 的方向词是罗盘制(south/north/east/west, 可带对角如
    -- south_east)——真机 ges.log 实证 3002 次 pan 的方向全是罗盘词, 一个
    -- down/up/left/right 都没有; 只认后者则方向键永远发不出去。
    if not direction then return nil end
    if ARROW_MAP[direction] then return ARROW_MAP[direction] end
    -- 对角(northeast/southwest...)取主轴, 垂直轴优先(终端 ↑/↓ 最常用)
    for _, k in ipairs(ARROW_AXES) do
        if direction:find(k, 1, true) then return ARROW_MAP[k] end
    end
    return nil
end

-- 翻看态(本地滚动中)发方向键/翻页键前必须滚回实时帧: 否则 shell 的响应被
-- 翻看帧遮住, 手势看起来毫无反应("⇆/⇕ 开启后终端无响应"的真身)。
-- 不依赖 _vt_sb_mode: ⇕ 在翻看中被人为关掉时同样需要回底。
function VTermView:_ensureLive()
    if self._vt_sb and self._vt_sb:isScrolling() then
        while self._vt_sb:scrollDown(1) > 0 do end
        self:queueDirty(self:_gridRegion())
    end
end

-- Shift 挂起状态判据: 软键盘展开时跟随 keyboard.shiftmode, 键盘收起/全屏时保持 _vt_shift_mode 缓存
function VTermView:_hasShift()
    if not self._vt_collapsed and self.keyboard then
        self._vt_shift_mode = self.keyboard.shiftmode and true or false
    end
    return self._vt_shift_mode or (self.keyboard and self.keyboard.shiftmode) or false
end

-- ⇆(方向手势)关闭时, 上下滑 = PuTTY 式三级阶梯(定稿):
--   ⇆关 + ⇕关 → ↑/↓ 方向键(逐行);
--   ⇆关 + ⇕开 → 远端 PageUp/PageDown(\27[5~/6~);
--   ⇆开 + ⇕开 → 本地历史翻页一屏(等效 Shift+PageUp/PageDown, 见 _vtAction);
--   ⇆开 + ⇕关 → 带连发的方向手势(见 _vtAction)。
-- 返回闭包, nil=该方向无动作。
-- 手势语义表(用户定稿 2026-11-10):
--   ⇆ 关(无 ⇕/Shift)                  → mouse(点击/拖拽/滚轮)
--   仅 ⇆ 开                            → 上下/左右 = arrow key
--   (Shift+⇆开) 或 ⇕ 开                → 上/下 = PgUp/PgDn, 左/右 = Home/End
--   (⇆开+⇕开) 或 (Shift+⇕开)          → 上/下 = scroll(本地翻历史屏幕)
-- 判定顺序(自上而下首个命中): scroll → PgUp/PgDn → arrow → mouse。
-- 返回闭包, nil=该方向无动作。
function VTermView:_pageAction(direction)
    if not direction then return nil end
    if self._vt_arrows then return nil end -- ⇆ 开启: 手势归 _vtAction
    local is_up = direction:find("north", 1, true) or direction:find("up", 1, true)
    local is_down = direction:find("south", 1, true) or direction:find("down", 1, true)
    local is_left = direction:find("west", 1, true) or direction:find("left", 1, true)
    local is_right = direction:find("east", 1, true) or direction:find("right", 1, true)
    if not (is_up or is_down or is_left or is_right) then return nil end
    local shift = self:_hasShift()
    local arrows = self._vt_arrows
    local sb = self._vt_sb_mode
    -- 上下滑判定
    if is_up or is_down then
        if sb and (arrows or shift) then
            -- scroll: 本地翻历史一屏
            local page = math.max(1, self.rows - 1)
            return function()
                if is_up then self:scrollUp(nil, page) else self:scrollDown(nil, page) end
            end
        end
        if sb or (shift and arrows) then
            -- PgUp/PgDn
            return function()
                self:_ensureLive()
                self:sendBytes(is_up and SEQ_PGUP or SEQ_PGDN)
            end
        end
        return nil -- ⇆ 关: 手势归 mouse
    end
    -- 左右滑判定(用户修正 2026-11-10):
    --   仅 ⇕ 开(⇆关) / ⇆+⇕ 都开 → ←/→ arrow
    --   Shift+⇆(⇕关) / Shift+⇕ → Home/End
    --   其余(⇆关无修饰) → mouse
    if shift then
        -- Home/End
        return function()
            self:_ensureLive()
            self:sendBytes(is_left and SEQ_HOME or SEQ_END)
        end
    end
    if sb then
        -- ←/→ arrow(⇕开⇆关; ⇆开时归 _vtAction 到不了这里; 经 leftChar/rightChar 维护行中光标模型)
        return function()
            self:_ensureLive()
            if is_left then self:leftChar() else self:rightChar() end
        end
    end
    return nil
end

-- ⇆ 关时的 pan 入口: 墨水屏慢速拖动走 pan 流(不是 swipe), 一次拖动只发一发。
-- `_vt_page_dir` 同时给收尾的 swipe 去重(快甩时 pan 流与 swipe 都会到)。
function VTermView:_pagePan(ges)
    local dir = ges and ges.direction
    local act = self:_pageAction(dir)
    if not act then return false end -- 水平/无方向: 不消费
    if self._vt_page_dir then return true end
    self._vt_page_dir = dir
    act()
    return true
end

-- ⇕ 开 + ⇆ 关(sb-only): pan/swipe 复用 ⇆开 的连发状态机, 但上下滑发裸
-- PgUp/PgDn(不走本地 scroll); ⇆ 开时 sb_only 恒 false(交给 ⇕ 决定
-- scroll/PgUp)。⇆开+⇕开 上/下滑 = 本地翻页, 仍走 scroll 分支。
function VTermView:_sbOnlyMode()
    return self._vt_sb_mode and not self._vt_arrows
end

-- ⇕(sb_mode)开启时上下滑=本地翻页一屏(等效 PageUp/PageDown, 不动 PTY);
-- 其余方向发方向键(发前滚回实时帧)。返回闭包, nil=该方向无动作。
-- swipe/pan/连发三处共用本解析, 保证"上下滑动逻辑与左右滑动一致"。
-- sb_only=true(⇕开+⇆关): 上下滑跳过 scroll 分支改发裸 PgUp/PgDn。
function VTermView:_vtAction(direction, sb_only)
    if not direction then return nil end
    local is_up = direction:find("north", 1, true) or direction:find("up", 1, true)
    local is_down = direction:find("south", 1, true) or direction:find("down", 1, true)
    if is_up or is_down then
        -- ⇆开+⇕开: 上下滑=本地翻页一屏查看历史(用户定稿 2026-11-10 恢复);
        -- sb_only(⇕开+⇆关) / Shift 挂起: 发远端 PageUp/PageDown(\27[5~/\27[6~)
        if self._vt_sb_mode and self._vt_sb and not sb_only then
            local page = math.max(1, self.rows - 1) -- 少留一行衔接上下文
            return function()
                if is_up then self:scrollUp(nil, page) else self:scrollDown(nil, page) end
            end
        end
        if sb_only or self:_hasShift() then
            local seq = is_up and SEQ_PGUP or SEQ_PGDN
            return function()
                self:_ensureLive()
                self:sendBytes(seq)
            end
        end
    end
    -- 左右滑(用户修正 2026-11-10): Shift 挂起 = Home/End; ⇕开/无修饰 = ←/→ arrow
    local is_left = direction:find("west", 1, true) or direction:find("left", 1, true)
    local is_right = direction:find("east", 1, true) or direction:find("right", 1, true)
    if is_left or is_right then
        if self:_hasShift() then
            return function()
                self:_ensureLive()
                self:sendBytes(is_left and SEQ_HOME or SEQ_END)
            end
        end
        -- ←/→ arrow(经 leftChar/rightChar 维护行中光标模型)
        return function()
            self:_ensureLive()
            if is_left then self:leftChar() else self:rightChar() end
        end
    end
    local seq = self:_arrowSeq(direction)
    if seq then
        -- 必须经 leftChar/rightChar/upLine/downLine: 它们维护行中光标模型
        -- (charpos), 直发裸序列会绕过模型导致后续插入错位
        return function()
            self:_ensureLive()
            if seq == SEQ_LEFT then self:leftChar()
            elseif seq == SEQ_RIGHT then self:rightChar()
            elseif seq == SEQ_UP then self:upLine()
            else self:downLine() end
        end
    end
    return nil
end

function VTermView:onVTermSwipe(_, ges)
    -- 鼠标模式(⇆ 关): 拖动未完=抬起收尾; 否则上下滑=滚轮(vim 滚屏)。
    -- ⇆ 开: 滑动归普通键(方向/翻页), 不做鼠标
    if self:_mouseActive() and not self._vt_arrows and not self._vt_sb_mode then
        if self._vt_mouse_down then
            self:_mouseSend(0, false, self._vt_mouse_down)
            self._vt_mouse_down = nil
            return true
        end
        local d = ges.direction or ""
        local cell = ges.pos and self:_mouseCell(ges.pos)
        if d:find("north", 1, true) then
            for _ = 1, 3 do self:_mouseSend(64, true, cell) end -- 滚轮上×3
            return true
        elseif d:find("south", 1, true) then
            for _ = 1, 3 do self:_mouseSend(65, true, cell) end -- 滚轮下×3
            return true
        end
        return true -- 鼠标模式下左右滑不做事
    end
    -- ⇆ 关闭时上下滑=↑/↓(⇕关) 或 PgUp/PgDn(⇕开), 一次滑动一发, 其余方向不消费。
    -- pan 流(慢速拖动)可能已经发过本手势的一发: _vt_page_dir 去重, 收尾不补发。
    if not self._vt_arrows and not self._vt_sb_mode then
        local act = self:_pageAction(ges.direction)
        local already = self._vt_page_dir ~= nil
        if act and not already then act() end
        self._vt_page_dir = nil -- 手势结束, 下次拖动重新计
        return act ~= nil or already
    end
    -- ⇆开 / ⇕开(⇆关) 共用的连发状态机收尾: pan 流已发过键(_vt_arrow_dir 在)
    -- 就不再补发, 否则一次滑动方向键双发(违反"一次滑动一发")。
    -- ⇕开+⇆关 → sb_only=true(上下=PgUp/PgDn, 左右=←/→ 且滑停连发);
    -- ⇆开+⇕开 → sb_only=false(上下=本地 scroll)。
    if not self._vt_arrow_dir then
        local act = self:_vtAction(ges.direction, self:_sbOnlyMode())
        if act then act() end
    end
    -- swipe = 手指已抬起(手势结束): 作废 pan 流遗留的停顿计时——
    -- 否则抬手 1s 后连发启动, 用户在键盘上按删除键时终端误连发。
    self:_stopArrowRepeat()
    self._vt_last_pan_pos = nil -- 与 release 对齐: 位置基准清零
    return true
end

function VTermView:onVTermHoldPan(_, ges)
    -- 连发存活判据的时间源: 只要 pan 事件还在来(含静止噪声)就证明手指还在。
    -- ⚠️fts 微秒值, 时钟回调里与 time.s() 比较
    self._vt_last_ges_fts = time.now()
    -- 鼠标模式(⇆ 关): 按住移动 = button-1 motion(拖动选区/滚动)。首个
    -- hold_pan 处建立按下状态(touch 无 pos, _vt_mouse_down 只能在这里初始化)
    if self:_mouseActive() and not self._vt_arrows and not self._vt_sb_mode
        and ges.pos and not self._vt_collapsed then
        local p = ges.pos
        local grid = self:_gridRegion()
        if p and grid and grid:contains(p) and self.pty.mouse_drag then
            local cell = self:_mouseCell(p)
            self._vt_last_cell = cell -- 最近触摸格子("右键"按钮发送点)
            if not self._vt_mouse_down then
                self._vt_mouse_down = cell
                self._vt_mouse_btn = self._vt_mouse_btn or 0
                self:_mouseSend(self._vt_mouse_btn, true, cell)
            end
            if cell.col ~= self._vt_mouse_down.col or cell.row ~= self._vt_mouse_down.row then
                local btn = self._vt_mouse_btn or 0
                self:_mouseSend(32 + btn, true, cell) -- 左键拖动=32, 右键拖动=34!
                self._vt_mouse_down = cell
            end
        end
        return true
    end
    if not self._vt_arrows and not self._vt_sb_mode then
        -- ⇆ 关+⇕ 关: 慢速拖动也只发一发(↑/↓ 或 PgUp/PgDn), 不做连发/换向状态机
        return self:_pagePan(ges)
    end
    -- ⇆开 / ⇕开(⇆关) 共用连发状态机(滑停 1s 持续触发, 左右=←/→ arrow)。
    -- sb_only 让 ⇕开+⇆关 的上下滑发裸 PgUp/PgDn 而非本地 scroll。
    local dir = ges.direction
    local act = dir and self:_vtAction(dir, self:_sbOnlyMode())
    if not act then return true end
    -- 位置稳定判定: 与上次记录相距 < STABLE_PX 视为手指停住(触摸噪声/手抖——
    -- 真机 ges.log 实证按住不动时 pos 每帧仍微动 1~4px, pan 事件流永不静默,
    -- 停顿计时会被无限重置)。停住不重置 1s 计时; 真移动才换向判定+重置。
    local p = ges.pos
    -- 手指滑出网格区(拖去软键盘/标题) → 终止方向手势状态机:
    -- 否则停在键盘上按删除键时, 1s 停顿计时到期会误触发连发,
    -- 且拖进键盘的动作不是 tap, 删除键会失效。
    local grid = self:_gridRegion()
    if p and grid and not grid:contains(p) then
        self:_stopArrowRepeat()
        return true
    end

    -- 连发已在进行中: 只要手指在网格内且未明确换向, 忽略一切细微抖动, 保持连续触发
    if self._vt_repeat_task then
        if dir and dir ~= self._vt_arrow_dir then
            -- 明确换向: 立即发一次新方向, 并在新方向重启连发
            self:_stopArrowRepeat()
            self._vt_arrow_dir = dir
            self._vt_pan_acc = 0
            self._vt_last_send_t = time.now()
            act()
            self._vt_still_since = time.now()
            self:_startRepeatClock()
        end
        if p then self._vt_last_pan_pos = { x = p.x, y = p.y } end
        return true
    end

    local moved = true
    if p and self._vt_last_pan_pos then
        local dx = p.x - self._vt_last_pan_pos.x
        local dy = p.y - self._vt_last_pan_pos.y
        local d2 = dx * dx + dy * dy
        moved = d2 >= self.STABLE_PX * self.STABLE_PX
        -- 位移累加: 手指持续移动时只累积不触发(防连续滑动刷屏/误触),
        -- 累计够 SWIPE_UNIT 像素才发一发并清零
        if moved then
            self._vt_pan_acc = (self._vt_pan_acc or 0) + math.sqrt(d2)
        end
    end
    if p then self._vt_last_pan_pos = { x = p.x, y = p.y } end
    if moved then
        if dir ~= self._vt_arrow_dir then
            -- 换向: 立即发一次(用户明确改变方向), 累加器清零
            self:_stopArrowRepeat()
            self._vt_arrow_dir = dir
            self._vt_pan_acc = 0
            self._vt_last_send_t = time.now()
            act()
        elseif (self._vt_pan_acc or 0) >= self.SWIPE_UNIT then
            -- 同向持续拖动累计够一段距离: 发一发, 清零继续累积
            self._vt_pan_acc = 0
            self._vt_last_send_t = time.now()
            act()
        end
        -- 真移动: 停连发时钟, 停顿计时从这里重新起算
        self._vt_still_since = nil
        self:_stopRepeatClock()
    else
        -- 停住: 只负责"起算停住起点", 真正的连发交给固定节拍定时器
        -- (`_startRepeatClock`)。不在这里每事件发键——事件到达频率不均匀,
        -- 由它驱动会导致连发忽快忽慢、手抖大位移还会额外跳格(用户实测)。
        if not self._vt_still_since and not self._vt_repeat_task then
            self._vt_still_since = time.now()
            self:_startRepeatClock()
        end
    end
    return true
end

-- 固定节拍连发: 停住满 REPEAT_DELAY 秒后, 每 REPEAT_PERIOD 秒发一发,
-- 直到 `_stopRepeatClock()`(抬起/换向/移动/滑出网格)。
-- ⚠️⚠️time.now() 返回的是 fts 定点**微秒**值, 不是普通秒! 所有秒数必须经
-- time.s() 换算再比较/相加; 普通数字直接当 fts 用 = "1.0"=1 微秒 → 判据
-- 恒真 → 暴涨连发(设备实测 2 秒 200+ 发)。scheduleIn 收的则是**秒**(float)。
function VTermView:_startRepeatClock()
    if self._vt_repeat_task then return end
    local base = self._vt_still_since or time.now()
    -- 时钟实例代号: 只有当前代号的任务才允许继续排下一拍。
    -- ⚠️不能只靠 _vt_repeat_task ~= nil 互斥——回调里先置 nil 再重排,
    -- 中间若来 pan 噪声事件会再启一个时钟 → 多时钟并行。
    local tok = (self._vt_repeat_tok or 0) + 1
    self._vt_repeat_tok = tok
    local delay_fts = time.s(self.REPEAT_DELAY)
    local period_fts = time.s(self.REPEAT_PERIOD)
    local fn
    fn = function()
        if self._vt_repeat_tok ~= tok then return end -- 已被停止/取代
        -- 连发存活判据: ⇆开 或 ⇕开(⇆关) 都允许; 两者皆关(纯 mouse 模式)则停。
        if not (self._vt_arrows or self._vt_sb_mode) or not self._vt_arrow_dir then return end

        -- 抬手检测(首行守卫): 真机抬手后 release 事件可能整体丢失,
        -- 静默超过 0.5s 说明手指已不在屏幕上, 立即自杀叫停连发
        local since_ges = time.now() - (self._vt_last_ges_fts or 0)
        if since_ges > time.s(0.5) then
            self:_stopArrowRepeat()
            return
        end

        local elapsed = time.now() - base
        if elapsed < delay_fts then
            self._vt_repeat_task = fn
            UIManager:scheduleIn(time.to_s(delay_fts - elapsed), fn)
            return
        end
        local dir = self._vt_arrow_dir
        -- 硬节流: 无论存在几个时钟实例, 距上次真实发送 < 周期×0.8 一律不发
        -- (代字号防线失效时的最后保险, 保证设备实测速率不超 REPEAT_PERIOD)
        local since_send = time.now() - (self._vt_last_send_t or time.huge)
        if since_send < period_fts * 0.8 then
            self._vt_repeat_task = fn
            UIManager:scheduleIn(self.REPEAT_PERIOD, fn)
            return
        end
        local rep = self:_vtAction(dir, self:_sbOnlyMode())
        if rep then rep() end
        self._vt_last_send_t = time.now()
        -- 下一拍按"起点 + n×周期"对齐, 漂移不累积
        self._vt_repeat_n = (self._vt_repeat_n or 0) + 1
        local wait_fts = base + delay_fts
            + self._vt_repeat_n * period_fts - time.now()
        if wait_fts < time.us(5000) then wait_fts = time.us(5000) end
        self._vt_repeat_task = fn
        UIManager:scheduleIn(time.to_s(wait_fts), fn)
    end
    self._vt_repeat_task = fn
    UIManager:scheduleIn(self.REPEAT_DELAY, fn)
end

function VTermView:_stopRepeatClock()
    self._vt_repeat_n = 0
    self._vt_repeat_tok = (self._vt_repeat_tok or 0) + 1 -- 作废在跑的所有时钟
    if self._vt_repeat_task then
        UIManager:unschedule(self._vt_repeat_task)
        self._vt_repeat_task = nil
    end
end

function VTermView:onVTermHoldPanRelease(_, ges)
    -- 鼠标模式: 拖动结束 = 抬起
    if self:_mouseRelease() then return true end
    self:_stopArrowRepeat()
    self._vt_page_dir = nil -- ⇆关: 手势结束, 下次拖动重新计
    self._vt_last_pan_pos = nil -- 位置基准清零, 下次拖动重新建立
    return true
end

-- touch(手指按下, 任何位置): 旧滑动会话立即死亡——作废停顿计时/连发/方向。
-- 不消费(return false), touch 继续正常路由给键盘等 widget。
function VTermView:onVTermTouch(_, ges)
    self._vt_page_dir = nil -- 新触摸=上一次拖动会话结束(⇆关翻页去重标记)
    -- 鼠标模式(⇆ 关): 网格内按下 = button-1 press(vim 收到即跟随光标)。
    -- ⇆ 开: 不发 press——滑动已让位普通键, 按下会残留拖拽态
    if self:_mouseActive() and not self._vt_arrows and not self._vt_sb_mode
        and not self._vt_collapsed and ges.pos then
        local r = self:_gridRegion()
        if r:contains(ges.pos) then
            self:_ensureLive()
            self._vt_mouse_down = self:_mouseCell(ges.pos)
            self._vt_last_cell = self._vt_mouse_down -- 最近触摸格子("右键"按钮发送点)
            self:_mouseSend(0, true, self._vt_mouse_down)
        end
    end
    if self._vt_arrow_dir or self._vt_repeat_task or self._vt_last_pan_pos then
        self:_stopArrowRepeat()
        self._vt_last_pan_pos = nil
    end
    return false
end

-- 慢速拖动(pan)与长按拖动(hold_pan)同语义: 滑动触发模型(见 _startRepeatClock)
VTermView.onVTermPan = VTermView.onVTermHoldPan
VTermView.onVTermPanRelease = VTermView.onVTermHoldPanRelease

-- 滑动触发模型(用户定稿 2026-11-08 事件驱动版):
--   一次滑动/换向 → 立即发一次; 同向拖动累计满 SWIPE_UNIT 才再发(防误触);
--   手指停在原地满 1 秒 → 0.12s 节奏连发(在 pan 事件回调里判定, 不依赖定时器);
--   手指抬起 → 立即停。
-- ⚠️弃用 UIManager:scheduleIn 连发: 设备上手指按住时主循环阻塞等输入,
-- 定时器到期不执行(实测 REPEAT_START 有、TICK 零), 连发永不启动。


-- 手指抬起(release)/关开关: 立即停
function VTermView:_stopArrowRepeat()
    self._vt_arrow_dir = nil
    self._vt_pan_acc = 0 -- 手势结束: 位移累加清零, 防跨手势残留误发
    self._vt_still_since = nil -- 停住起点清零(下次按压重新计时)
    self:_stopRepeatClock()
end


end

return M
