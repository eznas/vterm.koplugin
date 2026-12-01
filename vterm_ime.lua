--[[--
VTermView 的输入法条带与 imebar(拼音辣条)锚定:
条带高度/矩形/挂载注销、键盘布局切换包装、preedit 保持与上字补刷。
]]--
local Geom = require("ui/geometry")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local liveImeCode = require("vterm_common").liveImeCode

local M = {}

function M.install(VTermView)
-- 拼音辣条(imebar.koplugin)在场时, 候选走它的引擎增强模式, 条带位由本 view
-- 提供(不新建 widget、不盖功能键)。检测按辣条兼容指南: API 表存在 ≠ 可用
-- (装过但被禁用也会写入 loaded), isEnabled() 明确说"没启用"就整场放弃;
-- 旧版没有 isEnabled 时靠注册的返回值判定。
function VTermView:_vt_tryImebar()
    local api = package.loaded["imebar_api"]
    if not api then return end
    if self._vt_imebar_active then return end -- 已接管: 重复调用不再叠重试定时器
    if (self.bar_h or 0) <= 0 then return end -- EN 直通布局无条带
    if type(api.registerAnchor) ~= "function" and type(api.mountExternal) ~= "function" then return end
    if type(api.isEnabled) == "function" then
        local ok, on = pcall(api.isEnabled)
        if ok and not on then return end -- 装了解但禁用: 本次终端不重试, 重新打开生效
    end
    self._vt_imebar_want = true
    -- 真机启动时 UIManager:nextTick 可能还没跑起来就丢了 → want 一直挂着、
    -- mount 从不执行(A1 active=nil)。用 scheduleIn 兜底(比 nextTick 可靠),
    -- 多次重试直到 dimen 就绪/插件加载完。
    for _, d in ipairs({0.1, 0.3, 0.6, 1.0, 1.5, 2.5}) do
        UIManager:scheduleIn(d, function()
            if self._vt_imebar_want then self:_vt_mountImebarWidget() end
        end)
    end
    self:_vt_scheduleImebarMount()
end

-- 挂载/注册一律 nextTick 延后(UIManager:show 不能在 paintTo 里改 widget 栈)。
-- 去重靠 _vt_imebar_mount_pending。
function VTermView:_vt_scheduleImebarMount()
    if self._vt_imebar_mount_pending then return end
    self._vt_imebar_mount_pending = true
    UIManager:nextTick(function()
        self._vt_imebar_mount_pending = nil
        if self._vt_imebar_want then self:_vt_mountImebarWidget() end
    end)
end

-- 条带下沿(屏幕 y)：本 view 下方紧邻矮条(按钮栏)的顶沿。view 底与按钮栏之间
-- 那条白色空隙属于按钮栏上边距 —— 若条带只占 view 底以上那一条高、候选字在其
-- 内部居中，视觉上会紧贴上沿、下方一大片白(用户实测「靠上对齐」)。把整条缝隙
-- 都归条带，字才在"网格→按钮栏"这一段里真正上下居中。找不到按钮栏(收键盘/
-- 布局未定)退回 view 底。
-- 视图随 dialog reinit 分叉后旧实例仍活着: 它的 anchor 回调/重试定时器可能被
-- 查询, 或反过来注销掉新实例的全局 anchor。所有对外挂载/注销/矩形查询只认
-- dialog._input_widget 当前指向的活实例(无 plugin/dialog 引用的测试桩不拦)。
function VTermView:_vtIsLiveImeView()
    local p = self._vt_plugin
    local live = p and p.dialog and p.dialog._input_widget
    return not live or live == self
end

