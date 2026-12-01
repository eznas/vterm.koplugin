--[[--
VTerm 终端会话运行时: PTY 派生 / 读写轮询 / 网格尺寸同步 / dialog 重建重挂 / 关闭。
(插件 UI 入口在 main.lua, 输入与渲染在 vterm_view*.lua)
]]--
local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local GestureRange = require("ui/gesturerange")
local InputDialog = require("ui/widget/inputdialog")
local PTY = require("pty")
local Scrollback = require("scrollback")
local UIManager = require("ui/uimanager")
local VTermFFI = require("vterm_ffi")
local VTermView = require("vterm_view")
local ffi = require("ffi")
local gettext = require("gettext")
local _ = require("vterm_i18n")

local M = {}

-- 从 ButtonTable 按文案(或 id)找按钮: dialog 重建后按钮对象是新的, 调用方
-- 每次传当前 dialog 的 button_table, 不缓存按钮引用(会指向死按钮)。
local function findBtnIn(bt, txt)
    if not bt then return nil end
    local rows = bt.buttons_layout or bt.buttons or {}
    for _, row in ipairs(rows) do
        for _, b in ipairs(row) do
            if type(b) == "table" and (b.text == txt or b.id == txt) then return b end
        end
    end
end

-- PTY 空闲轮询退避阶梯: {连续空读阈值, 该档轮询间隔秒}。有数据立即回 10ms。
-- 真机实测旧斜坡(30/50/120/250/400 次空读)要 ~110s 才到 1s 稳态, 期间
-- ~400 次唤醒; 压缩成 ~12s 到稳态(~60 次唤醒)。只影响远端主动推送的首包
-- 延迟(封顶仍 1s), 交互回显走 _ptyWriteRoundtrip 不经此轮询。嫌首包慢就
-- 调大阈值/缩小步长, 改这一张表即可回拨。
local IDLE_LADDER = {
    { 60, 1.0 },
    { 45, 0.5 },
    { 30, 0.2 },
    { 18, 0.1 },
    { 8,  0.05 },
}

function M.install(VTermPlugin)
-- 特殊功能键区: 长按 ↑/↓ 1s 以上分别发送 PgUp/PgDn, 持续按住则以 5 次/秒 (0.2s 周期) 频率连续发送
function VTermPlugin:_setupArrowHoldRepeat()
    local dlg = self.dialog
    if not dlg or not dlg.button_table then return end
    local function findBtn(txt)
        return findBtnIn(dlg.button_table, txt)
    end

    local function attach(btn, normal_seq, is_up)
        if not btn or btn._vt_hold_attached then return end
        btn._vt_hold_attached = true

        local sendPg = function()
            local v = self.view
            if not v then return end
            if v._vt_sb_mode and v._vt_sb then
                if is_up then v:scrollUp(nil, 5) else v:scrollDown(nil, 5) end
            else
                v:sendBytes(is_up and "\27[5~" or "\27[6~")
            end
        end

        local sendNormal = function()
            if self.view then self.view:sendBytes(normal_seq) end
        end

        -- Shift 挂起时 ↑/↓ 键改为 PgUp/PgDn(用户定稿 2026-11-09:
        -- 真机按钮上抬手/按住均无事件流, 按住连发不可靠 → 连发改绑 Shift+↑/↓)
        local sendKey = function()
            local v = self.view
            if v and v._hasShift and v:_hasShift() then
                sendPg()
            else
                sendNormal()
            end
        end

        if not btn.ges_events then btn.ges_events = {} end
        -- 登记 touch 手势: 每次新按下清空 _sent_pg(长按只发一发语义的兜底——
        -- 真机 hold 后 tap 可能不派发, 下一次 touch 是唯一可靠的会话边界)。
        btn.ges_events.TouchSelectButton = {
            GestureRange:new{ ges = "touch", range = btn.dimen }
        }
        btn.ges_events.VTermBtnPan = {
            GestureRange:new{ ges = "hold_pan" },
            GestureRange:new{ ges = "pan" },
        }
        btn.onVTermBtnPan = function()
            return false -- pan 不消费(长按连发已废, 仅保留手势路由形状)
        end
        btn.onTouchSelectButton = function(s)
            s._sent_pg = false
            return false
        end
        btn.hold_callback = function()
            -- 用户定稿 2026-11-09(终态): 长按↑/↓ = 无条件触发一次 PgUp/PgDn, 无连发。
            -- ⚠️真机(Kindle Voyage)双重事件黑洞(两轮探针实证): ①抬手 hold_release
            -- 不派发; ②按住不动零 pan 噪声 → 按住连发/活动性自杀在按钮上均无可靠
            -- 信号, 唯一安全语义 = 长按只发一发(抬手必然停)。轻点 = 普通方向键
            -- (Shift 挂起时轻点也是 PgUp/PgDn, 走 sendKey)。
            btn._sent_pg = true -- 抬手后 callback 不再补发方向键
            sendPg()
        end
        -- ⚠️Button 内置 HoldReleaseSelectButton 的 GestureRange 带 range=self.dimen:
        -- 抬起点滑出按钮矩形就收不到 release。放开区域, 无副作用。
        local orig_release = btn.onHoldReleaseSelectButton
        btn.onHoldReleaseSelectButton = function(s, ...)
            if orig_release then return orig_release(s, ...) end
            return true
        end
        btn.ges_events.HoldReleaseSelectButton = {
            GestureRange:new{ ges = "hold_release" }
        }

        btn.callback = function()
            if btn._sent_pg then
                btn._sent_pg = false -- 长按已发 PgUp/Dn, 抬手触发 tap 时吞掉
                return
            end
            -- 轻点: Shift 挂起 → PgUp/PgDn; 否则普通方向键
            sendKey()
        end
    end

    attach(findBtn("↑"), "\27[A", true)
    attach(findBtn("↓"), "\27[B", false)