function VTermView:_vtImeBandBottom()
    local p = self._vt_plugin
    local vg = p and p.dialog and p.dialog.vgroup
    local off = self._inner_off or 0
    local bottom = self.dimen.y + off + (self.avail_rows_h or (self.rows * self.cell_h))
        + (self.bar_h or 0) + off
    local kb = self.keyboard
    -- ⚠ setKeyboardLayout 每次都会 init()→addKeys 把 kb.dimen.y 重置成 0(要等下一次
    -- 绘制才填回绝对值), 而 provider 恰在那一刻被查询: 旧代码 kb_y=0 时跳过按钮栏
    -- 筛选和键盘钳制 → bottom 用 fallback 多算一个 off → 字条下移压住 vterm 的
    -- Esc/⇄/⌨ 按钮栏 = 用户报「反复切中英字条和特殊功能键重叠」。键盘高度在
    -- addKeys 后始终有效, 用「屏高-键盘高」推算顶沿, 不依赖要等绘制的 dimen.y。
    local kb_h = kb and kb.dimen and kb.dimen.h
    local kb_y = (kb and kb.dimen and kb.dimen.y and kb.dimen.y > 0)
        and kb.dimen.y
        or ((kb_h and kb_h > 0) and (Screen:getHeight() - kb_h) or nil)
    if type(vg) == "table" then
        local idx
        for i = 1, #vg do
            local c = vg[i]
            if c == self or (type(c) == "table" and c[1] == self) then idx = i break end
        end
        for j = (idx or 0) + 1, idx and #vg or 0 do
            local c = vg[j]
            local cy = (type(c) == "table" and c[1] and c[1].dimen and c[1].dimen.y)
                or (type(c) == "table" and c.dimen and c.dimen.y)
                or nil
            -- 只认键盘顶上方的那一条(按钮栏); 键盘本身/范围外的跳过
            if cy and cy > 0 and (not kb_y or cy <= kb_y) then
                bottom = cy
                break
            end
        end
    end
    -- kb_y 已在上面用键盘高度兜底(重建瞬间 dimen.y=0 也有效正值), 这里正常钳制即可。
    -- 早先用裸 kb.dimen.y=0 直接钳会把 bottom 钳成 0 → 字条画到屏外; 现在不会。
    if kb_y and kb_y > 0 and bottom > kb_y then bottom = kb_y end
    return bottom
end

-- 本 view 预留的候选条带矩形(屏幕坐标)。高度严格 = bar_h(字体决定, 不变高),
-- **紧贴键盘上方**(下沿 = 按钮栏顶): 与辣条普通模式 placeAbove 完全同位 —— 用户
-- 预期输入法字条就该在键盘正上方。真机网格底到键盘顶的缝隙远大于模拟器(真机
-- 上百 px), 若在缝隙里居中会把字条推到半空、离键盘很远(用户报「看不到候选字/
-- 高度不对」)。字在字条内的上下居中由 imebar 的 paintTo 负责, 与本矩形无关。
-- ⚠ 高度必须用 self.bar_h —— 网格行数(avail_rows_h/rows)按同一个值预留。
-- 曾在这里二次问 getBarHeight() 用外部值画条带: 两边不一致时(外部最大 1.5x)
-- 条带顶 gap_bottom-bh 会上移侵入网格最后一行, 盖住光标提示符。字号已在 init
-- 里问过 getFontSize() 对齐, 无需再问高度。
-- 还没拿到绝对坐标 / EN 直通布局返回 nil。
function VTermView:_vtImeBandRect()
    if not self:_vtIsLiveImeView() then return nil end
    if not self.dimen or not self.dimen.x then return nil end
    -- ⚠ 真机(219)「进终端前是中文键盘→字条过高遮光标」决定性根因: 全屏 dialog
    -- 初次创建时 view 尚未定位, dimen.y=0(正常 89)。此时 _vtImeBandBottom 按
    -- dimen.y=0 算出 bottom=843 → rect.y=782, 字条从终端正文区压到按钮栏、遮住
    -- 光标。registerAnchor 一旦记住这个错误矩形就置 want=nil、重试全停, 只有
    -- 切 En→zh 触发 provider 重问才修正(用户实测)。dimen.y<=0 = 还没定位,
    -- 返回 nil 让 scheduleIn 重试等到 dimen.y=89 的有效几何再注册。
    if (self.dimen.y or 0) <= 0 then return nil end
    local bh = self.bar_h
    if (bh or 0) <= 0 then return nil end
    local gap_bottom = self:_vtImeBandBottom()
    local y = gap_bottom - bh
    -- 兜底: 几何还没算对时 y 可能 <0(键盘 dimen 全 0、dview 未定位等), 返回 nil
    -- 让 mount 的重试等到有效几何, 绝不把字条画到屏幕外(region y=-27 那种)。
    if y < 0 then return nil end
    -- 必须是 Geom 而非裸 table: 调用方 _vtScheduleBandWash 把它直接入
    -- UIManager:setDirty 的 _refresh_stack, 后面的刷新遍历会对栈内每个 region
    -- 调 region:openIntersectWith(既有) → existing:area(), 裸 table 无该方法即崩
    -- (2026-11-29 219 KOReader 重启根因, geometry.lua:217)。
    return Geom:new{ x = 0, y = y, w = Screen:getWidth(), h = bh }
end

function VTermView:_vt_mountImebarWidget()
    -- 死 view 的重试定时器不得抢占活 view 的全局 anchor(imebar 是单槽)
    if not self:_vtIsLiveImeView() then return end
    if not self._vt_imebar_want then return end
    local api = package.loaded["imebar_api"]
    if not api then self._vt_imebar_want = nil; return end
    local kb = self.keyboard
    -- 活锚点(新版 imebar): 只交一个"随时可问"的位置函数, 键盘显隐/切布局由
    -- 辣条自己重问重挂 —— 宿主不再需要在每次 dialog 重建后补挂(漏挂一次就是
    -- 一条空白带/白屏)。首次注册可能还没拿到 dimen(矩形 nil): 保留 want,
    -- paintTo 拿到坐标后再问一次。
    if type(api.registerAnchor) == "function" then
        local registered = api.registerAnchor(function() return self:_vtImeBandRect() end, kb)
        local rect = self:_vtImeBandRect()
        -- 真机首次进终端可能遇到两种"还没就绪": ①view 的 dimen 没定(rect nil)
        -- ②imebar 插件加载晚于 vterm, registerAnchor 返回 false(它还没 install)。
        -- 这里静默失败保留 want; 重试由 _vt_tryImebar 的多次 scheduleIn + paintTo
        -- 共同负责(见 _vt_tryImebar)。
        if not registered or not rect then return end
        -- ⚠ active 以 registerAnchor 的返回为准, 不看 mountExternal —— 真机首次
        -- 进终端时 imebar 的 bar 还没 ready, mountExternal 返回 false, 若据此不置
        -- active, vterm 就一直画自绘条带 + imebar 后来又显示 = 看不到候选/重叠。
        -- 活锚点注册成功后 imebar 自己会在 ready 后显示, 宿主只需让出自绘条带。
        -- 尽力再静态 mount 一次(让当前键盘立刻显示), 失败也无妨(锚点会兜底)
        if type(api.mountExternal) == "function" then
            pcall(api.mountExternal, kb, rect)
        end
        self._vt_imebar_want = nil
        self._vt_imebar_active = true
        return
    end
    -- 旧版 imebar(无活锚点 API): 静态挂载。矩形是一次性快照, 键盘重建/
    -- 切布局后由 vterm 自己重挂(main.lua 的 reinit/toggle 路径会再 call 过来)。
    if not self.dimen or not self.dimen.x then return end
    if (self.bar_h or 0) <= 0 then return end
    if type(api.mountExternal) ~= "function" then return end
    local rect = self:_vtImeBandRect()
    if rect and api.mountExternal(kb, rect) then
        self._vt_imebar_want = nil
        self._vt_imebar_active = true
    end
end

-- 注销(换布局到 EN / 收起终端时): 交还引擎原生路径。
function VTermView:_vt_releaseImebar()
    -- 死 view 的 _syncImeWrapper(en 分支)不得注销活 view 刚注册的 anchor
    if not self:_vtIsLiveImeView() then return end
    self._vt_imebar_want = nil
    if not self._vt_imebar_active then return end
    local api = package.loaded["imebar_api"]
    if api then
        if type(api.unregisterAnchor) == "function" then
            pcall(api.unregisterAnchor) -- 内部会 unmount + 复位引擎门控
        elseif type(api.unmountExternal) == "function" then
            pcall(api.unmountExternal)
        end
    end
    self._vt_imebar_active = nil
end