end

-- 新建/重建对话框后把开关按钮引用与 view 回调挂回(两处 startTerminal /
-- _reattachVTerm 逐字重复的块)。按钮对象随 ButtonTable 重建而换, 故只挂当前
-- dlg 的按钮; Ctrl 状态本体存插件单例, 这里只负责视觉复位与唤回通道。
function VTermPlugin:_bindViewButtons(view, dlg)
    self._btn_ctrl = findBtnIn(dlg.button_table, "Ctrl")
    self._btn_arrow = findBtnIn(dlg.button_table, "⇆")
    self._btn_sb = findBtnIn(dlg.button_table, "⇕")
    view._vt_ctrl_btn = self._btn_ctrl -- 供回归套件断言
    view._vt_on_ctrl_used = function()
        self:_setBtnGray(self._btn_ctrl, false) -- 打字消费 Ctrl: 同步按钮灰底复位
        UIManager:setDirty(dlg, "ui")
    end
    view._vt_toggle_cb = function() self:_toggleKeyboardBar() end
end

-- 修饰按钮灰底使能态(与软键盘 Shift 一致: frame.background = LIGHT_GRAY),
-- 按钮文案常显不加*:
function VTermPlugin:_setBtnGray(btn, on)
    if not btn or not btn.frame then return end
    btn.frame.background = on and Blitbuffer.COLOR_LIGHT_GRAY
        or Blitbuffer.COLOR_WHITE
end

-- 终端 IO 状态机挂到 view: 新建会话与 dialog 重建(_reattachVTerm)共用一处。
-- vt/screen/pty/scrollback + 写入回读/尺寸同步回调 —— 漏挂任一项都是
-- "触摸鼠标失效/输入无回显/行数不同步"类真机 bug 的来源(注释里反复强调过)。
function VTermPlugin:_wireViewIO(view)
    view._vt_plugin = self -- Ctrl 挂起等跨实例状态存插件单例
    view.vt = self.vt
    view.screen = self.screen
    view.vt_lib = self.vt_lib
    view.pty = self.pty -- ⚠️漏挂会让触摸鼠标失效(_mouseActive 读 pty.mouse_* 恒 nil)
    view._vt_sb = self._vt_sb
    view._vt_write = function(data) self:_ptyWriteRoundtrip(data) end
    -- 布局切换(条带高度变化)引发 rows 变化时, 视图回调同步网格/PTY 尺寸
    view._vt_resize_cb = function() self:_applyTerminalSize() end
end

function VTermPlugin:startTerminal(session, opts)
    session = session or { type = "local" }

    -- 外部远程节点连接前先检测网络连接状态: 未连接时提示连接 WiFi 并待就绪后回调,
    -- 避免无网络时 dbclient/ssh 立即报错退出导致终端"闪退"
    if session.type == "ssh" and not (opts and opts.reuse) then
        local NetworkMgr = require("ui/network/manager")
        if NetworkMgr:willRerunWhenConnected(function()
            self:startTerminal(session, opts)
        end) then
            return
        end
    end

    -- 上一会话未关先关: 不关会泄漏旧 dialog/pty/vt(dbclient 变僵尸、旧读循环
    -- 永续扫描新 pty 抢字节), 且旧 drain 关闭链会误杀新会话——休眠唤醒后旧
    -- 会话必死, 唤醒后"首连闪退、重进正常"即此缺陷。
    -- 字号等 reuse 重建路径复用现有会话, 不走此分支。
    if not (opts and opts.reuse) and (self.pty or self.dialog) then
        self:closeTerminal()
    end
    self._vt_session = session

    local cmd, args = self.session_mgr:buildLaunchCommand(session)

    -- 统一发送通道: 经 view 的草稿提交规则(IME 安全)后写入 PTY 并回读刷新
    local function sendInput(seq)
        if self.view then
            self.view:sendBytes(seq)
        end
    end

    local title_text = (session.type == "ssh") and (session.name or "SSH") or "VTerm Terminal" -- 标题只显会话名

    -- 构造标准的 InputDialog 按钮表 (由底层 ButtonTable 严格分配触控区域)
    -- 开关状态显示: Button:callback() 不传参、text 也不解析 <u> 标记,
    -- 因此在对话框构造后按文字抓回 Button 引用, 用 btn:setText 换 "*"
    -- 后缀表示激活(纯 ASCII, 任何字体都有)。
    local buttons_layout = {
        {
            {
                text = _("Esc"),
                callback = function() sendInput("\27") end,
            },
            {
                text = "↹", -- Tab
                callback = function() sendInput("\t") end,
            },
            {
                text = "Ctrl", -- 挂起一次性修饰(用掉自动撤销)
                callback = function()
                    if not self.view then return end
                    self._vt_ctrl_pending = not self._vt_ctrl_pending -- 状态存插件单例(跨 view 重建)
                    self:_setBtnGray(self._btn_ctrl, self._vt_ctrl_pending)
                    if self.dialog then UIManager:setDirty(self.dialog, "ui") end
                end,
            },
            {
                -- 软键盘+按钮栏同步收放: 收起后终端网格吃掉两者空间(行数变多),
                -- 收起状态 tap 网格唤回。走 InputDialog:toggleKeyboard 官方重建路径
                -- (布局真正重排); 本按钮必须带 id="keyboard" —— 重建收尾要找它
                -- (inputdialog.lua:715 getButtonById("keyboard"):onUnfocus), 缺了闪退。
                -- 重建会换掉 VTermView 实例, 因此 callback 之后必须 _reattachVTerm。
                id = "keyboard",
                text = "⌨",
                callback = function() self:_toggleKeyboardBar() end,
            },
            {
                text = ":",
                callback = function() sendInput(":") end,
            },
            {
                -- Ctrl 挂起后点 "/" = 在最近触摸格子发单次右键(用户定稿 2026-11-10);
                -- Ctrl 未挂起 = 普通 "/" 字符。
                text = "/",
                callback = function()
                    local v = self.view
                    if v and self._vt_ctrl_pending then
                        if v:sendRightClick() then
                            self._vt_ctrl_pending = false
                            self:_setBtnGray(self._btn_ctrl, false)
                            if self.dialog then UIManager:setDirty(self.dialog, "ui") end
                            return
                        end
                    end
                    sendInput("/")
                end,
            },
            {
                text = "↑",
                callback = function() sendInput("\27[A") end,
            },
            {
                text = "↓",
                callback = function() sendInput("\27[B") end,
            },
            {
                text = "⇆", -- 方向手势开关
                callback = function()
                    local v = self.view
                    if not v then return end
                    v:setArrowGestures(not v._vt_arrows)
                    if self._btn_arrow then
                        self:_setBtnGray(self._btn_arrow, v._vt_arrows)
                        self._btn_arrow:setText("⇆", self._btn_arrow.width)
                    end
                    if self.dialog then UIManager:setDirty(self.dialog, "ui") end
                end,
            },
            {
                text = "⇕", -- 翻页层开关: ⇆关=发远端 PageUp/PageDown, ⇆开=本地历史翻页
                callback = function()
                    local v = self.view
                    if not v then return end
                    v._vt_sb_mode = not v._vt_sb_mode
                    if self._btn_sb then
                        self:_setBtnGray(self._btn_sb, v._vt_sb_mode)
                        self._btn_sb:setText("⇕", self._btn_sb.width)
                    end
                    if self.dialog then UIManager:setDirty(self.dialog, "ui") end
                end,
            },
            {
                text = _("退出"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("结束当前终端会话?"),
                        ok_text = _("结束"),
                        cancel_text = _("取消"),
                        ok_callback = function() self:closeTerminal() end,
                    })
                end,
            },
        }
    }

    -- 键盘输入经 VTermView 的沙箱提交规则处理(IME 安全), 无需额外回调

    -- 1. 唯一实例化 InputDialog：让它创建唯一的 VTermView 实例
    self.dialog = InputDialog:new{
        title = title_text,
        input = "",
        input_type = "string",
        allow_newline = false,
        cursor_at_end = true,
        fullscreen = true,
        condensed = true, -- 网格吃满全宽(去掉两侧 10% 留白),终端列数最大化
        inputtext_class = VTermView,
        buttons = buttons_layout,
    }

    -- 2. 获取真正的单例输入视口组件
    local view = self.dialog._input_widget
    self.view = view
    view._vt_local = (session.type ~= "ssh") -- 本地会话需适配 busybox vi 字节级退格

    -- 切键盘布局(中/日/英)白屏根治(2026-11-21): 原生 setKeyboardLayout 在键盘
    -- 行数变化时经 onKeyboardHeightChanged=InputDialog:reinit 原地重建 _input_widget,
    -- 新 VTermView 的 vt/screen 全 nil → paintTo 白底早退 → 网格全白(必须按标题栏
    -- 全屏键刷回旧 view 才恢复)。这条 reinit 路径不经过 _toggleKeyboardBar/字号重建,
    -- 是唯一漏挂 reattach 的重建路径。hook 进去, reinit 后补挂 vt/screen/pty。
    -- 该 dialog 对象 reinit 时身份不变, hook 只装一次。
    if not rawget(self.dialog, "_vt_hcc_hooked") then
        rawset(self.dialog, "_vt_hcc_hooked", true)
        local orig_hcc = self.dialog.onKeyboardHeightChanged
        self.dialog.onKeyboardHeightChanged = function(dlg, ...)
            if orig_hcc then orig_hcc(dlg, ...) end -- = reinit, 已换新 _input_widget
            self:_reattachVTerm()
        end
    end
    -- 默认态(⇆关)也必须注册基础手势: 否则全新会话里 ⇕ 开启后上下滑无人处理
    -- (以前只有切换过 ⇆ 才会走到 setArrowGestures, 首启默认状态手势全丢)
    view:setArrowGestures(false)

    -- 标题栏电量与时间(可在菜单里关闭): 序号失效旧刷新链后重挂
    self._title_seq = (self._title_seq or 0) + 1
    self:_patchTitleBar()

    -- ButtonTable 把配置表重建成了 Button 对象, 回调又不传参(self.callback()),
    -- 所以这里按文字把按钮引用抓回来, 开关状态才能改显示。
    -- 引用挂在 self 上: dialog:toggleKeyboard 重建后按钮对象是新的,
    -- _reattachVTerm 会重抓, 局部 upvalue 捕获会指向死按钮。
    self:_bindViewButtons(view, self.dialog)
    self:_setupArrowHoldRepeat()

    -- 4. 初始化底层 libvterm 状态机
    -- 字号设置等"仅重建对话框"路径: 终端状态(vt/screen/scrollback/PTY)不重建,
    -- 由 _reattachVTerm 原样挂回新 view 并按新格子尺寸 resize。
    if opts and opts.reuse then
        self:_reattachVTerm()
        UIManager:show(self.dialog)
        self.dialog:onShowKeyboard(true)
        return
    end
    local vt, screen = VTermFFI.newTerminal(self.vt_lib, view.rows, view.cols)
    self.vt = vt
    self.screen = screen

    -- 5. 挂接 damage 脏矩形与光标更新
    self._damage_cb = ffi.cast("damage_flat_fn", function(start_row, end_row, start_col, end_col, user)
        if self.view then
            self.view:setDirtyRegion(start_row, end_row)
        end
        return 1
    end)
    self._movecursor_cb = ffi.cast("movecursor_flat_fn", function(row, col, old_row, old_col, visible, user)
        if self.view then
            -- 不脏整行: 只刷新旧光标格窄条(墨水屏防频闪, 见 vterm_view.cursorMoved)
            self.view:cursorMoved(old_row, old_col, row, col)
        end
        return 1
    end)

    self._bridge_cb = ffi.new("VTermBridgeCallbacks")
    self._bridge_cb.damage = self._damage_cb
    self._bridge_cb.movecursor = self._movecursor_cb
    self._bridge_cb.bell = nil
    self._bridge_cb.user = nil
    self.vt_lib.vterm_bridge_set_callbacks(screen, self._bridge_cb)

    -- 5b. 本地滚动历史(↑/↓ 在 Scrollback 开关打开时翻历史)
    -- 注意 vterm_bridge_set_scrollhooks 会重设整张 callbacks 表, 所以它必须
    -- 在 set_callbacks 之后调用, 且内部会一并挂回 damage/movecursor。
    -- 对象挂 self 上: dialog 重建后 _reattachVTerm 原样重挂(cols 不变, 栈不受行数影响)。
    self._vt_sb = Scrollback.new(self.vt_lib, vt, screen, view.rows, view.cols,
        G_reader_settings:readSetting("vterm_sb_lines")):install()

    -- 6. 派生 PTY 子进程
    local cur_path = os.getenv("PATH") or "/bin:/usr/bin"
    -- self.path 在部分 KOReader 版本是相对安装目录的(如 "plugins/xxx.koplugin")
    -- → PATH 相对项只在 /mnt/us/koreader 下能解析, cd 别处后 vim 等全部
    -- "not found"(editor.kind 标记也会写错位置)。会话 env 必须用绝对路径。
    local plugin_abs = self.path
    if plugin_abs:sub(1, 1) ~= "/" then
        local lfs = require("libs/libkoreader-lfs")
        plugin_abs = (lfs.currentdir() .. "/" .. plugin_abs):gsub("/%./", "/")
    end
    local plugin_bin = plugin_abs .. "/bin"
    local locale_dir = plugin_abs .. "/locale"
    local env_vars = {
        PLUGIN_DIR = plugin_abs,
        PATH = plugin_bin .. ":" .. cur_path,
        -- LOCPATH 指向插件自带的编译产物(Kindle 系统无任何 UTF-8 locale,
        -- bash readline 无多字节模式 → 中文按字节处理: 回显 ?、退格撕裂)。
        -- locale/zh_CN.utf8 由 localedef 在设备上编译一次(见 ensureLocale)。
        LOCPATH = locale_dir,
        LANG = "zh_CN.utf8",
        LC_ALL = "zh_CN.utf8",
        TERM = "xterm-256color",
        -- Kindle 系统 terminfo 无 xterm 系列 → clear/less/tput 等报
        -- "unknown terminal type"; 插件自带编译条目(terminfo/x/),
        -- TERMINFO 指过去即可。远程会话不受影响(远端用自己的库)。
        TERMINFO = plugin_abs .. "/terminfo",
        -- [V] 为 pty.lua 行模式检测标记(回车失效/提示符激活, 区分 shell 行与 vi 全屏态)
        PS1 = "\\w [V]\\$ ",
    }

    local pty = PTY.new()
    pty.is_local = (session.type ~= "ssh") -- 标记本地会话，开启内核回显精准去问号
    -- 编辑器退格语义: bin/vim(bin/vi) 包装启动时写 editor.kind —
    -- "wide"=字符级(utf8 vim, 1 个退格删 1 字), "byte"/缺省=字节级
    -- (busybox vi, 每字节 1 个退格)。运行时探测不可靠(movecursor 被
    -- bridge 合并、回显结构因程序而异), 包装身份最确定。
    -- ⚠️此处不读快照: 文件在编辑器启动时才写, spawn 时读必过期(首会话先跑
    -- vim = nil → 误判字节级)。消费点经 PTY:editorByteLevel() 实时读。
    if pty.is_local then
        pty.editor_kind_path = self.path .. "/bin/editor.kind"
    end
    local ok, pid = pty:spawn(cmd, args, view.rows, view.cols, env_vars)
    if not ok then
        print("[VTerm] Failed to spawn PTY: " .. tostring(pid))
        return
    end
    self.pty = pty
    view.pty = pty
    self._vt_local_session = (session.type ~= "ssh")

    -- 原生 shell 透传: 本地会话解析到插件 Unicode busybox(见
    -- buildLaunchCommand 的 ARM 升级)时, 行编辑回显已是真 UTF-8 且宽列正确,
    -- pty 侧全部抑制/翻译/还原层关闭。插件目录放 native.off 可强制回退旧路径。
    if pty.is_local and cmd and cmd:find("/bin/busybox$", 1, false) then
        local noff = io.open(self.path .. "/native.off", "r")
        if noff then
            noff:close()
        else
            pty.native_shell = true
        end
    end

    -- 记录子进程 pid: 异常退出(KOReader 崩溃)后由 init 收割(见 reapStale)
    do
        local pf = io.open(self.path .. "/terminal.pid", "w")
        if pf then pf:write(tostring(pid)) pf:close() end
    end

    -- 本地 shell: 注入 ls UTF-8 包装(Kindle busybox ls 编译未开 Unicode,
    -- 会把中文文件名显示为 ?; ls_utf8.sh 用 find 原样输出字节替代)
    -- 必须在 shell 打出首个提示符之后再写: bash 就绪前写入的字节由 tty
    -- 回显, 真机上会看到整屏重复的 source 行且命令不执行(模拟器启动快,
    -- 一直没暴露)。
    -- native 透传时 shell 就是插件 busybox: bin/ls 包装(Unicode ls)经 PATH
    -- 直接生效, 无需再注入 ls_utf8.sh。
    if session.type ~= "ssh" and not (self.pty and self.pty.native_shell) then
        -- 真机 /bin/sh 是 busybox, 没有 source 内建(旧代码在真机上整行回显且
        -- 不执行), 因此用 POSIX 的 `.`。
        -- 必须拆成两条短命令: 真机 bash 对超过一屏宽的行会在 readline 里
        -- 反复折行重绘, 屏幕上留下十几行同样的命令副本(命令本身只执行一次,
        -- 见 echo.log)。先建软链, 提示符回来后再点号加载。
        local sh = self.path .. "/bin/ls_utf8.sh"
        -- 该包装只打包在真机(Kindle)插件里; 模拟器/未带此文件的部署直接跳过,
        -- 否则 ln 建出指向空目标的软链、`. /tmp/vt_ls` 报「没有那个文件或目录」。
        local shf = io.open(sh, "r")
        if shf then
            shf:close()
            if sh:find("^/") then
                self._vt_shortcut_cmd = 'ln -sf "' .. sh .. '" /tmp/vt_ls'
            else
                -- self.path 是相对的("plugins/vterm.koplugin"), 用 $PWD 拼绝对路径
                self._vt_shortcut_cmd = 'ln -sf "$PWD/' .. sh .. '" /tmp/vt_ls'
            end
            local step = 0
            local function injectWhenReady()
                if not self.pty then return end
                if not self.pty:lineActive() and step < 40 then
                    step = step + 1
                    UIManager:scheduleIn(0.1, injectWhenReady)
                    return
                end
                self.pty:write(self._vt_shortcut_cmd .. "\n")
                UIManager:scheduleIn(0.6, function()
                    if self.pty then self.pty:write(". /tmp/vt_ls\n") end
                end)
            end
            UIManager:scheduleIn(0.1, injectWhenReady)
        end
    end

    -- 终端 IO 状态机挂到 view(与 dialog 重建路径共用 _wireViewIO)
    self:_wireViewIO(view)
    self._vt_grid_dims = { rows = view.rows, cols = view.cols }

    -- 7. 显示终端对话框并唤起键盘
    UIManager:show(self.dialog)
    self.dialog:onShowKeyboard(true)
    -- 键盘首绘兜底: PTY 首批输出的局部 fast 刷新可能与键盘初次绘制抢刷,
    -- 左上角会残留未刷区域(切布局才恢复)。1s 后全屏刷新一次补全。
    UIManager:scheduleIn(1, function()
        if self.dialog then UIManager:setDirty(self.dialog, "full") end
    end)

    -- 8. 启动后台 PTY 输出轮询
    self:schedulePtyRead()