-- 条带显示文本:辣条激活时 = 拼音码 + 空格 + 候选串(组合期);无候选时只显码;
-- v 模式显缓冲正文(不拼码);非激活(原生/EN)显未提交草稿。
-- 辣条增强模式把拼音码 raw 写进输入框草稿且不发 PTY —— 终端网格与条带候选
-- 都不含码,这里从引擎活实例取码补显,与辣条「码实时显输入框」信息一致。
function VTermView:_vtBarDraftText()
    if self._vt_imebar_active then
        -- 辣条增强模式把拼音码 raw 写进输入框草稿且不发 PTY —— 终端网格与条带
        -- 候选都不含码, 这里从引擎活实例取码补显(与辣条「码实时显输入框」一致)。
        -- 直通字符(大写首字母/未映射符号)不进码桶, 引擎记在 _literal, 须拼上,
        -- 否则预览缺字符(vterm 打 "Test": T 隐形, 只显 est)。
        local lit, code = liveImeCode()
        if not code or code == "" then return lit end
        return lit .. code
        -- (返回前不截尾: 调用方条带 TextWidget 自带宽度截断; preedit 路径单独截)
    end
    return table.concat(self.charlist, "", self._vt_sent + 1, #self.charlist)
end

-- 条带按布局自适应: IME 布局保留全高(组词/候选唯一绘制处), 直通布局归零。
-- 返回 rows 是否变化(调用方负责 vterm_set_size + pty winsize 同步)。
function VTermView:_vt_setBarVisible(visible)
    local target = visible and (self.bar_h_full or 0) or 0
    if (self.bar_h or 0) == target then return false end
    self.bar_h = target
    local rows_changed = self:_vtRecomputeRows()
    self:refreshInputBar()
    -- 条带收放必须显式刷掉旧像素: rows 未变时 _applyTerminalSize 早退、
    -- refreshInputBar 在 bar_h<=0 短路——旧条带+候选浮层无人重绘, 残影
    -- 留在功能键上沿(e-ink 局部刷新语义: 刷新区必须覆盖旧像素)。
    -- 全幅脏区(含下内边距到条带下沿)≥60% 网格面积, _vtFlush 自动升 ui 波形。
    if self.dimen and self.dimen.x then
        self:queueDirty(Geom:new{
            x = self.dimen.x, y = self.dimen.y,
            w = self.dimen.w,
            h = self.dimen.h + 2 * (self._inner_off or 0),
        })
    end
    return rows_changed
end

-- 布局切换善后: stock KOReader 在 🌐 切到非 IME 布局(如 en)时不会摘除
-- zh 系 IME 挂在 inputbox 上的包装, 英文字母会继续进拼音组词。
-- 这里包装 keyboard 实例的 setKeyboardLayout, 切到无 IME 布局时调用
-- VirtualKeyboard 保存的官方解包闭包 uwrap_func(revert 全部包装并清标志,
-- 切回 zh 系时 stock 会重新包装, 完全对称)。
function VTermView:_watchKeyboardLayout()
    local kb = self.keyboard
    if not kb or not kb.setKeyboardLayout or rawget(kb, "_vt_layout_watched") then return end
    rawset(kb, "_vt_layout_watched", true)
    local orig_set = kb.setKeyboardLayout
    kb.setKeyboardLayout = function(k, layout, ...)
        -- imebar 包的是 VirtualKeyboard 类方法(orig_set 内部), 它切布局时会问
        -- anchor provider: 若此刻 bar_h=0(上一个是 EN 布局)provider 返 nil →
        -- imebar bar:close() → vim 里字条消失。必须**先恢复条带高度**, 再让
        -- orig_set 走 imebar hook, provider 才拿得到有效矩形。其余 wrapper 同步
        -- 仍放 orig_set 之后(依赖新布局的 IME 类已加载)。
        local mod_name = k.lang_to_keyboard_layout and k.lang_to_keyboard_layout[layout]
        if mod_name then
            self._vt_bar_visible = true
            -- ⚠ 这里是首次把条带高度从 0 恢复(EN→zh)的路径: rows 会缩(23→21)。
            -- 必须在此同步网格/PTY —— 不能指望后面 _syncImeWrapper 里那次
            -- _vt_setBarVisible(true): 它因 bar_h 已就位 early-return false,
            -- rows_changed 恒 false, resize_cb 永不触发 → PTY 仍按旧行数跑,
            -- 光标停在被压掉的末行(row 22 >= rows 21)越界不画 = 看不到正在
            -- 输入的命令(219 真机探针实锤)。
            if self:_vt_setBarVisible(true) and self._vt_resize_cb then
                self._vt_resize_cb()
            end
        end
        orig_set(k, layout, ...)
        self:_syncImeWrapper(layout)
    end
end

function VTermView:_syncImeWrapper(new_layout)
    local kb = self.keyboard
    if not kb then return end
    local mod_name = kb.lang_to_keyboard_layout and kb.lang_to_keyboard_layout[new_layout]
    if mod_name then
        local ok, mod = pcall(require, "ui/data/keyboardlayouts/" .. mod_name)
        if ok and mod and mod.wrapInputBox then
            self:_wrapImeFunc() -- VK:init 刚包装完新 IME, 把它的 func 纳入边界
            self._vt_bar_visible = true
            local rows_changed = self:_vt_setBarVisible(true)
            -- 须在条带恢复(bar_h>0)之后再接管辣条: init 期 bar_h=0 会被当成
            -- 直通布局跳过, 切回中文后条带就没人画(空白带)
            self:_vt_tryImebar()
            if rows_changed and self._vt_resize_cb then
                self._vt_resize_cb() -- rows 变了: 网格/PTY winsize 同步
            end
            return
        end
    end
    if kb.uwrap_func then
        kb.uwrap_func()
        kb.uwrap_func = nil
    end
    -- 切到无 IME 布局: 交还辣条引擎给原生路径(否则增强门控残留, 字母进不了 PTY)
    self:_vt_releaseImebar()
    -- 关键: 摘掉 IME 后类方法重新裸露, 必须重装兜底边界, 否则 EN 字符
    -- 只进草稿缓冲无人提交, 表现为"切换英文后无法输入"
    self:_installInputBoundary()
    -- EN 布局隐藏输入条(用户要求), 并清掉中文残留
    self._vt_bar_visible = false
    if self:_vt_setBarVisible(false) and self._vt_resize_cb then
        self._vt_resize_cb() -- rows 变了: 网格/PTY winsize 同步
    end
    self._vt_bar_line = nil
    self.charpos = nil -- EN 切换: 光标模型重置(下次 ←/→ 重新初始化)
    local n = #self.charlist
    if n > self._vt_sent then self._vt_sent = n end -- 丢弃未提交残留
    self:refreshInputBar()
end

-- 保持 preedit 显示直到远端回显覆盖它(见 _vtCommitTail 注释)。
-- 记录当前光标行屏幕 y; queueDirty 收到覆盖该行的标脏(回显 damage)即解除;
-- 2s 超时兜底强制清(实测回显最慢 843ms, 0.5s 会被越过)。
function VTermView:_vtHoldPreedit()
    if not (self._vt_imebar_active and self.screen and self.vt_lib and self.vt) then return end
    local state = self.vt_lib.vterm_obtain_state(self.vt)
    if not state or not self.dimen then return end
    local p = ffi.new("VTermPos")
    self.vt_lib.vterm_state_get_cursorpos(state, p)
    if p.row < 0 or p.row >= self.rows then return end
    self._vt_pe_hold = self.dimen.y + (self._inner_off or 0) + p.row * self.cell_h
    self._vt_pe_snap = self._vt_pe_code_key -- 提交前码快照(paintTo hold 期间续画)
    UIManager:scheduleIn(2.0, function()
        if self._vt_pe_hold and self.dimen then
            self._vt_pe_hold = nil
            self._vt_pe_snap = nil -- 兜底强清: 快照一并作废
            self:refreshInputBar()
        end
    end)
end

-- 触摸选字补提交: 键盘选字经 addChars.func → _vtKeyEventEnd 自动收口发 PTY,
-- 但触摸(onGesture)直接调引擎 tapSelectCandidate → separate 用 raw_method_call
-- 写候选字, 绕过事件边界 —— 汉字只进草稿不发, 表现为"点了没上字, 要再按空格"。
-- 这里把未发草稿尾部一次性发 PTY(逻辑同 _vtKeyEventEnd 行尾提交段)。
-- 上字后延迟 0.5s 补一次 fast 帧, 让 A2 在最终内容上收敛(imebar 二值化后条带
-- 纯黑白, fast 无损)。probe 实证过 ui 洗白治标不治本: 洗白后仍有 imebar fast
-- 把灰阶写回(1/15 花屏), 根治=imebar paintTo 对 vterm 锚定态二值化, 这里回到 fast。
-- 单例延迟 0.5s = 连续上字只在最后一次停顿时补一帧, 打字全程无感。
-- 宿主侧实现: 脏父 dialog 的条带矩形, 重绘时 imebar widget 自然跟画。
function VTermView:_vtScheduleBandWash()
    if self._vt_band_wash_fn then
        UIManager:unschedule(self._vt_band_wash_fn)
    end
    local fn = function()
        self._vt_band_wash_fn = nil
        local rect = self:_vtImeBandRect()
        if rect then
            -- imebar 二值化后条带纯黑白, fast(A2) 无损, 补一帧让 A2 在最终内容收敛。
            UIManager:setDirty(self.parent or self, "fast", rect)
        end
    end
    self._vt_band_wash_fn = fn
    UIManager:scheduleIn(0.5, fn)
end


end

return M