end

function VTermPlugin:schedulePtyRead()
    local gen = self._vt_read_gen or 0
    if not self.pty or not self.pty:isAlive() then
        -- shell 已退出(用户敲 exit / SSH 断开): 同步排干全部尾部输出后立即关闭。
        -- 插件无重连逻辑, 旧行为是静默卡屏。
        -- ⚠️ 旧版 scheduleIn(0.3, closeTerminal) 关的是 0.3s 后"当时的"
        -- self.pty/dialog: 休眠唤醒后旧会话死亡挂起该定时器, 用户随即点会话
        -- 开新终端 → 定时器误杀新会话(终端一闪即关=唤醒后首连"闪退"根因)。
        -- 子进程已死不再产生新输出, 死循环读到 nil/空即排干, 无需延时。
        while self.pty do
            local chunk = self.pty:read()
            if not chunk or #chunk == 0 then break end
            self:_feedVterm(chunk)
        end
        self:closeTerminal()
        -- 断线告知(2026-11-21): keepalive 探测失败后 dbclient 自动退出走到这里
        -- (或远端 exit)。静默关闭在墨水屏上 = 一瞬白屏后回文件管理器, 用户以为
        -- KOReader 坏了(219 实证)。closeTerminal 后弹, 会话态已清, UI 在 FM 层。
        pcall(function()
            local InfoMessage = require("ui/widget/infomessage")
            UIManager:show(InfoMessage:new{
                text = gettext("连接已断开（SSH 超时/远端退出），可重新连接会话"),
                timeout = 3,
            })
        end)
        return
    end

    local chunk = self.pty:read()
    if chunk and #chunk > 0 then
        self._vt_idle_reads = 0
        self:_feedVterm(chunk)
    else
        self._vt_idle_reads = (self._vt_idle_reads or 0) + 1
    end

    -- 空闲退避省电(指数): 有数据 10ms; 空读越多间隔越大, 1s 封顶。
    -- 交互回显走 _ptyWriteRoundtrip 不经此轮询, 退避只影响远端主动推送的
    -- 首包延迟(封顶 1s 无感)。阶梯表见文件头 IDLE_LADDER, 一行即可回拨。
    local idle = self._vt_idle_reads or 0
    local delay = 0.01
    for _, step in ipairs(IDLE_LADDER) do
        if idle > step[1] then delay = step[2] break end
    end
    UIManager:scheduleIn(delay, function()
        -- 会话已被关闭/替换(_vt_read_gen 前进)时不得再武装: 否则旧循环读到
        -- 的是新会话的 pty, 双消费者抢字节(流错乱)且死亡时双重触发关闭链
        if (self._vt_read_gen or 0) == gen then self:schedulePtyRead() end
    end)
end

-- 绝对列坐标换算: busybox vi 按**字节**计列(一个汉字 = 3 列), 而 libvterm 一个
-- 汉字占 2 格 → 它每打完一个字就发 `ESC[r;cH` 把光标挪到"字节列", 屏幕上
-- 表现为每个汉字后多出一格空格(甚至整行内容被推出屏外)。
-- 做法 = 重放式影子模型: 逐字节跟踪 vi 逻辑里的"字节列/显示列", 遇到纯 CUP
-- 序列(ESC[r;cH)时按 显示列 = 字节列 - 本行已走过的宽字数 改写列号。
-- 只在本地会话 + 非 shell 行(vi 等全屏应用)启用; 其它序列原样透传。
-- 行状态在 CR / 换行 / 清屏 / 切备用屏时重置。

local WIDE_SLACK = 6 -- 宽字判定窗口上限(够覆盖 emoji 序列)

function VTermPlugin:_resetColModel(row)
    self._col_row = row      -- 当前跟踪的行(0 起; -1 = 未知)
    self._col_byte = 0       -- 该行 vi 逻辑字节列
    self._col_wide = 0       -- 该行已走过的宽字符数
end

-- 把 chunk 里的 CUP 列号从"字节列"换算成"显示列"
function VTermPlugin:_fixByteColumns(chunk)
    local out = {}
    local pos, len = 1, #chunk
    local state = self.vt_lib.vterm_obtain_state(self.vt)
    local cur = ffi.new("VTermPos")
    self.vt_lib.vterm_state_get_cursorpos(state, cur)
    if self._col_row ~= cur.row then
        -- 行不同步(被别的路径移动过): 以 libvterm 当前光标为准重新对齐
        self._col_row = cur.row
        self._col_byte = cur.col
        self._col_wide = 0
    end
    while pos <= len do
        local b = chunk:byte(pos)
        if b == 27 then
            local s_start = pos
            local e = pos + 2
            while e <= len do
                local cb = chunk:byte(e)
                if cb >= 0x40 and cb <= 0x7E then break end
                e = e + 1
            end
            if e > len then
                self._csi_carry = chunk:sub(s_start)
                break
            end
            local params, final = chunk:sub(s_start + 2, e - 1), chunk:sub(e, e)
            local row_s, col_s = params:match("^(%d*);(%d*)$")
            if final == "H" and row_s then
                local row = tonumber(row_s) or 1
                local col = tonumber(col_s) or 1
                if row - 1 ~= self._col_row then
                    self._col_row = row - 1
                    self._col_wide = 0
                end
                local newcol = math.max(1, col - self._col_wide)
                self._col_byte = col - 1
                out[#out + 1] = string.format(string.char(27) .. "[%d;%dH", row, newcol)
            else
                out[#out + 1] = chunk:sub(s_start, e)
            end
            pos = e + 1
        elseif b == 13 then
            self._col_byte, self._col_wide = 0, 0
            out[#out + 1] = string.char(b)
            pos = pos + 1
        elseif b == 10 then
            self._col_row = self._col_row + 1
            self._col_byte, self._col_wide = 0, 0
            out[#out + 1] = string.char(b)
            pos = pos + 1
        elseif b == 8 then
            self._col_byte = math.max(0, self._col_byte - 1)
            out[#out + 1] = string.char(b)
            pos = pos + 1
        elseif b < 32 then
            out[#out + 1] = string.char(b) -- 其它控制字符不影响列模型
            pos = pos + 1
        else
            -- 可见字符: 按字节推进逻辑列, 识别整字后统计是否宽字符
            local blen = 1
            if b >= 0xF0 then blen = 4
            elseif b >= 0xE0 then blen = 3
            elseif b >= 0xC0 then blen = 2 end
            if pos + blen - 1 <= len then
                if blen > 1 then
                    self._col_wide = self._col_wide + 1
                end
                self._col_byte = self._col_byte + blen
                out[#out + 1] = chunk:sub(pos, pos + blen - 1)
                pos = pos + blen
            else
                out[#out + 1] = chunk:sub(pos)
                break
            end
        end
    end
    return table.concat(out)
end

-- 喂入 libvterm: 本地全屏应用先做列坐标换算, 其余原样。
-- 字节列→显示列换算只为字节级编辑器(busybox vi: 光标序列按 UTF-8 字节数
-- 前进); 宽字符编辑器(探测 byte_level_editor=false, 如 utf8 vim)发的已是
-- 显示列, 再换算会把 [1;7H 压小 → [K 清掉半行汉字(现象: vim 内删 1 个
-- 汉字, 屏上前面的字也消失)。未探测(纯 ASCII 流)时维持旧行为(无害)。
function VTermPlugin:_feedVterm(chunk)
    if self._vt_local_session and self.pty and not self.pty:lineActive()
        and self.pty:editorByteLevel() ~= false then
        local carried = self._csi_carry
        self._csi_carry = nil
        if carried then chunk = carried .. chunk end
        chunk = self:_fixByteColumns(chunk)
    else
        self._csi_carry = nil
    end
    if #chunk > 0 then
        self.vt_lib.vterm_input_write(self.vt, chunk, #chunk)
        self.vt_lib.vterm_screen_flush_damage(self.screen)
    end
end

-- PTY 写入 + 立即回读刷新闭环(由 view 的输入提交规则触发)
function VTermPlugin:_ptyWriteRoundtrip(data)
    if not self.pty then return end
    -- 影子行合成全在 pty 写侧数据驱动(写入字节即 shell 实收字节), 视图无需同步
    self.pty:write(data)
    local chunk = self.pty:read()
    if chunk and #chunk > 0 then
        self:_feedVterm(chunk)
    end
end

-- 字号热切换: 只重建对话框(新字形度量→新 rows/cols), PTY/vt 会话原样保留
function VTermPlugin:_changeFontSize(size)
    G_reader_settings:saveSetting("vterm_font_size", size)
    if not self.dialog then return end -- 终端未开: 下次打开生效
    local oldv = self.view
    self._vt_prev_grid = oldv and { rows = oldv.rows, cols = oldv.cols }
    UIManager:close(self.dialog)
    self.dialog = nil
    self.view = nil
    self:startTerminal(self._vt_session, { reuse = true })
end

-- ⌨ 软键盘+按钮栏同步收放: 走 InputDialog:toggleKeyboard 官方重建路径
-- (布局真正重排, 键盘/按钮栏空间让给终端网格), 重建后必须重挂终端状态。
function VTermPlugin:_toggleKeyboardBar()
    if not self.dialog then return end
    self.dialog:toggleKeyboard()
    self:_reattachVTerm()
end

-- dialog:toggleKeyboard/reinit 会重建整棵对话框树: 新 VTermView 实例、新
-- ButtonTable、新 VirtualKeyboard。把现有 vt/screen/scrollback/PTY 重新挂上,
-- 行数变化时 resize 终端(TIOCSWINSZ → SIGWINCH → shell 感知新尺寸)。
function VTermPlugin:_reattachVTerm()
    local dlg = self.dialog
    local view = dlg and dlg._input_widget
    if not view or not self.vt then return end
    local old = self.view
    self.view = view
    view._vt_local = (old and old._vt_local) or true
    view._vt_collapsed = not dlg.keyboard_visible

    -- 按钮引用重抓(ButtonTable 重建了, 旧引用是死按钮)
    self:_bindViewButtons(view, dlg)
    self:_setupArrowHoldRepeat()

    -- 终端状态机与 IO 闭环挂到新 view(仍是同一个 vt/screen/PTY/scrollback)
    self:_wireViewIO(view)
    view._vt_sb_mode = (old and old._vt_sb_mode) or false
    -- Ctrl 挂起状态已迁到插件单例(self._vt_ctrl_pending), view 侧经 _vt_plugin 读写
    view._vt_shift_mode = (old and (old._vt_shift_mode or (old.keyboard and old.keyboard.shiftmode))) or false
    if view.keyboard and not view._vt_collapsed and view._vt_shift_mode then
        view.keyboard.shiftmode = true
        if view.keyboard.initLayer then view.keyboard:initLayer() end
    end
    self:_patchTitleBar() -- toggleKeyboard 重建了 title_bar, 重挂时间/电量

    -- ⌨ 收起手术: 摘掉 vgroup 尾部的按钮栏容器, 空间让给终端网格。
    -- (toggleKeyboard 官方重建只重排键盘, 按钮栏是 init 的固定部分;
    --  不能用空 buttons 重建 — 715 行 getButtonById("keyboard") 会崩。)
    -- 手术改 rows 后与键盘 delta 合并成一次 resize。
    if view._vt_collapsed then
        -- 收键盘：候选条带位一并归零（否则新 view 仍按全高 bar_h 在分配区底部
        -- 画白底+细线，叠加已 unmount 的 widget 残影 = 屏幕下方残留一条"字条"）。
        view._vt_bar_visible = false
        if view._vt_setBarVisible then view:_vt_setBarVisible(false) end
        if view._vt_releaseImebar then view:_vt_releaseImebar() end
        local vg = dlg.vgroup
        local tail = vg and vg[#vg]
        if tail and tail ~= self._btns_container then
            self._btns_container = tail
            self._btns_h = tail:getSize().h
            table.remove(vg)
            view._vt_extra_h = self._btns_h
            -- 容器同步扩高: 包住 view 的 CenterContainer 的 dimen 在 init 时
            -- 按未扩高的 getSize() 定死; 若只虚增 view:getSize(), 容器会把
            -- 变高的子 widget 居中上移 extra/2 像素 → 网格顶部越界压进标题栏
            -- (字号小/行多时明显)。容器长到同高后居中偏移归零。
            local cont = vg[3] -- [1]=title_bar [2]=span [3]=view 容器
            if cont and cont[1] == view and cont.dimen then
                cont.dimen.h = cont.dimen.h + view._vt_extra_h
            end
            -- 收起手术: 原按钮栏空间并入网格(公式与 init/条带收放共用)
            view:_vtRecomputeRows(view._vt_extra_h)
            -- ⚠️ VerticalGroup 的 _size/_offsets 是布局缓存, 结构变更后必须
            -- resetLayout, 否则 paintTo 用旧 offsets → 条目错位 → 51 行 nil 崩。
            vg:resetLayout()
        end
        -- 垫底: 手术后 frame 高度变矮, 居中/露底会留下旧帧残影 —— 给 vgroup
        -- 尾部垫一个 span 让 FrameContainer 白背景重新铺满全屏, 盖掉一切旧帧。
        local Screen = Device.screen
        local remain = Screen:getHeight() - vg:getSize().h
        if remain > 0 then
            local VerticalSpan = require("ui/widget/verticalspan")
            self._vt_filler = VerticalSpan:new{ width = Screen:getWidth(), height = remain }
            table.insert(vg, self._vt_filler)
            vg:resetLayout()
        end
    else
        self._btns_container = nil
        self._btns_h = nil
        -- 展开键盘：恢复候选条带位（新 view 重新 mount 辣条 widget 到这条带位）。
        view._vt_bar_visible = true
        if view._vt_setBarVisible then view:_vt_setBarVisible(true) end
        if view._vt_tryImebar then view:_vt_tryImebar() end -- 恢复 want，paintTo 会重 mount
    end

    -- 方向手势开关状态延续(注册到新 view 的 ges_events); 关也要注册——
    -- 上下滑(↑/↓ 或 PgUp/PgDn)的 swipe/pan 处理器在 ⇆关分支里
    view._vt_arrows = (old and old._vt_arrows) or false
    view:setArrowGestures(view._vt_arrows)

    -- 开关按钮显示状态恢复
    if self._btn_arrow then
    self:_setBtnGray(self._btn_arrow, view._vt_arrows) -- 灰底使能态(与 Shift 一致)
        self._btn_arrow:setText("⇆", self._btn_arrow.width)
    end
    if self._btn_sb then
    self:_setBtnGray(self._btn_sb, view._vt_sb_mode) -- 灰底使能态(与 Shift 一致)
        self._btn_sb:setText("⇕", self._btn_sb.width)
    end
    self:_setBtnGray(self._btn_ctrl, self._vt_ctrl_pending) -- 灰底使能态(与 Shift 一致)
    if self._btn_ctrl then self._btn_ctrl:setText("Ctrl", self._btn_ctrl.width) end

    -- 行数/列数变化 → resize 终端 + 通知 PTY(内核给前台进程组发 SIGWINCH)。
    -- _vt_prev_grid: 字号重建路径里 old==view(同实例), 须用重建前的网格尺寸比。
    local prev = self._vt_prev_grid or old
    self._vt_prev_grid = nil
    self:_applyTerminalSize(prev)

    UIManager:setDirty(dlg, "full")
end

-- 网格尺寸同步(libvterm 网格 + PTY winsize + scrollback):
-- 布局切换/字号重建/键盘收放共用; prev_grid 缺省用上次已应用尺寸快照。
function VTermPlugin:_applyTerminalSize(prev_grid, view)
    view = view or self.view
    if not view or view ~= self.view or not self.vt or not self.vt_lib then return end
    local prev = prev_grid or self._vt_grid_dims
    self._vt_grid_dims = { rows = view.rows, cols = view.cols }
    if prev and view.rows == prev.rows and view.cols == prev.cols then return end
    self.vt_lib.vterm_set_size(self.vt, view.rows, view.cols)
    if self.pty then self.pty:setWindowSize(view.rows, view.cols) end
    -- cols 变了: 历史行是按旧列数分配的 cell 数组, 宽度混用会越界读, 清空重开
    if prev and view.cols ~= prev.cols and self._vt_sb then
        self._vt_sb:reset(view.rows, view.cols)
    end
    view:setDirtyRegion(0, view.rows - 1)
end

function VTermPlugin:closeTerminal()
    os.remove(self.path .. "/terminal.pid")
    -- 标题栏时间/电量刷新链失效(下次 startTerminal 重新起链)
    self._title_seq = (self._title_seq or 0) + 1
    self._title_info = nil
    self._title_tick_pending = false
    -- 读循环令牌前进: 挂起的 schedulePtyRead 定时器下次 tick 自行消亡
    self._vt_read_gen = (self._vt_read_gen or 0) + 1
    if self.pty then
        self.pty:close()
        self.pty = nil
    end
    if self.vt then
        -- 释放前摘掉 view 引用: 防止任何残余重绘(paintTo 走 view.vt)踩到
        -- 已 free 的 vterm(UAF 硬崩溃)
        if self.view then
            self.view.vt = nil
            self.view.screen = nil
        end
        self.vt_lib.vterm_free(self.vt)
        self.vt = nil
        self.screen = nil
    end
    if self.dialog then
        UIManager:close(self.dialog)
        self.dialog = nil
    end
    -- 注销拼音辣条候选出口: 否则引擎增强门控残留, 之后系统输入框的
    -- inline_code 会被卡在开/关错误状态(view 已销毁, sink 无人再刷新)。
    if self.view then self.view:_vt_releaseImebar() end
    self.view = nil
end

end

return M
