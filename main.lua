local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local PTY = require("pty")
local Scrollback = require("scrollback")
local SessionMgr = require("session_mgr")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local VTermFFI = require("vterm_ffi")
local VTermView = require("vterm_view")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local gettext = require("gettext")
local time = require("ui/time")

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

-- 轻量双语: 文案原文即中文; KOReader 界面语言非 zh* 时自动切英文对照表
-- (中文走 gettext 原样返回; 每次调用现读语言, 菜单重建即切换, 无需重启)
local EN_STRS = {
    ["VTerm 增强终端 (PuTTY)"] = "VTerm Enhanced Terminal (PuTTY)",
    ["打开 VTerm 终端"] = "Open VTerm Terminal",
    ["本地 Shell"] = "Local Shell",
    ["关于"] = "About",
    ["VTerm 增强终端"] = "VTerm Enhanced Terminal",
    ["增强终端，支持中文、Vim 等！"] = "An enhanced terminal, support Chinese, Vim and more!",
    ["提示: 点标题栏任意位置可整屏刷新清残影。"] = "Tip: Tap anywhere on the title bar to refresh screen.",
    ["+ 新建远程 SSH 会话"] = "+ New Remote SSH Session",
    ["新建远程 SSH 会话 (类似 PuTTY)"] = "New Remote SSH Session (PuTTY-like)",
    ["⚙ 设置"] = "⚙ Settings",
    ["已存会话 (长按编辑)"] = "Saved Sessions (hold to edit)",
    ["终端设置"] = "Terminal Settings",
    ["字体大小"] = "Font Size",
    ["历史行数"] = "Scrollback Lines",
    ["恢复默认"] = "Restore Defaults",
    ["应用"] = "Apply",
    ["取消"] = "Cancel",
    ["保留"] = "Keep",
    ["删除"] = "Delete",
    ["另存为"] = "Save As",
    ["退出"] = "Exit",
    ["结束"] = "End",
    ["Esc"] = "Esc",
    [" ?"] = " ?",
    ["标题栏显示电量与时间"] = "Battery & clock in title bar",
    ["帮助文档需另行安装: 从 GitHub Releases 下载 vimruntime.zip 解压到插件目录。"] =
        "Help docs are optional: download vimruntime.zip from GitHub Releases and extract it into the plugin folder.",
    ["会话名称 (如: 我的VPS/Termux)"] = "Session name (e.g. my VPS/Termux)",
    ["主机 IP 或域名"] = "Host IP or domain",
    ["端口号 (默认 22)"] = "Port (default 22)",
    ["用户名 (如: root / ubuntu)"] = "Username (e.g. root / ubuntu)",
    ["私钥路径 (选填,留空则密码认证)"] = "Private key path (optional; empty = password)",
    ["保存连接"] = "Save Connection",
    ["已存会话"] = "Saved Sessions",
    ["删除会话配置: "] = "Delete session config: ",
    ["编辑会话: "] = "Edit session: ",
    ["已删除: "] = "Deleted: ",
    ["已另存为: "] = "Saved as: ",
    ["结束当前终端会话?"] = "End current terminal session?",
}
local function _isZhUi()
    local ok, lang = pcall(function()
        return rawget(_G, "G_reader_settings") and G_reader_settings:readSetting("language")
    end)
    if not ok or not lang then return true end -- 无配置(模拟器/测试)默认中文原文
    return lang:find("^zh") ~= nil
end
local _ = function(s)
    if _isZhUi() then return gettext(s) end
    return EN_STRS[s] or s
end
local VTERM_VERSION = "v1.5.10" -- "关于"弹窗展示
local ffi = require("ffi")

local VTermPlugin = WidgetContainer:extend{
    name = "vterm",
    pty = nil,
    vt = nil,
    screen = nil,
    vt_lib = nil,
    view = nil,
    dialog = nil,
    session_mgr = nil,
    _vt_ctrl_pending = false, -- Ctrl 挂起状态: 存插件单例(view 实例随 dialog 重建分叉, 真机实证)
}

function VTermPlugin:init()
    -- KOReader ReaderUI 创建书内插件实例时, 按"阅读器插件公共约定"注入
    -- dialog = ReaderUI.dialog(self 兜底, readerui.lua:126) 与
    -- view = ReaderUI.view(ReaderView 文档视图)。vterm 的终端状态字段恰好
    -- 撞名: 书内实例的 self.dialog 因此恒非空 → startTerminal 的"旧会话未关
    -- 先关"分支误触发, closeTerminal 对 ReaderView 调 _vt_releaseImebar →
    -- 方法不存在 → 整进程崩溃(2026-11-21 219 两次闪退根因)。vterm 从不读
    -- ui.dialog/ui.view, 会话状态只由 startTerminal/closeTerminal 管理,
    -- 构造时剥掉注入, FM/Reader 两实例从一致的空状态起步。
    self.dialog = nil
    self.view = nil
    self.pty = nil
    self.vt_lib = VTermFFI.load(self.path)
    self.session_mgr = SessionMgr.new(self.path .. "/sessions.json", self.path)
    self:ensureLocale() -- 首次启动编译 UTF-8 locale(后台一次, 失败无碍)

    -- 收割上次异常退出残留的 shell(KOReader 崩溃时 closeTerminal 没跑,
    -- 僵尸 shell 会一直占着 PTY/终端)
    pcall(function()
        local f = io.open(self.path .. "/terminal.pid", "r")
        if not f then return end
        local pid = tonumber(f:read("*l"))
        f:close()
        if pid and PTY.reapStale(pid) then
            print("[VTerm] reaped stale shell pid " .. pid)
        end
        os.remove(self.path .. "/terminal.pid")
    end)

    -- 1. 注册主菜单 (文件管理器主界面)
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    -- 2. 注册阅读器菜单 (看书时在顶部工具菜单中也能唤起)
    if self.view and self.view.menu then
        self.view.menu:registerToMainMenu(self)
    end

    -- 3. 注册 Dispatcher 快捷动作 (支持手势一键呼出)
    if Dispatcher and Dispatcher.registerAction then
        Dispatcher:registerAction("vterm_open_terminal", {
            category = "none",
            event = "OpenVTerm",
            title = _("打开 VTerm 终端"),
            general = true,
        })
    end

    -- 4. 模拟器自动化测试钩子 (真机环境变量不存在, 不受影响)
    -- =1: 启动后自动开终端; =2: zh_CN 拼音 IME 回归(组词→回车提交→CJK 回显);
    -- =3: vim 中文全流程(vim 打开→zh 组词提交 你好→:wq 落盘)
    -- =4: 中英输入/删除组合回归套件(真机全链路, 断言落盘 autotest.log)
    -- =8: 快捷栏改版回归(按钮条组成/Ctrl 下划线/方向手势开关/Scrollback 翻看)
    local autotest = os.getenv("VTERM_AUTOTEST")
    -- 真机无人值守测试开关: 插件目录放 imetest.on → 启动后自动跑 IME-vim 用例
    -- (真机 KUAL 启动无法注入环境变量; 测完删除该文件即恢复正常)
    if not autotest then
        local ff = io.open(self.path .. "/imetest.on", "r")
        if ff then
            -- 文件内容写模式号(如 "4"), 空文件默认 12; 套件收尾自动删除
            local m = ff:read("*a") or ""
            ff:close()
            autotest = m:match("^%s*(%d+)%s*$") or "12"
        end
    end
    if autotest == "1" or autotest == "2" or autotest == "3" or autotest == "4"
        or autotest == "5" or autotest == "6" or autotest == "7" or autotest == "8"
        or autotest == "9" or autotest == "10" or autotest == "11" or autotest == "12"
        or autotest == "13" or autotest == "14" or autotest == "15" or autotest == "16"
        or autotest == "17" or autotest == "19" or autotest == "20" or autotest == "21" then
        if autotest == "2" or autotest == "11" or autotest == "14" or autotest == "16" or autotest == "17" then
            G_reader_settings:saveSetting("keyboard_layout", "zh_CN")
        end
        if autotest == "4" or autotest == "5" or autotest == "12" or autotest == "13"
            or autotest == "15" then
            G_reader_settings:saveSetting("keyboard_layout", "en") -- 直接 addChars 注入中文
        end
        UIManager:scheduleIn(3, function()
            if autotest == "4" or autotest == "5" then
                -- 用 sessions.json 第一个会话(与用户真实会话一致的 cmd/args)
                local sessions = self.session_mgr:list()
                self:startTerminal(#sessions > 0 and sessions[1] or { type = "local" })
            else
                self:startTerminal({ type = "local" })
            end
        end)
    end
    if autotest == "4" then
        self:_runComboSuite()
    end
    if autotest == "11" then
        self:_runLayoutSwitchSuite()
    end
    if autotest == "5" then
        self:_runVimSuite()
    end
    if autotest == "12" then
        self:_runImeVimSuite()
    end
    if autotest == "13" then
        self:_runVimWrapSuite()
    end
    if autotest == "14" then
        self:_runImebarAnchorSuite()
    end
    if autotest == "15" then
        self:_runVimBandSuite()
    end
    if autotest == "16" then
        self:_runVimZhDirectSuite()
    end
    if autotest == "17" then
        self:_runSpaceSelectSuite()
    end
    if autotest == "19" then
        self:_runBurstShotSuite()
    end
    if autotest == "21" then
        self:_runStateProbeSuite()
    end
    if autotest == "20" then
        -- 自测模式: 自动开 sessions[1](Termux SSH, 慢回显 ~150ms), 连拍 bb
        -- 覆盖「nihao 空格上屏 → 空格」全过程。逐键走 addChars(func 包装路径,
        -- 与真实键盘等价)。连拍 8-20s 覆盖 10-14s 的注入时刻。
        G_reader_settings:saveSetting("keyboard_layout", "zh_CN")
        UIManager:scheduleIn(3, function()
            local sessions = self.session_mgr:list()
            self:startTerminal(#sessions > 0 and sessions[1] or { type = "local" })
        end)
        local n = 0
        local function snap20()
            n = n + 1
            pcall(function()
                Device.screen:shot(self.path .. "/frames/f_" .. string.format("%03d", n) .. ".png")
            end)
        end
        pcall(function() require("libs/libkoreader-lfs").mkdir(self.path .. "/frames") end)
        os.execute("rm -f " .. self.path .. "/frames/*.png 2>/dev/null")
        for i = 1, 80 do
            UIManager:scheduleIn(8 + 0.15 * i, snap20)
        end
        -- 注入: 逐键 n i h a o + 空格(选字) + 空格(跳两格复现)
        local keys = { {10.0,"n"},{10.5,"i"},{11.0,"h"},{11.5,"a"},{12.0,"o"},
                       {12.8," "},{14.0," "} }
        for _, k in ipairs(keys) do
            UIManager:scheduleIn(k[1], function()
                if self.view then self.view:addChars(k[2]) end
            end)
        end
        UIManager:scheduleIn(8 + 0.15 * 81, function() self:_suiteLog("BURST DONE") end)
    end
    if autotest == "6" then
        -- 纯视觉实证: seq 填网格 + 执行一条中文 echo(网格真 UTF-8) + 候选字条
        -- 置为组词中状态, 最后自动截图到插件目录 zh_shot.png(供人工核对:
        -- 中文显示/条带布局/候选不遮挡终端输出)
        G_reader_settings:saveSetting("keyboard_layout", "zh_CN")
        UIManager:scheduleIn(4.5, function()
            if self.view then self.view:sendBytes("seq 1 60\n") end
        end)
        UIManager:scheduleIn(6.0, function()
            -- sendBytes 绕过 IME 草稿(整串中文经 addChars 会被当拼音组词不提交)
            if self.view then self.view:sendBytes("echo 中文输入效果：你好，世界！\n") end
        end)
        UIManager:scheduleIn(8.0, function()
            if not self.view then return end
            local v = self.view
            -- 组词中状态: 已提交前缀 + 拼音草稿 + 候选列表
            v._vt_bar_line = "echo 中文 "
            table.insert(v.charlist, "n")
            table.insert(v.charlist, "i")
            table.insert(v.charlist, "[你呢呢]")
            v:refreshInputBar()
            local f = io.open(self.path .. "/autotest.log", "a")
            if f then
                f:write(("GEOM height=%s avail=%s rows=%s cell_h=%s bar_h=%s ink_h=%s desc=%s off=%s dimen_y=%s\n")
                    :format(tostring(v.height), tostring(v.avail_rows_h), tostring(v.rows),
                        tostring(v.cell_h), tostring(v.bar_h), tostring(v.cjk_ink_h),
                        tostring(v.cjk_desc), tostring(v._inner_off), tostring(v.dimen and v.dimen.y)))
                f:close()
            end
        end)
        UIManager:scheduleIn(9.0, function()
            local ok = pcall(function()
                require("device").screen:shot(self.path .. "/zh_shot.png")
            end)
            local f = io.open(self.path .. "/autotest.log", "a")
            if f then f:write("SHOT ", ok and "OK" or "FAIL", "\n") f:close() end
        end)
        -- 对照图: 切 en 布局(条带归零, 网格多吃 1 行)后再截图
        UIManager:scheduleIn(10.0, function()
            if self.view and self.view.keyboard then
                self.view.keyboard:setKeyboardLayout("en")
            end
        end)
        UIManager:scheduleIn(10.5, function()
            if self.view then self.view:sendBytes("seq 1 70\n") end
        end)
        UIManager:scheduleIn(12.0, function()
            local ok = pcall(function()
                require("device").screen:shot(self.path .. "/no_bar_shot.png")
            end)
            local f = io.open(self.path .. "/autotest.log", "a")
            if f then
                f:write("SHOT_EN ", ok and "OK" or "FAIL",
                    " rows=", tostring(self.view and self.view.rows),
                    " bar_h=", tostring(self.view and self.view.bar_h), "\n")
                f:close()
            end
        end)
    end
    if autotest == "7" then
        -- 复现"vim 输入单字出现多余空格": vi 内逐字输入单个汉字, 每步
        -- 断言首行内容恰为已输字符拼接(无多余空格/残影), 结果落盘
        G_reader_settings:saveSetting("keyboard_layout", "en")
        local t = 3.2
        local function at(dt, fn)
            t = t + dt
            UIManager:scheduleIn(t, function()
                if self.pty and self.pty:isAlive() then fn() end
            end)
        end
        at(0.1, function()
            local f = io.open(self.path .. "/autotest.log", "w")
            if f then f:write("SINGLE-CHAR SUITE START\n") f:close() end
        end)
        at(0.2, function() self.view:sendBytes("rm -f /tmp/vt7.txt\n") end)
        at(0.5, function() self.view:addChars("vim /tmp/vt7.txt") end)
        at(0.6, function() self.view:addChars("\n") end)
        at(1.5, function() self.view:addChars("i") end)
        -- 切 zh 布局, 用真实 IME 按键逐字输入: n→i→空格(提交 你), 每字后断言
        local kb_layout = function(name)
            if self.view and self.view.keyboard then
                self.view.keyboard:setKeyboardLayout(name)
            end
        end
        at(0.4, function() kb_layout("zh_CN") end)
        -- n,i,空格 → 提交"你"; s,i,空格 → "死"; a,空格 → "啊"; b,空格 → "吧"
        -- h,a,o,空格 → "好"。空格前的字母是组词, 空格才提交。
        local chars = { "n", "i", " ", "s", "i", " ", "a", " ", "b", " ", "h", "a", "o", " " }
        local expects = { [3] = "你", [6] = "你死", [8] = "你死啊",
                          [10] = "你死啊吧", [14] = "你死啊吧好" }
        for idx = 1, #chars do
            at(0.5, function() self.view:addChars(chars[idx]) end)
            if expects[idx] then
                at(0.15, function()
                    local ok, detail = pcall(function()
                        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
                        local line, c = "", 0
                        while c < self.view.cols do
                            pos.row, pos.col = 0, c
                            self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                            local cp = cell.chars[0]
                            if cp >= 32 and cp < 0x10FFFF and cp ~= 0xFFFFFFFF then
                                local b1 = cp < 128 and string.char(cp)
                                    or cp < 2048 and string.char(192 + math.floor(cp / 64), 128 + cp % 64)
                                    or string.char(224 + math.floor(cp / 4096), 128 + math.floor(cp / 64) % 64, 128 + cp % 64)
                                line = line .. b1
                            end
                            if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
                        end
                        -- 截掉首行尾部空格填充
                        line = line:gsub("%s+$", "")
                        assert(line == expects[idx], ("第%d键后首行=%q 期望=%q"):format(idx, line, expects[idx]))
                    end)
                    self:_suiteLog(("S%02d 键%s: %s | %s"):format(idx, chars[idx],
                        ok and "PASS" or "FAIL", tostring(detail)))
                end)
            end
        end
        at(0.5, function() self:_suiteLog("SUITE DONE") end)
    end
    if autotest == "8" then
        self:_runToolbarSuite()
    end
    if autotest == "9" then
        -- ⌨ 软键盘+按钮栏同步收放留证: startTerminal(白名单 3s)→收起→截图→退出。
        -- 收起走 ⌨ 同款重建路径, 记录收起前后 rows(终端行数应变多)。
        -- ⚠️ closeTerminal 退出码 85 会让 koreader.sh 重启循环拉起 KOReader 重跑
        -- 本流程并覆盖截图 → 用 /tmp 标志防重跑(重启后只普通开终端)。
        local done_flag = "/tmp/vt_mode9_done"
        local df = io.open(done_flag, "r")
        if df then
            df:close()
        else
            local wf = io.open(done_flag, "w")
            if wf then wf:write("1") wf:close() end
            local function at(dt, fn) UIManager:scheduleIn(dt, fn) end
            at(6.0, function()
                local v = self.view
                if not v then self:_suiteLog("KB no-view") return end
                local before = v.isKeyboardVisible and v:isKeyboardVisible()
                local rows0 = v.rows
                self:_toggleKeyboardBar()
                local v2 = self.view
                local after = v2.isKeyboardVisible and v2:isKeyboardVisible()
                self:_suiteLog(("KB TOGGLE %s->%s rows %d->%d view_new=%s"):format(
                    tostring(before), tostring(after), rows0, v2.rows, tostring(v2 ~= v)))
            end)
            at(10.0, function()
                local v = self.view
                self:_suiteLog("KB ATSHOT " .. tostring(v and v.isKeyboardVisible and v:isKeyboardVisible())
                    .. " collapsed=" .. tostring(v and v._vt_collapsed) .. " rows=" .. tostring(v and v.rows))
                local ok = pcall(function()
                    local Screenshoter = require("ui/widget/screenshoter")
                    Screenshoter:new{ ui = self.ui }:onScreenshot("vterm_kb_hidden")
                end)
                self:_suiteLog("KBHIDDEN SHOT " .. (ok and "OK" or "FAIL"))
            end)
            at(13.0, function() self:closeTerminal() end)
        end
    end
    if autotest == "10" then
        -- ⌨ 收放后的触摸/手势注入自检: 展开态 swipe → 收起 → 收起态 tap 唤回 →
        -- 唤回后 swipe 仍通。每步落 autotest.log, 用于定位"⇆/⇕ 开启后终端无响应"。
        local done_flag = "/tmp/vt_mode10_done"
        local df = io.open(done_flag, "r")
        if df then
            df:close()
        else
            local wf = io.open(done_flag, "w")
            if wf then wf:write("1") wf:close() end
            local function at(dt, fn) UIManager:scheduleIn(dt, fn) end
            local function gesAt(ges)
                return self.dialog:handleEvent(require("ui/event"):new("Gesture", ges))
            end
            at(5.0, function()
                local Geom = require("ui/geometry")
                local v = self.view
                v:setArrowGestures(true)
                local sent = {}
                local orig = v._vt_write
                v._vt_write = function(s) sent[#sent + 1] = s end
                local r = gesAt({ ges = "swipe", direction = "left",
                    pos = Geom:new{ x = v.dimen.x + 40, y = v.dimen.y + 40 } })
                v._vt_write = orig
                self:_suiteLog("M10 SWIPE-open handled=" .. tostring(r) .. " sent=" .. (sent[1] or "none"))
            end)
            at(7.0, function()
                self:_toggleKeyboardBar()
                local v = self.view
                self:_suiteLog("M10 COLLAPSE kb=" .. tostring(v:isKeyboardVisible())
                    .. " collapsed=" .. tostring(v._vt_collapsed) .. " rows=" .. v.rows
                    .. " arrows=" .. tostring(v._vt_arrows))
            end)
            at(9.0, function()
                local Geom = require("ui/geometry")
                local v0 = self.view
                local pos = Geom:new{
                    x = v0.dimen.x + math.floor(v0.cols * v0.cell_w / 2),
                    y = v0.dimen.y + math.floor(v0.rows * v0.cell_h / 2),
                }
                gesAt({ ges = "tap", pos = pos })
                local v2 = self.view
                self:_suiteLog("M10 TAP-collapsed view_new=" .. tostring(v2 ~= v0)
                    .. " kb=" .. tostring(v2:isKeyboardVisible())
                    .. " collapsed=" .. tostring(v2._vt_collapsed))
            end)
            at(11.0, function()
                local Geom = require("ui/geometry")
                local v = self.view
                local sent = {}
                local orig = v._vt_write
                v._vt_write = function(s) sent[#sent + 1] = s end
                local r = gesAt({ ges = "swipe", direction = "right",
                    pos = Geom:new{ x = v.dimen.x + 40, y = v.dimen.y + 40 } })
                v._vt_write = orig
                self:_suiteLog("M10 SWIPE-restored handled=" .. tostring(r) .. " sent=" .. (sent[1] or "none"))
                v:setArrowGestures(false)
                if self._btn_arrow then self._btn_arrow:setText("⇆", self._btn_arrow.width) end
            end)
            at(13.0, function() self:closeTerminal() end)
        end
    end
    if autotest == "2" then
        -- 逐键注入(模拟真实节奏): n@5 i@5.4 组词; t+20 回车(直通, 提交 你+换行)
        UIManager:scheduleIn(5, function()
            if self.view then self.view:addChars("n") end
        end)
        UIManager:scheduleIn(5.4, function()
            if self.view then self.view:addChars("i") end
        end)
        UIManager:scheduleIn(20, function()
            if self.view then
                self.view:addChars("\n")
            end
        end)
    end
    if autotest == "3" then
        -- 英文命令需在 EN 布局下直通(zh 布局会被 IME 组词, stock 行为)
        G_reader_settings:saveSetting("keyboard_layout", "en")
        local kb_layout = function(name)
            if self.view and self.view.keyboard then
                self.view.keyboard:setKeyboardLayout(name)
            end
        end
        UIManager:scheduleIn(5, function()
            if self.view then self.view:addChars("vim /tmp/t.txt") end
        end)
        UIManager:scheduleIn(6, function()
            if self.view then self.view:addChars("\n") end
        end)
        UIManager:scheduleIn(8, function()
            if self.view then self.view:addChars("i") end -- vim 插入模式
        end)
        UIManager:scheduleIn(9, function() kb_layout("zh_CN") end)
        UIManager:scheduleIn(10, function()
            if self.view then
                self.view:addChars("n")
                self.view:addChars("i")
            end
        end)
        UIManager:scheduleIn(12, function()
            if self.view then self.view:addChars(" ") end -- 提交 你
        end)
        UIManager:scheduleIn(13, function()
            if self.view then self.view:addChars("h") end
        end)
        UIManager:scheduleIn(13.4, function()
            if self.view then self.view:addChars("a") end
        end)
        UIManager:scheduleIn(13.8, function()
            if self.view then self.view:addChars("o") end
        end)
        UIManager:scheduleIn(15, function()
            if self.view then self.view:addChars(" ") end -- 提交 好
        end)
        UIManager:scheduleIn(16, function() kb_layout("en") end)
        UIManager:scheduleIn(17, function()
            if self.view then self.view:addChars("\27") end -- Esc
        end)
        UIManager:scheduleIn(18, function()
            if self.view then self.view:addChars(":wq\n") end
        end)
    end
end

function VTermPlugin:onOpenVTerm()
    self:startTerminal({ type = "local" })
end

-- 确保插件目录下有可用的 zh_CN.utf8 locale(LOCPATH 生效目录)。
-- Kindle 系统 locale-archive 只有 POSIX, bash readline 因此按单字节处理
-- 中文(回显 ?、退格撕裂)。首次使用时用设备自带 localedef 编译一次到
-- /mnt/us(持久), 之后零开销。i18n 源文件已随插件打包在 locale_src/。
function VTermPlugin:ensureLocale()
    local locale_dir = self.path .. "/locale"
    local marker = locale_dir .. "/zh_CN.utf8"
    local f = io.open(marker, "r")
    if f then
        f:close()
        return true -- 已编译
    end
    local src_dir = self.path .. "/locale_src"
    os.execute('mkdir -p "' .. locale_dir .. '"')
    local cmd = string.format(
        'I18NPATH="%s" localedef -i zh_CN -f UTF-8 "%s" 2>/dev/null',
        src_dir, marker)
    os.execute(cmd)
    local chk = io.open(marker, "r")
    if chk then
        chk:close()
        return true
    end
    return false -- 编译失败也无妨, 回退到原有行为
end

function VTermPlugin:addToMainMenu(menu_items)
    menu_items.vterm = {
        text = _("VTerm 增强终端"),
        sorting_hint = "more_tools",
        sub_item_table_func = function()
            return self:getSubMenuItems()
        end,
    }
end

function VTermPlugin:getSubMenuItems()
    local items = {
        {
            text = _("本地 Shell"),
            callback = function()
                self:startTerminal({ type = "local" })
            end,
        },
        {
            text = _("+ 新建远程 SSH 会话"),
            callback = function()
                self:showSessionEditor()
            end,
        },
        {
            text = _("⚙ 设置"),
            separator = true, -- 官方菜单细分割线(TouchMenu split_line), 代替旧文字分隔
            callback = function()
                self:showSettings()
            end,
        },
    }

    local sessions = self.session_mgr:list()
    if #sessions > 1 then
        local n = 0
        for i, sess in ipairs(sessions) do
            if sess.type == "ssh" then
                n = n + 1
                local label = string.format("%d. %s", n, sess.name or "SSH") -- 只显名称, 主机/端口不进列表
                table.insert(items, {
                    text = label,
                    callback = function()
                        self:startTerminal(sess)
                    end,
                    hold_callback = function()
                        self:showSessionEditor(sess, i)
                    end,
                })
            end
        end
    end

    return items
end

-- 会话参数编辑器: 新建(sess=nil)与编辑已存会话(带 sess+index)共用。
-- "保存" = 覆盖原会话(编辑) / 新增并连接(新建); "另存为新配置" = 总是新增一份, 不动原会话。
function VTermPlugin:showSessionEditor(sess, index)
    sess = sess or {}
    local dialog
    local function collect()
        local values = dialog:getFields()
        return {
            type = "ssh",
            name = (values[1] and values[1] ~= "") and values[1] or values[2],
            host = values[2],
            port = tonumber(values[3]) or 22,
            user = (values[4] and values[4] ~= "") and values[4] or "root",
            key_path = (values[5] and values[5] ~= "") and values[5] or nil,
        }
    end
    dialog = MultiInputDialog:new{
        title = index and (_("编辑会话: ") .. (sess.name or "")) or _("新建远程 SSH 会话 (类似 PuTTY)"),
        fields = {
            {
                description = _("会话名称 (如: 我的VPS/Termux)"),
                text = sess.name or "My Server",
            },
            {
                description = _("主机 IP 或域名"),
                text = sess.host or "",
            },
            {
                description = _("端口号 (默认 22)"),
                text = tostring(sess.port or 22),
            },
            {
                description = _("用户名 (如: root / ubuntu)"),
                text = sess.user or "root",
            },
            {
                description = _("私钥路径 (选填,留空则密码认证)"),
                text = sess.key_path or "",
            },
        },
        buttons = index and {
            {   -- 编辑模式: 一行四钮(文字已缩短)
                {
                    text = _("取消"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("删除"),
                    callback = function()
                        UIManager:show(ConfirmBox:new{
                            text = _("删除会话配置: ") .. (sess.name or "") .. _(" ?"),
                            ok_text = _("删除"),
                            cancel_text = _("保留"),
                            ok_callback = function()
                                self.session_mgr:delete(index)
                                self:_refreshHostMenu()
                                UIManager:close(dialog)
                                UIManager:show(InfoMessage:new{ text = _("已删除: ") .. (sess.name or ""), timeout = 2 })
                            end,
                        })
                    end,
                },
                {
                    text = _("另存为"),
                    callback = function()
                        local s = collect()
                        if s.host and #s.host > 0 then
                            self.session_mgr:add(s)
                            self:_refreshHostMenu()
                            UIManager:close(dialog)
                            UIManager:show(InfoMessage:new{ text = _("已另存为: ") .. (s.name or s.host), timeout = 2 })
                        end
                    end,
                },
                {
                    text = _("保存连接"),
                    callback = function()
                        local s = collect()
                        if s.host and #s.host > 0 then
                            self.session_mgr:update(index, s)
                            self:_refreshHostMenu()
                            UIManager:close(dialog)
                            self:startTerminal(s)
                        end
                    end,
                },
            },
        } or {
            {
                {
                    text = _("取消"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("保存连接"),
                    callback = function()
                        local s = collect()
                        if s.host and #s.host > 0 then
                            self.session_mgr:add(s)
                            UIManager:close(dialog)
                            self:startTerminal(s)
                        end
                    end,
                },
            }
        },
    }
    -- 按钮栏移到标题下方: MultiInputDialog 字段多、对话框高, 软键盘弹出时
    -- 底部按钮会被键盘遮挡无法点击; 放顶部永远可点。
    local btns = dialog.vgroup[#dialog.vgroup]
    if btns then
        table.remove(dialog.vgroup)
        table.insert(dialog.vgroup, 2, btns)
        dialog.vgroup:resetLayout()
    end
    UIManager:show(dialog)
end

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
    view._vt_plugin = self -- Ctrl 挂起等跨实例状态存插件单例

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
    view.vt = vt
    view.screen = screen
    view.vt_lib = self.vt_lib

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
    view._vt_sb = self._vt_sb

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

    -- PTY 写入 + 立即回读刷新闭环(逻辑在 _ptyWriteRoundtrip, 重建后 reattach 重挂)
    view._vt_write = function(data)
        self:_ptyWriteRoundtrip(data)
    end
    -- 布局切换(条带高度变化)引发 rows 变化时, 视图回调同步网格/PTY 尺寸
    view._vt_resize_cb = function() self:_applyTerminalSize() end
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

-- ==================== VTERM_AUTOTEST=4: 中英输入/删除组合回归套件 ====================
-- 真机全链路: addChars/delChar → PTY → 内核回显 → libvterm → 屏上格子断言。
-- 断言结果落盘 autotest.log, 由外部脚本拉回判定。
local function cp2utf8(cp)
    if cp < 128 then return string.char(cp)
    elseif cp < 2048 then return string.char(192 + math.floor(cp / 64), 128 + cp % 64)
    elseif cp < 65536 then
        return string.char(224 + math.floor(cp / 4096), 128 + math.floor(cp / 64) % 64, 128 + cp % 64)
    end
    return string.char(240 + math.floor(cp / 262144), 128 + math.floor(cp / 4096) % 64,
        128 + math.floor(cp / 64) % 64, 128 + cp % 64)
end

function VTermPlugin:_suiteLog(s)
    local f = io.open(self.path .. "/autotest.log", "a")
    if f then f:write(s, "\n") f:close() end
    -- 真机一次性测试开关: 任一 suite 收尾即撤掉, 下次启动恢复正常
    if s:find("SUITE DONE", 1, true) then os.remove(self.path .. "/imetest.on") end
end

-- 收键盘后清残影: fullscreen 布局用不画像素的 VerticalSpan 给键盘占位,
-- VK close 后 bb 上键盘像素没有任何 widget 覆盖重画(VK 自己的 setDirty
-- 挂在已出栈 widget 上, 不触发重绘) → 屏上键盘残影原样留着。
-- 手动把键盘区域刷成背景色, 再按 region 排一次刷新。
function VTermPlugin:_paintOutKeyboard(v)
    return pcall(function()
        local kb = v and v.keyboard
        if not kb then return end
        local ksz = kb.getSize and kb:getSize()
        if not ksz or not ksz.h or ksz.h <= 0 then return end
        local Screen = Device.screen
        local d = Geom:new{
            x = 0,
            y = Screen:getHeight() - ksz.h,
            w = Screen:getWidth(),
            h = ksz.h,
        }
        Screen.bb:paintRect(d.x, d.y, d.w, d.h, Blitbuffer.COLOR_WHITE)
        UIManager:setDirty(nil, "ui", d)
    end)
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

-- ==================== 终端设置(字号/历史行数) ====================
-- 入口在 KOReader 主菜单 VTerm 二级菜单(原生菜单项, 真机点击稳定);
-- 设置弹 SpinWidget(与内置终端同款)。真机实测弹层式菜单点击不可靠, 已弃 ≡ 按钮。

-- ==================== 标题栏电量与时间 ====================
-- TitleBar 右对齐(Noto Sans Regular 20 号, 右侧留 20px 空白)。省电策略:
-- 分钟对齐单次唤醒(不轮询)、文本未变不刷新、仅标题条小区域 fast、
-- 会话关闭/功能关闭自动停链。可在"⚙ 设置"对话框勾选开关。

function VTermPlugin:_titleInfoEnabled()
    return G_reader_settings:readSetting("vterm_title_info") ~= false
end

-- 把"时间 电量"TextWidget 挂进 TitleBar 的标题行(右对齐, Noto Sans 20 号)
function VTermPlugin:_patchTitleBar()
    local tb = self.dialog and self.dialog.title_bar
    if not tb or not tb.title_widget or rawget(tb, "_vt_info") then return end
    -- 点击标题栏 = 全屏刷新(清 e-ink 残影)。插在 OverlapGroup 最底层:
    -- 左图标(返回)在更高层优先接管自己区域, 其余区域落到本层;
    -- 与电量时间开关无关, 关显示后点击刷新仍可用。
    if not rawget(tb, "_vt_tap") then
        local InputContainer = require("ui/widget/container/inputcontainer")
        local tap = InputContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = tb.width or 0, h = tb.titlebar_height or 40 },
        }
        tap.ges_events = {
            TapTitleRefresh = { GestureRange:new{ ges = "tap", range = tap.dimen } },
        }
        tap.onTapTitleRefresh = function()
            UIManager:setDirty(nil, "full") -- 全屏黑闪刷新
            return true
        end
        table.insert(tb, 1, tap) -- OverlapGroup 首位 = 最底层
        tb._vt_tap = tap
    end
    if not self:_titleInfoEnabled() then return end
    local TextWidget = require("ui/widget/textwidget")
    local VerticalSpan = require("ui/widget/verticalspan")
    local RightContainer = require("ui/widget/container/rightcontainer")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local Font = require("ui/font")
    -- 固定字体: Noto Sans Regular(细线感), 逻辑字号 20(getFace 内部再做 DPI 缩放)
    local info_face = Font:getFace("NotoSans-Regular.ttf", 20)
        or Font:getFace("cfont", 20) or tb.title_widget.face
    -- 先给代表文本量高(空文本 getSize 高度为 0), 真实文本由 _updateTitleInfo 设置
    local info = TextWidget:new{ text = "00:00", face = info_face, padding = 0 }
    -- TitleBar 是 OverlapGroup(子元素重叠): 直插右对齐容器即靠右;
    -- 沿用 top_padding 对齐标题文本顶部, 再按字号高度差垂直居中;
    -- RightContainer 宽度减 20 = 右侧留 20px 空白
    local top_pad = tb.title_group[1] and tb.title_group[1].width or 0
    local title_h = tb.title_widget:getSize().h
    local info_h = info:getSize().h
    if title_h > info_h then top_pad = top_pad + math.floor((title_h - info_h) / 2) end
    local holder = VerticalGroup:new{
        align = "right",
        VerticalSpan:new{ width = top_pad },
        info,
    }
    local rc = RightContainer:new{
        dimen = Geom:new{ w = math.max(0, (tb.width or 0) - 20), h = tb.titlebar_height or 40 },
        holder,
    }
    table.insert(tb, rc) -- OverlapGroup 追加子元素 = 叠加绘制
    tb._vt_info = info
    tb._vt_rc = rc
    self._title_info = info
    self._title_rc = rc
    self:_updateTitleInfo(true)
end

-- 每分钟对齐刷新: 时间+电量(充电加 + 号); 文本未变则只排下一分钟
function VTermPlugin:_updateTitleInfo(force)
    if not (self.dialog and self._title_info and self:_titleInfoEnabled()) then return end
    local cap, chg, chged = 0, false, false
    pcall(function()
        local pm = Device:getPowerDevice()
        cap = tonumber(pm:getCapacity()) or 0
        chg = pm:isCharging() and true or false
        chged = pm:isCharged() and true or false
    end)
    -- 电量图标: powerd 官方字形(U+E778+, 经全局字体回退链 nerdfonts/symbols.ttf
    -- 渲染), 与 KOReader 页脚状态栏同源同风格
    local symbol = ""
    pcall(function()
        symbol = Device:getPowerDevice():getBatterySymbol(chged, chg, cap) or ""
    end)
    -- 与原生菜单同格式(touchmenu.lua): 时间 + " " + ⌁(U+2301 电波符) + 电池字形 + 百分比
    local txt = os.date("%H:%M") .. " ⌁" .. symbol .. tostring(cap) .. "%"
    local info = self._title_info
    if force or txt ~= info.text then
        info:setText(txt)
        -- 只刷标题条小区域(fast, 省电)
        local tb = self.dialog.title_bar
        UIManager:setDirty(self.dialog, "fast", Geom:new{
            x = 0, y = 0,
            w = self.dialog.width or 0,
            h = (tb.titlebar_height or 40) + 10,
        })
    end
    -- 分钟对齐: 下一分钟的 :01 唤醒(每小时 60 次小区域刷新, 无轮询空转)。
    -- _title_tick_pending 防重入: reattach/force 调用不与在途链双开。
    if not self._title_tick_pending then
        self._title_tick_pending = true
        local seq = self._title_seq
        local nxt = 61 - tonumber(os.date("%S"))
        UIManager:scheduleIn(nxt, function()
            self._title_tick_pending = false
            if seq == self._title_seq then self:_updateTitleInfo() end
        end)
    end
end

-- 关闭显示/会话结束: 摘除信息组件 + 停刷新链
-- (标题栏点击刷新层 _vt_tap 与显示开关解耦, 常驻到对话框销毁, 不在此摘)
function VTermPlugin:_stopTitleInfo()
    self._title_seq = (self._title_seq or 0) + 1
    local tb = self.dialog and self.dialog.title_bar
    if tb and rawget(tb, "_vt_rc") then
        for i = #tb, 1, -1 do
            if tb[i] == tb._vt_rc then table.remove(tb, i) end
        end
        tb._vt_rc:free()
        tb._vt_rc = nil
        tb._vt_info = nil
    end
    self._title_info = nil
    self._title_rc = nil
    if self.dialog then UIManager:setDirty(self.dialog, "ui") end
end

-- 会话数据变更后刷新宿主菜单列表(TouchMenu 的子表是打开时快照, 不刷不更新)
function VTermPlugin:_refreshHostMenu()
    if self.ui and self.ui.menu and self.ui.menu.updateItems then
        pcall(function()
            self.ui.menu:updateItems()
        end)
    end
end

function VTermPlugin:_closeHostMenu()
    if self.ui and self.ui.menu then pcall(function() self.ui.menu:onClose() end) end
end

-- 关于弹窗: 名称版本 + 简介 + 刷新提示 + GitHub(无 ⓘ 图标)。
-- 整体用 smallinfofont 小字号, 链接一行放得下(InfoMessage 单一字号, 不做混排)。
function VTermPlugin:showAbout()
    local Font = require("ui/font")
    local T = require("ffi/util").template
    local text = table.concat({
        T(_("%1 %2"), _("VTerm 增强终端"), VTERM_VERSION),
        "",
        _("增强终端，支持中文、Vim 等！"),
        "",
        _("提示: 点标题栏任意位置可整屏刷新清残影。"),
        _("帮助文档需另行安装: 从 GitHub Releases 下载 vimruntime.zip 解压到插件目录。"),
        "",
        "https://github.com/eznas/vterm.koplugin",
    }, "\n")
    UIManager:show(InfoMessage:new{
        text = text,
        show_icon = false,
        face = Font:getFace("smallinfofont"),
    })
end

function VTermPlugin:showSettings()
    self:_closeHostMenu()
    local DoubleSpinWidget = require("ui/widget/doublespinwidget")
    local CheckButton = require("ui/widget/checkbutton")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local dlg
    dlg = DoubleSpinWidget:new{
        title_text = _("终端设置"),
        left_text = _("字体大小"),
        left_min = 8, left_max = 30, left_value = G_reader_settings:readSetting("vterm_font_size") or 18,
        left_default = 18,
        right_text = _("历史行数"),
        right_min = 500, right_max = 5000,
        right_value = G_reader_settings:readSetting("vterm_sb_lines") or 2000,
        right_precision = "%d",
        right_default = 2000,
        default_text = _("恢复默认"),
        ok_text = _("应用"),
        callback = function(font_size, sb_lines)
            local cur_fs = G_reader_settings:readSetting("vterm_font_size") or 18
            G_reader_settings:saveSetting("vterm_font_size", font_size)
            G_reader_settings:saveSetting("vterm_sb_lines", sb_lines)
            if self._vt_sb then self._vt_sb.max_lines = sb_lines end
            if font_size ~= cur_fs then
                self:_changeFontSize(font_size) -- 终端开着则热切换(未开时下次生效)
            end
            if dlg._vt_title_pending ~= nil then -- 点应用才保存标题栏开关
                G_reader_settings:saveSetting("vterm_title_info", dlg._vt_title_pending)
                if self.dialog then -- 终端开着: 即时生效
                    if dlg._vt_title_pending then self:_patchTitleBar() else self:_stopTitleInfo() end
                end
                dlg._vt_title_pending = nil
            end
        end,
    }
    -- "标题栏电量与时间"勾选行, 插在按钮排上方。DoubleSpinWidget 每次选值
    -- 都会 update() 整体重建布局 → 包一层 update, 每次重建后重插勾选行。
    -- 应用键使能 = 选值有变更(官方) 或 勾选有待定态(这里手动点亮)
    local function setOkEnabled(d, enable)
        local bt = d.widget_frame and d.widget_frame[1]
        bt = bt and bt[4] and bt[4][1] -- [4]=CenterContainer → [1]=ButtonTable
        if not bt or not bt.buttons_layout then return end
        local last = bt.buttons_layout[#bt.buttons_layout]
        for _, b in ipairs(last) do
            if type(b) == "table" and b.text == d.ok_text and b.enable then
                if enable then b:enable() else b:disable() end
                -- Button:enable/disable 只改字段/字色, 不自带刷新 → 手动补脏区
                if b.dimen then UIManager:setDirty(d, "ui", b.dimen) end
            end
        end
    end
    -- 按钮排重建: 上行整行"关于"(原"恢复默认"的位置), 最下排 关闭|恢复默认|应用
    -- (官方 DoubleSpinWidget 无此布局 → 重建 ButtonTable)
    local function rebuildButtons(d)
        local vg = d.widget_frame and d.widget_frame[1]
        if not vg or rawget(d, "_vt_btns") then return end
        local ButtonTable = require("ui/widget/buttontable")
        local rows = {
            { { text = _("关于"), callback = function() self:showAbout() end } },
        }
        local ok_enabled = d.ok_always_enabled or d.left_value ~= d.left_widget:getValue()
            or d.right_value ~= d.right_widget:getValue()
        rows[#rows + 1] = {
            { text = d.cancel_text, callback = function()
                if d.cancel_callback then d.cancel_callback() end
                d:onClose()
            end },
            { text = d.default_text, callback = function()
                d.left_widget.value = d.left_default
                d.right_widget.value = d.right_default
                d.left_widget:update()
                d.right_widget:update()
            end },
            { text = d.ok_text, enabled = ok_enabled, callback = function()
                d.left_value = d.left_widget:getValue()
                d.right_value = d.right_widget:getValue()
                if d.callback then d.callback(d.left_value, d.right_value) end
                if d.keep_shown_on_apply then d:update() else d:onClose() end
            end },
        }
        local newbt = ButtonTable:new{
            width = d.width - 2 * Size.padding.default,
            buttons = rows,
            zero_sep = true,
            show_parent = d,
        }
        vg[4] = CenterContainer:new{
            dimen = Geom:new{ w = d.width, h = newbt:getSize().h },
            newbt,
        }
        if vg.resetLayout then vg:resetLayout() end
        d._vt_btns = newbt
        if d._vt_title_pending ~= nil then
            setOkEnabled(d, true) -- 重建后待定态仍在: 保持应用键点亮
        end
    end
    local function addTitleInfoToggle(d)
        local vg = d.widget_frame and d.widget_frame[1]
        if not vg or rawget(d, "_vt_cb") then return end
        local text = _("标题栏显示电量与时间")
        local TextWidget = require("ui/widget/textwidget")
        local tw = TextWidget:new{ text = text, face = CheckButton.face }
        local text_w = tw:getSize().w
        tw:free()
        local cb -- 先声明再赋值: 闭包内引用 cb, 若写在同一条 local 语句里会绑到全局 nil
        cb = CheckButton:new{
            text = text,
            -- spinner 重建之间保住未应用的待定态(否则改字号时勾选会被打回已存值)
            checked = d._vt_title_pending ~= nil and d._vt_title_pending
                or self:_titleInfoEnabled(),
            width = d.width - 2 * Size.padding.default,
            parent = d, -- toggleCheck 的 setDirty 目标
            callback = function() -- 只记待定态, 点"应用"才保存(dlg callback)
                d._vt_title_pending = cb.checked and true or false
                setOkEnabled(d, true) -- 有待定态: 点亮应用键
            end,
        }
        -- 收窄到内容实际宽度(勾框+文本+左右各一格内边距), CenterContainer 才能真居中
        cb.width = cb._checkmark.dimen.w + text_w + 2 * Size.padding.default
        cb:initCheckButton(cb.checked) -- 按新宽度重建内部布局
        local row = CenterContainer:new{
            dimen = Geom:new{ w = d.width, h = cb.dimen.h },
            cb,
        }
        table.insert(vg, 3, row) -- [1]=标题栏 [2]=选值区 [3]=按钮排 → 插到按钮排前
        if vg.resetLayout then vg:resetLayout() end -- VerticalGroup 结构手术必做
        d._vt_cb = cb
        if d._vt_title_pending ~= nil then
            setOkEnabled(d, true) -- 重建后待定态仍在: 保持应用键点亮
        end
    end
    addTitleInfoToggle(dlg)
    rebuildButtons(dlg)
    local orig_update = dlg.update
    dlg.update = function(dself, l, r)
        orig_update(dself, l, r)
        dself._vt_cb = nil   -- 重建后旧引用作废
        dself._vt_btns = nil
        addTitleInfoToggle(dself)
        rebuildButtons(dself)
    end
    UIManager:show(dlg)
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
    view._vt_plugin = self -- Ctrl 挂起等跨实例状态存插件单例

    -- 按钮引用重抓(ButtonTable 重建了, 旧引用是死按钮)
    self:_bindViewButtons(view, dlg)
    self:_setupArrowHoldRepeat()

    -- 终端状态机与 IO 闭环挂到新 view(仍是同一个 vt/screen/PTY/scrollback)
    view.vt = self.vt
    view.screen = self.screen
    view.vt_lib = self.vt_lib
    view.pty = self.pty -- ⚠️漏挂会让触摸鼠标失效(_mouseActive 读 pty.mouse_* 恒 nil)
    view._vt_write = function(data) self:_ptyWriteRoundtrip(data) end
    -- 布局切换(条带高度变化)引发 rows 变化时, 视图回调同步网格/PTY 尺寸
    view._vt_resize_cb = function() self:_applyTerminalSize() end
    view._vt_sb = self._vt_sb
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
            -- 与 view.init 同公式 + 收起手术的 extra(原按钮栏空间并入网格):
            -- 框架高+extra - 条带 - 上内边距, 末行不留空行
            local fh = (view.dimen and view.dimen.h) or (view.height + 2 * (view._inner_off or 0))
            view.avail_rows_h = math.max(view.bar_h,
                fh + (view._vt_extra_h or 0) - view.bar_h - (view._inner_off or 0))
            view.rows = math.max(3, math.floor(view.avail_rows_h / view.cell_h))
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

-- 读取光标所在行(UTF-8 文本)与该行非 ASCII 残留计数
function VTermPlugin:_suiteCursorLine()
    local vt_lib = self.vt_lib
    local state = vt_lib.vterm_obtain_state(self.vt)
    local pos = ffi.new("VTermPos")
    vt_lib.vterm_state_get_cursorpos(state, pos)
    local row, col = pos.row, pos.col
    local cell = ffi.new("VTermScreenCell")
    local text, non_ascii = "", 0
    local c = 0
    while c < self.view.cols do
        pos.row, pos.col = row, c
        vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
        local cp = cell.chars[0]
        local w = tonumber(cell.width) or 1
        if w == 2 and cp ~= 0 and cp ~= 0xFFFFFFFF then
            text = text .. cp2utf8(cp) -- 宽字符: 续格列跳过
            non_ascii = non_ascii + 1
            c = c + 2
        elseif cp ~= 0 and cp ~= 0xFFFFFFFF then
            text = text .. cp2utf8(cp)
            if cp > 127 then non_ascii = non_ascii + 1 end
            c = c + 1
        else
            text = text .. " "
            c = c + 1
        end
    end
    return text, non_ascii, row, col
end

function VTermPlugin:_runComboSuite()
    local t = 3.2 -- startTerminal@3s, 留 0.2s spawn 余量; 之后逐步推进
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() then fn() end
        end)
    end
    local check_id = 0
    local function check(name, fn, delay)
        check_id = check_id + 1
        local id = check_id
        at(delay or 0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("CHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    local view = function() return self.view end
    local function screenAll()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        local all = ""
        for r = 0, self.view.rows - 1 do
            local c = 0
            while c < self.view.cols do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                local cp = cell.chars[0]
                if cp >= 32 and cp < 0x10FFFF and cp ~= 0xFFFFFFFF then
                    all = all .. cp2utf8(cp)
                end
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            all = all .. "\n"
        end
        return all
    end

    at(0.1, function() -- t=3.3: prompt 已就绪
        local f = io.open(self.path .. "/autotest.log", "w")
        if f then f:write("SUITE START ", os.date("%H:%M:%S"), "\n") f:close() end
    end)

    -- T0 dump 子进程环境 + shell/locale 身份 + termios
    at(0.2, function() view():addChars("env >/tmp/childenv; { locale; stty -a; ps w; grep -E 'Sig' /proc/self/status; } >/tmp/child2 2>&1; echo DONE0\n") end)
    at(2.5, function() end)

    -- T1 输入中文
    at(1.0, function() view():addChars("好卡") end) -- t=4.6
    check("T1 输入好卡→屏上出现", function()
        local text = self:_suiteCursorLine()
        assert(text:find("好卡", 1, true), "行=" .. text)
        return text
    end)

    -- T2 逐字删除×2 → 无残影
    at(0.3, function() view():delChar() end)
    at(0.3, function() view():delChar() end)
    check("T2 删净好卡→零非ASCII残留", function()
        local text, non_ascii = self:_suiteCursorLine()
        assert(non_ascii == 0, "残留" .. non_ascii .. "列 行=" .. text)
        return "ok"
    end)

    -- T3 混排输入
    at(0.3, function() view():addChars("ab好cd卡") end)
    check("T3 混排ab好cd卡→屏上正确", function()
        local text = self:_suiteCursorLine()
        assert(text:find("ab好cd卡", 1, true), "行=" .. text)
        return text
    end)

    -- T4 删2次(删 卡,d)
    at(0.3, function() view():delChar() end)
    at(0.3, function() view():delChar() end)
    check("T4 删卡,d→剩ab好c", function()
        local text, non_ascii = self:_suiteCursorLine()
        assert(text:find("ab好c ", 1, true), "行=" .. text)
        return "non_ascii=" .. non_ascii
    end)

    -- T5 删除后继续输入(光标连续性)
    at(0.3, function() view():addChars("ef") end)
    check("T5 续输ef→ab好cef", function()
        local text = self:_suiteCursorLine()
        assert(text:find("ab好cef", 1, true), "行=" .. text)
        return text
    end)

    -- T6 回车执行 → 报错含完整中文命令名(数据层完整)
    at(0.5, function() view():addChars("\n") end)
    check("T6 回车→not found含好字", function()
        local all = screenAll()
        -- bash 报错随 locale 变化: C=not found / zh=未找到命令, 两者都认
        assert(all:find("not found", 1, true) or all:find("未找到命令", 1, true),
            "无报错行:\n" .. all)
        assert(all:find("好", 1, true), "报错缺中文名:\n" .. all)
        return "found"
end, 0.4)

    -- T7/T8 输入你好→删3次(多删)→无残留无崩溃
    at(1.0, function() view():addChars("你好") end)
    check("T7 输入你好→屏上出现", function()
        local text = self:_suiteCursorLine()
        assert(text:find("你好", 1, true), "行=" .. text)
        return text
    end)
    at(0.3, function() view():delChar() end)
    at(0.3, function() view():delChar() end)
    at(0.3, function() view():delChar() end) -- 多删一次
    check("T8 删3次→零残留", function()
        local text, non_ascii = self:_suiteCursorLine()
        assert(non_ascii == 0, "残留" .. non_ascii .. "列 行=" .. text)
        return "ok"
    end)

    -- T9 空行 delChar 不泄漏
    at(0.3, function() view():delChar() end)
    check("T9 空行delChar→行仍干净", function()
        local text, non_ascii = self:_suiteCursorLine()
        assert(non_ascii == 0, "泄漏残留 行=" .. text)
        return "ok"
    end)

    -- T10 中文+回车直达(数据层中文完整性)
    at(0.3, function() view():addChars("测试\n") end)
    check("T10 回车→not found含测试", function()
        local all = screenAll()
        assert((all:find("not found", 1, true) or all:find("未找到命令", 1, true))
            and all:find("测试", 1, true), "屏:\n" .. all)
        return "found"
end, 0.4)

    -- T11 中文命令入历史 → 上键回溯 → 屏上应还原真实汉字(非 ??)
    at(0.3, function() view():addChars("历史测试\n") end)
    at(0.8, function() view():upLine() end)
    check("T11 上键回溯中文命令→汉字还原", function()
        local text = self:_suiteCursorLine()
        assert(text:find("历史测试", 1, true), "行=" .. text)
        assert(not text:find("??", 1, true), "问号残留 行=" .. text)
        return text
    end)

    -- T12 再按一次上键 → 回溯到更早的历史命令, 仍须还原真实汉字非 ??
    -- (历史只记回车时行内实际存在的字符, 具体哪一条取决于套件输入序列)
    at(0.8, function() view():upLine() end)
    check("T12 再上键→更早历史仍是汉字", function()
        local text = self:_suiteCursorLine()
        assert(not text:find("??", 1, true), "问号残留 行=" .. text)
        local hit = false
        for _, cmd in ipairs({ "历史测试", "测试", "ab好cef", "你好" }) do
            if text:find(cmd, 1, true) then hit = true break end
        end
        assert(hit, "未见历史命令 行=" .. text)
        return text
    end)

    -- T13 中文后输入 ASCII '?' → 问号必须原样保留。
    -- 回归点: 还原队列在真实 UTF-8 回显下若不出队, 会把随后的 '?' 顶成汉字
    at(0.3, function() view():delToStartOfLine() end) -- 清掉 T12 回溯出的行
    at(0.5, function() view():addChars("测试") end)
    at(0.4, function() view():addChars("?") end)
    check("T13 中文后输入?→问号保留", function()
        local text = self:_suiteCursorLine()
        assert(text:find("测试?", 1, true), "行=" .. text)
        return text
    end)

    -- T14 历史回溯后按退格 → 末位汉字整字删净(行字符栈须按历史命令重建)
    at(0.4, function() view():addChars("\n") end)
    at(0.5, function() view():addChars("历史二") end)
    at(0.5, function() view():addChars("\n") end)
    at(0.8, function() view():upLine() end)
    at(0.5, function() view():delChar() end)
    check("T14 回溯后删末字→宽字符删净", function()
        local text, non_ascii = self:_suiteCursorLine()
        assert(text:find("历史", 1, true), "行=" .. text)
        assert(not text:find("二", 1, true), "二残留 行=" .. text)
        return "non_ascii=" .. non_ascii
    end)

    -- T15 中文后 ← 再连打两字 → 行中插入模型: X/Y 依次插在光标处(shell 同步),
    -- 镜像=你XY好。回归点: 旧行尾对齐模型会得 你好XY, 直通追加模型会错位乱码
    local t15_pos, t15_sent = nil, nil
    at(0.4, function() view():addChars("你好") end)
    at(0.4, function() view():leftChar() end)
    at(0.4, function() view():addChars("X") end)
    at(0.4, function() view():addChars("Y") end)
    check("T15 中文后←连打XY→行中插入", function()
        local v = view()
        local bar = v._vt_bar_line or ""
        t15_pos, t15_sent = v.charpos, v._vt_sent - (v._vt_line_start or 0)
        return ("bar=%s pos=%s clin=%s n=%s ls=%s sent=%s"):format(bar,
            tostring(v.charpos), tostring(v._vt_sent - (v._vt_line_start or 0)),
            tostring(#v.charlist), tostring(v._vt_line_start), tostring(v._vt_sent))
    end)
    at(0.3, function() view():delChar() end)
    check("T15b 行中退格删Y→镜像你X好", function()
        local v = view()
        local bar = v._vt_bar_line or ""
        assert(bar:find("你X好", 1, true) and not bar:find("你XY", 1, true), "镜像=" .. bar)
        assert((v._vt_sent - (v._vt_line_start or 0)) == t15_sent - 1,
            "sent=" .. tostring(v._vt_sent) .. " 期望=" .. tostring(t15_sent - 1))
        assert(v.charpos == t15_pos - 1, "charpos=" .. tostring(v.charpos))
        return bar
    end)

    -- T16 纯 ASCII 命令回溯: line_active 期 shell 回显被抑制, ↑ 的整行重绘
    -- 全靠写侧历史重建 —— 历史必须记全部命令(旧版只记宽字符 → ASCII 回溯屏上没反应)
    at(0.4, function() view():addChars("\n") end) -- 结束 T15 的输入行
    at(1.0, function() view():addChars("echo ASCIIHIST\n") end)
    at(1.0, function() view():upLine() end)
    check("T16 上键回溯ASCII命令", function()
        local text = self:_suiteCursorLine()
        assert(text:find("echo ASCIIHIST", 1, true), "行=" .. text)
        return text
    end)

    -- T17 再按 ↓ 越过最新一条: shell 回到空行, 合成侧必须同步清行
    at(0.5, function() view():downLine() end)
    check("T17 下键越过最新→空行", function()
        local text, non_ascii = self:_suiteCursorLine()
        assert(not text:find("ASCIIHIST", 1, true), "行=" .. text)
        assert(non_ascii == 0, "残留" .. non_ascii)
        return "empty"
    end)

    -- T18 EN 逐键字母: 真实键盘一次只来一个字母, 必须立刻发出(整串注入测不出)
    at(0.4, function() view():addChars("a") end)
    at(0.4, function() view():addChars("b") end)
    check("T18 EN逐键ab→屏上出现", function()
        local text = self:_suiteCursorLine()
        assert(text:find("ab", 1, true), "行=" .. text)
        return text
    end)
    at(0.4, function() view():delToStartOfLine() end)

    -- T19 ↑/↓ 混合回溯(两条 ASCII + 交错): ↑=def456, 再↑=echo ASCIIHIST,
    -- ↓=回到 def456 (T16 的命令是套件里最近的一条 ASCII)
    at(0.4, function() view():addChars("def456\n") end)
    at(0.8, function() view():upLine() end)
    at(0.4, function() view():upLine() end)
    check("T19 上×2→更早命令echo ASCIIHIST", function()
        local text = self:_suiteCursorLine()
        assert(text:find("echo ASCIIHIST", 1, true), "行=" .. text)
        return text
    end)
    at(0.5, function() view():downLine() end)
    check("T20 下×1→回def456", function()
        local text = self:_suiteCursorLine()
        assert(text:find("def456", 1, true), "行=" .. text)
        return text
    end)
    at(0.5, function() view():downLine() end)
    check("T21 下×2→空行", function()
        local text = self:_suiteCursorLine()
        assert(not text:find("def456", 1, true), "行=" .. text)
        return "empty"
    end)
    at(0.4, function() view():delToStartOfLine() end)

    at(0.5, function() self:_suiteLog("SUITE DONE") end)
end

-- ==================== VTERM_AUTOTEST=11: zh 默认进终端→切 en→英文可输入 ====================
-- 回归用户报障: 进入终端前软键盘默认为中文, 终端内 🌐 切到英文后无法输入。
function VTermPlugin:_runLayoutSwitchSuite()
    local t = 3.2 -- startTerminal@3s
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() then fn() end
        end)
    end
    local check_id = 0
    local function check(name, fn)
        check_id = check_id + 1
        local id = check_id
        at(0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("CHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    local function screenAll()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        local all = ""
        for r = 0, self.view.rows - 1 do
            local c = 0
            while c < self.view.cols do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                local cp = cell.chars[0]
                if cp >= 32 and cp < 0x10FFFF and cp ~= 0xFFFFFFFF then
                    all = all .. cp2utf8(cp)
                end
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            all = all .. "\n"
        end
        return all
    end

    at(0.1, function()
        local f = io.open(self.path .. "/autotest.log", "w")
        if f then f:write("LAYOUT SUITE START ", os.date("%H:%M:%S"), "\n") f:close() end
    end)

    -- L1 进终端时 zh IME 已包装(默认布局生效), 记录基准行数/条带高
    local rows_zh, bar_zh
    check("L1 进终端zh→IME已包装", function()
        local cur = rawget(self.view, "addChars")
        assert(type(cur) == "table" and cur._vt_ime_active, "addChars=" .. type(cur))
        rows_zh, bar_zh = self.view.rows, self.view.bar_h
        assert(bar_zh and bar_zh > 0, "zh 布局条带应有高度")
        return "ime_active bar=" .. tostring(bar_zh) .. " rows=" .. tostring(rows_zh)
    end)

    -- L2 🌐 切 en(setKeyboardLayout 与官方按钮同路径)→ 兜底边界必须在场。
    -- 旧 bug: IME revert 把类方法写成实例字段, _installInputBoundary 的
    -- rawget 守卫误判"IME 已包装"跳过, 英文字符只进草稿无人提交。
    at(0.5, function() self.view.keyboard:setKeyboardLayout("en") end)
    check("L2 切en→边界已装(_vt_own)+条带归零", function()
        local cur = rawget(self.view, "addChars")
        assert(type(cur) == "table" and cur._vt_own, "addChars=" .. type(cur))
        assert(not cur._vt_ime_active, "IME 标记残留")
        -- 布局自适应: en 无组词需求, 条带高度归零给网格腾行(PTY winsize 同步)
        assert(self.view.bar_h == 0, "bar_h=" .. tostring(self.view.bar_h))
        assert(self.view.rows >= rows_zh, ("rows %s < 基准 %s"):format(self.view.rows, rows_zh))
        return ("boundary_ok bar=0 rows %s→%s"):format(rows_zh, self.view.rows)
    end)

    -- L3 en 布局直通输入: 字符直达 PTY, shell 回显
    at(0.5, function() self.view:addChars("echo VT11OK") end)
    check("L3 en输入echo VT11OK→屏上回显", function()
        -- 长提示符下命令行会折行, 光标行只剩尾段 → 全屏拼接匹配
        local all = screenAll():gsub("\n", "")
        assert(all:find("echo VT11OK", 1, true), "屏:\n" .. all)
        return "found"
    end)

    -- L4 回车执行 → 输出证明端到端通
    at(0.5, function() self.view:addChars("\n") end)
    check("L4 回车→VT11OK 输出", function()
        local all = screenAll()
        assert(all:find("VT11OK", 1, true), "屏:\n" .. all)
        return "found"
    end)

    -- L5 切回 zh → IME 重新包装, 中文组词仍走草稿(往返对称)
    at(0.5, function() self.view.keyboard:setKeyboardLayout("zh_CN") end)
    check("L5 切回zh→IME重新包装+条带恢复", function()
        local cur = rawget(self.view, "addChars")
        assert(type(cur) == "table" and cur._vt_ime_active, "addChars=" .. type(cur))
        assert(self.view.bar_h == bar_zh, "bar_h=" .. tostring(self.view.bar_h) .. " 期望=" .. tostring(bar_zh))
        assert(self.view.rows == rows_zh, ("rows %s ≠ 基准 %s"):format(self.view.rows, rows_zh))
        return ("ime_back bar=%s rows=%s"):format(self.view.bar_h, self.view.rows)
    end)

    -- L6 再切 en → 边界仍在(第二次往返不劣化)
    at(0.5, function() self.view.keyboard:setKeyboardLayout("en") end)
    check("L6a 二次切en状态诊断", function()
        local cur = rawget(self.view, "addChars")
        return ("type=%s own=%s ime=%s sent=%d chars=%d uwrap=%s"):format(
            type(cur), tostring(type(cur) == "table" and cur._vt_own),
            tostring(type(cur) == "table" and cur._vt_ime_active),
            self.view._vt_sent or -1, #self.view.charlist,
            tostring(self.view.keyboard.uwrap_func ~= nil))
    end)
    at(0.3, function() self.view:addChars("echo VT11AGAIN") end)
    at(0.5, function() self.view:addChars("\n") end)
    at(1.0, function() end)
    check("L6b 二次切en→仍可输入", function()
        local all = screenAll()
        assert(all:find("VT11AGAIN", 1, true), "屏:\n" .. all)
        return "found sent=" .. self.view._vt_sent
    end)

    at(0.5, function() self:_suiteLog("SUITE DONE") end)
end

-- ============ VTERM_AUTOTEST=14: 拼音辣条活锚点(registerAnchor)真集成 ============
-- 真实 imebar(带活锚点 API) + 真实 vterm, 全链路验证兼容模式:
--   zh 进终端 → vterm 注册活锚点, 辣条 widget 锚到 vterm 条带矩形;
--   真实推送入口 imebar_bar_push → 锚定条带收到候选串;
--   en → 注销锚点、条带关闭; 切回 zh → 重新接管且矩形/显示都回来;
--   无活锚点 API 的旧版辣条 → 回退静态 mountExternal(v1.5.5 老路径)。
-- 回归点: 以前靠 vterm 自己在 dialog 重建后重挂, 漏挂一次 = 一条空白带。
function VTermPlugin:_runImebarAnchorSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() and self.view then fn() end
        end)
    end
    local check_id = 0
    local function check(name, fn)
        check_id = check_id + 1
        local id = check_id
        at(0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("ACHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    local api = function() return package.loaded["imebar_api"] end
    local real_api = package.loaded["imebar_api"] -- A5 会临时换成 fake, 事后还原用
    -- 锚定的 ImeBar 实例不在公开 API 里, 从 UIManager 窗口栈找(name="imebar")
    local function barWidget()
        for _, e in ipairs(UIManager._window_stack or {}) do
            if e.widget and e.widget.name == "imebar" then return e.widget end
        end
    end
    local function rectStr(r)
        return r and ("%s,%s,%s,%s"):format(r.x, r.y, r.w, r.h) or "nil"
    end

    at(0.1, function() self:_suiteLog("IMEBAR ANCHOR SUITE START") end)

    -- A1 zh: 活锚点被选用, vterm 条带矩形与辣条锚定矩形完全一致, 条带已显示
    -- (等首帧画完再断言: 注册要等 paintTo 拿到 dimen 才是有效矩形)
    at(1.2, function() end)
    check("A1 zh→活锚点注册+矩形一致+已显示", function()
        local a = assert(api(), "imebar_api 缺失")
        assert(type(a.registerAnchor) == "function", "imebar 无活锚点 API(旧版)")
        local v = self.view
        local bar0 = barWidget()
        -- 真机诊断: 无论断言成败, 先把完整几何写日志(排查字条过高/看不到候选)
        self:_suiteLog(("GEO active=%s want=%s bar_h=%s bh=%s bar_dimen=%s bar_ink_h=%s face=%s kb_y=%s scr=%s rect=%s")
            :format(tostring(v._vt_imebar_active), tostring(v._vt_imebar_want), tostring(v.bar_h),
                tostring(a.getBarHeight()), rectStr(bar0 and bar0.dimen),
                tostring(bar0 and bar0.ink_h), tostring(bar0 and bar0.face and bar0.face.size),
                tostring(v.keyboard and v.keyboard.dimen and v.keyboard.dimen.y),
                tostring(Device.screen:getHeight()), rectStr(v:_vtImeBandRect())))
        -- vgroup 结构诊断: 每个直接子元素的 y/h, 以及它内部第一个元素的 y/h
        local vg = self.dialog and self.dialog.vgroup
        if type(vg) == "table" then
            local parts = {}
            for i = 1, #vg do
                local c = vg[i]
                local cy = type(c) == "table" and c.dimen and c.dimen.y
                local ch = type(c) == "table" and c.dimen and c.dimen.h
                local iy, ih
                if type(c) == "table" and c[1] and c[1].dimen then
                    iy, ih = c[1].dimen.y, c[1].dimen.h
                end
                parts[#parts+1] = ("[%d]%s/y%s h%s i=%s/%s/%s"):format(i,
                    tostring(c.name or c.id or "?"), tostring(cy), tostring(ch),
                    tostring(c[1] and (c[1].name or c[1].id or "?")), tostring(iy), tostring(ih))
            end
            self:_suiteLog("VGROUP " .. table.concat(parts, " | "))
        end
        assert(v._vt_imebar_active, "vterm 未进入辣条 widget 模式")
        assert(not v._vt_imebar_want, "want 残留")
        local rect = assert(v:_vtImeBandRect(), "vterm 条带矩形 nil")
        local bar = assert(barWidget(), "条带未显示(UIManager 栈里没有 imebar)")
        local er = bar._external_rect
        assert(rectStr(er) == rectStr(rect), ("锚定矩形 %s ≠ 期望 %s"):format(rectStr(er), rectStr(rect)))
        local bh = a.getBarHeight()
        assert(type(bh) == "number" and bh > 0, "getBarHeight nil")
        -- 几何断言: 条带高度严格 = vterm 给网格预留的 bar_h(不被缝隙撑高,
        -- 也不被外部 getBarHeight 拉高侵入末行), 且紧贴键盘上方(下沿 = 按钮栏顶)。
        assert(rect.h == v.bar_h, ("条带高 %s ≠ vterm bar_h %s(会盖住光标行)"):format(rect.h, v.bar_h))
        -- 用 view 自己的 _vtImeBandBottom()(与 _vtImeBandRect 同源), 别在 vgroup
        -- 里瞎找 y>0 的兄弟 —— 会误取标题栏(y=57)
        local bt_y = v:_vtImeBandBottom()
        assert(rect.y + rect.h == bt_y,
            ("字条没贴键盘: 下沿 %s ≠ 按钮栏顶 %s"):format(rect.y + rect.h, bt_y))
        return ("bar_h=%s rect=%s buttons_top=%s kb_top=%s"):format(
            tostring(bh), rectStr(rect), tostring(bt_y),
            tostring(v.keyboard and v.keyboard.dimen and v.keyboard.dimen.y))
    end)

    -- A2 真实推送入口: 候选串落到锚定条带上(不是 vterm 自绘条)
    at(0.4, function()
        local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
        assert(IME and IME.imebar_bar_push, "引擎无 imebar_bar_push")
        IME.imebar_bar_push("ni hao 你好", false)
    end)
    check("A2 真推送→锚定条带收到候选", function()
        local bar = assert(barWidget(), "条带未显示")
        assert(bar.text == "ni hao 你好", "bar.text=" .. tostring(bar.text))
        return "text ok"
    end)

    -- A2b 真实按键链路: 逐键 n/i 组词 → 条带必须是"你[...]"候选串, 不能空
    -- (用户报「字条在, 但看不到候选字」——直接 push 能过, 真实键盘路径才算数)
    at(0.4, function() if self.view then self.view:addChars("n") end end)
    at(0.4, function() if self.view then self.view:addChars("i") end end)
    at(0.6, function() end)
    check("A2b 真实按键→条带显候选", function()
        local bar = assert(barWidget(), "条带未显示")
        assert(type(bar.text) == "string" and #bar.text > 0,
            "bar.text 为空(候选没推到条带)")
        assert(bar.text:find("你", 1, true), "候选串无「你」: " .. tostring(bar.text))
        local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
        local live = IME and IME._live
        return ("bar.text=%q code=%s lit=%s"):format(
            bar.text:sub(1, 40),
            tostring(live and live.imebar_code), tostring(live and live._literal))
    end)

    -- A2c 视觉取证: 条带区域截图(人工/像素核对"字条里到底画没画字")
    at(0.2, function()
        pcall(function()
            Device.screen:shot("plugins/vterm.koplugin/band_shot.png")
        end)
    end)

    -- A2d 切布局瞬间 kb.dimen.y=0 (addKeys 重建未绘制) 时矩形不得下移压住
    -- vterm 的 Esc/⇄ 按钮栏。临时把 dimen.y 置 0 模拟该瞬间: 旧代码此时跳过按钮栏
    -- 扫描+键盘钳制, bottom 用 fallback 多算一个 off(真机 +22px)压进功能键行;
    -- 修后用「屏高-键盘高」兜底, bottom 必须与正常态完全一致。
    check("A2d 切换瞬间 dimen.y=0 → bottom 不变(不压功能键)", function()
        local v = self.view
        local kb = assert(v.keyboard, "无键盘")
        local d = assert(kb.dimen, "无键盘 dimen")
        local normal = v:_vtImeBandBottom()
        local real_y = d.y
        d.y = 0 -- 模拟 setKeyboardLayout→addKeys 重建后未绘制
        local ok, bottom = pcall(function() return v:_vtImeBandBottom() end)
        d.y = real_y
        assert(ok, "_vtImeBandBottom 崩: " .. tostring(bottom))
        assert(bottom == normal,
            ("dimen.y=0 时 bottom=%s ≠ 正常 %s(下移 %s px 会压功能键)")
            :format(tostring(bottom), tostring(normal), tostring((bottom or 0) - (normal or 0))))
        return ("bottom=%s"):format(tostring(bottom))
    end)

    -- A3 切 en: 注销锚点, 条带关闭, 引擎门控交还
    at(0.5, function() self.view.keyboard:setKeyboardLayout("en") end)
    check("A3 切en→注销锚点+条带关闭", function()
        assert(not self.view._vt_imebar_active, "active 残留")
        assert(self.view.bar_h == 0, "bar_h=" .. tostring(self.view.bar_h))
        assert(barWidget() == nil, "条带仍在屏幕栈里")
        return "released"
    end)

    -- A4 切回 zh: 重新注册, 矩形/显示自动回来(宿主零重挂)
    at(0.5, function() self.view.keyboard:setKeyboardLayout("zh_CN") end)
    check("A4 切回zh→锚点恢复+条带重现", function()
        local v = self.view
        assert(v._vt_imebar_active, "未重新接管")
        local rect = assert(v:_vtImeBandRect(), "矩形 nil")
        local bar = assert(barWidget(), "条带未重现")
        assert(rectStr(bar._external_rect) == rectStr(rect), "矩形不一致")
        return rectStr(rect)
    end)

    -- A5 旧版辣条回退: 临时换成只有 mountExternal 的 API → 必须走静态挂载
    at(0.4, function()
        local v = self.view
        v:_vt_releaseImebar() -- 先交还真实辣条, 别留两条出口
        local fake = { calls = 0 }
        fake.mountExternal = function(kb, rect)
            fake.calls = fake.calls + 1
            fake.rect = rect
            return true
        end
        fake.unmountExternal = function() end
        package.loaded["imebar_api"] = fake
        v:_vt_tryImebar()          -- 走 nextTick 调度
        v:_vt_mountImebarWidget()  -- 再同步调一次, 断言语义确定
        package.loaded["imebar_api"] = real_api -- 立刻还原真 API(保留 fake 表给断言)
        self._fake_api = fake
    end)
    check("A5 旧版API→回退静态mountExternal", function()
        local fake = assert(self._fake_api, "fake 未注入")
        assert(fake.calls >= 1, "mountExternal 未被调用")
        local v = self.view
        assert(v._vt_imebar_active, "回退后未进入 widget 模式")
        assert(rectStr(fake.rect) == rectStr(v:_vtImeBandRect()), "挂载矩形不一致")
        return "mounts=" .. fake.calls
    end)

    -- A6 还原真实 API: 重新用活锚点接管(回退路径不留脏状态)
    at(0.5, function()
        self.view:_vt_releaseImebar() -- fake 的 unmountExternal, 复位 vterm 标志
        self.view:_vt_tryImebar()     -- nextTick 里注册, 给一拍再断言
    end)
    at(0.6, function() end)
    check("A6 还原API→活锚点重新接管", function()
        local a = api()
        assert(type(a.registerAnchor) == "function", "真实 API 未还原")
        assert(self.view._vt_imebar_active, "未重新接管")
        assert(barWidget() ~= nil, "条带未重新显示")
        return "anchored again"
    end)

    at(0.5, function() self:_suiteLog("SUITE DONE") end)
end

-- ======== VTERM_AUTOTEST=15: vim 内的候选条几何/内容(用户报「vim 里也要同样修」) ========
-- shell 与 vim 的界面差异: vim 走 alternate screen + 可能布局切换(键盘重排), 条带
-- 下沿仍必须是按钮栏顶(否则候选字贴顶), 且真实按键要有候选。
function VTermPlugin:_runVimBandSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() and self.view then fn() end
        end)
    end
    local check_id = 0
    local function check(name, fn)
        check_id = check_id + 1
        local id = check_id
        at(0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("BCHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    local view = function() return self.view end
    local function barWidget()
        for _, e in ipairs(UIManager._window_stack or {}) do
            if e.widget and e.widget.name == "imebar" then return e.widget end
        end
    end
    local function buttonsTop()
        local vg = self.dialog and self.dialog.vgroup
        if type(vg) ~= "table" then return end
        local idx
        for i = 1, #vg do
            local c = vg[i]
            if c == self.view or (type(c) == "table" and c[1] == self.view) then idx = i break end
        end
        -- 只看 view 之后的兄弟(第一个是标题栏/本 view 自身, 取它们会误判)
        for i = (idx or 0) + 1, #vg do
            local c = vg[i]
            local y = type(c) == "table" and c[1] and c[1].dimen and c[1].dimen.y
            if y and y > 0 then return y end
        end
    end

    at(0.1, function() self:_suiteLog("VIM BAND SUITE START") end)
    at(0.5, function() view():sendBytes("rm -f /tmp/vt15.txt\n") end)
    at(0.8, function() view():addChars("vim /tmp/vt15.txt") end)
    at(0.8, function() view():addChars("\n") end)
    at(1.5, function() view():addChars("i") end) -- 插入模式(en 布局)
    at(0.5, function() view().keyboard:setKeyboardLayout("zh_CN") end)
    at(0.8, function() view():addChars("n") end)
    at(0.4, function() view():addChars("i") end)
    at(0.8, function() end)

    check("B1 vim内条带高=bar_h且居中", function()
        local v = self.view
        local rect = assert(v:_vtImeBandRect(), "rect nil")
        local bt = assert(buttonsTop(), "找不到按钮栏")
        assert(rect.h == v.bar_h, ("条带高 %s ≠ bar_h %s(被撑高)"):format(rect.h, v.bar_h))
        assert(rect.y + rect.h == bt,
            ("字条没贴键盘: 下沿 %s ≠ 按钮栏顶 %s"):format(rect.y + rect.h, bt))
        assert(v._vt_imebar_active, "未进入辣条 widget 模式")
        return ("rect=%s,%s,%s,%s bt=%s bar_h=%s"):format(
            rect.x, rect.y, rect.w, rect.h, bt, v.bar_h)
    end)
    check("B2 vim内真实按键→条带有候选", function()
        local bar = assert(barWidget(), "条带未显示")
        assert(type(bar.text) == "string" and bar.text:find("你", 1, true),
            "bar.text=" .. tostring(bar.text))
        return bar.text:sub(1, 30)
    end)
    at(0.2, function()
        pcall(function() Device.screen:shot("plugins/vterm.koplugin/vim_band_shot.png") end)
        view():addChars("\27") -- Esc
        view():addChars(":q!\n")
    end)
    at(1.0, function() self:_suiteLog("SUITE DONE") end)
end

-- ====== VTERM_AUTOTEST=16: zh 布局直接进 vim (复现用户「vim 下没字条」) ======
-- 关键差异: 模式15 是 en 启动→进vim→再切zh(切布局会重新触发挂载);
-- 用户真实场景常是 zh 布局直接敲 vim 命令(全程不切布局)。这条路下面
-- orig_set/barFollowKeyboard 的时机不同, 之前没测过。
function VTermPlugin:_runVimZhDirectSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() and self.view then fn() end
        end)
    end
    local check_id = 0
    local function check(name, fn)
        check_id = check_id + 1
        local id = check_id
        at(0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("CCHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    local view = function() return self.view end
    local function barWidget()
        for _, e in ipairs(UIManager._window_stack or {}) do
            if e.widget and e.widget.name == "imebar" then return e.widget end
        end
    end
    local function state(tag)
        local v = self.view
        local bar = barWidget()
        self:_suiteLog(("CSTATE %s active=%s want=%s barvis=%s bar_h=%s layout=%s bar_shown=%s bar_dimen=%s focused=%s"):format(
            tag, tostring(v._vt_imebar_active), tostring(v._vt_imebar_want),
            tostring(v._vt_bar_visible), tostring(v.bar_h),
            tostring(v.keyboard and v.keyboard.layout_setting),
            tostring(bar and bar._shown), tostring(bar and bar.dimen and bar.dimen.y),
            tostring(v.focused)))
        -- vgroup 结构: 各兄弟元素 y/h, 定位按钮栏真实顶沿
        local vg = self.dialog and self.dialog.vgroup
        if type(vg) == "table" then
            local parts = {}
            for i = 1, #vg do
                local c = vg[i]
                local cy = type(c) == "table" and c.dimen and c.dimen.y
                local ch = type(c) == "table" and c.dimen and c.dimen.h
                local iy = (type(c) == "table" and c[1] and c[1].dimen) and c[1].dimen.y or nil
                parts[#parts+1] = ("[%d]%s y=%s h=%s c1y=%s"):format(i,
                    tostring(type(c) == "table" and (c.name or c.id) or "?"),
                    tostring(cy), tostring(ch), tostring(iy))
            end
            self:_suiteLog("VG " .. table.concat(parts, " | "))
        end
    end

    at(0.1, function() self:_suiteLog("VIM ZH-DIRECT SUITE START") end)
    at(0.1, function() state("D0-enter") end)
    -- zh 布局下直接敲 vim 命令(中文键盘也能打 ASCII), 全程不切布局
    at(0.5, function() view():sendBytes("rm -f /tmp/vt16.txt\n") end)
    at(0.8, function() view():addChars("vim /tmp/vt16.txt") end)
    at(0.8, function() view():addChars("\n") end)
    at(1.8, function() end)
    check("C1 vim打开(zh直进)后字条仍在", function()
        state("D1-vim-open")
        local v = self.view
        assert(v._vt_imebar_active, "active=nil (vim 里没接管字条)")
        assert((v.bar_h or 0) > 0, "bar_h=0 (条带高度归零)")
        local bar = assert(barWidget(), "条带 widget 不在窗口栈(没显示)")
        assert(bar._shown, "条带 _shown=false")
        return ("bar_h=%s bar_dimen=%s active=%s"):format(
            tostring(v.bar_h), tostring(bar.dimen and bar.dimen.y), tostring(v._vt_imebar_active))
    end)
    -- 进插入模式, 打拼音
    at(0.4, function() view():addChars("i") end)
    at(0.5, function() end)
    check("C2 插入模式字条仍在", function()
        state("D2-insert")
        local v = self.view
        assert((v.bar_h or 0) > 0, "插入模式 bar_h=0")
        return ("bar_h=%s active=%s"):format(tostring(v.bar_h), tostring(v._vt_imebar_active))
    end)
    at(0.4, function() view():onTextInput("n") end)
    at(0.4, function() view():onTextInput("i") end)
    at(0.6, function() end)
    check("C3 打拼音后条带出现候选", function()
        state("D3-typed")
        local bar = assert(barWidget(), "条带未显示")
        assert(type(bar.text) == "string" and bar.text:find("你", 1, true),
            "bar.text=" .. tostring(bar.text))
        return bar.text:sub(1, 30)
    end)
    at(0.2, function()
        pcall(function() Device.screen:shot("plugins/vterm.koplugin/vim_zh_direct.png") end)
        view():addChars("\27")
        view():addChars(":q!\n")
    end)
    at(1.0, function() self:_suiteLog("SUITE DONE") end)
end


-- ============ VTERM_AUTOTEST=17: 空格选字「候选比拼音码长」提交(用户实测 mm→莫名其妙) ============
-- 用户报障: 中文键盘输入 mm 显候选「莫名其妙[2默默无闻...]」, 按空格预期上词"莫名其妙",
-- 实际第一次空格不上字, 第二次空格才出现且尾部多一个空格, 删除错乱。非 vterm 界面正常
-- ⇒ 引擎无问题, 是 vterm 差分边界把"删码写候选后净增"误判为组词中间态而吞掉。
-- 本套件注入 custom_codes mm→莫名其妙(4字>2码, 必触发净增), 逐键走 IME func 边界。
-- ============ VTERM_AUTOTEST=19: bb 连拍取证(用户手动操作 SSH 会话) ============
-- 触发与用户打字确定性对齐: 轮询 echo.log 增量, 出现首个 WX(用户第一键)即启动连拍。
-- boot+30s 固定延迟已被实测证伪(用户 boot+21s 就打字, 40s 窗口全错过)。
-- 每帧落 SHOT n + 毫秒时间戳(与 pty dbg 同钟), 可与 WX/RX 逐帧对齐。
function VTermPlugin:_runBurstShotSuite()
    local n = 0
    local logger = require("logger")
    local function snap()
        n = n + 1
        pcall(function()
            Device.screen:shot(self.path .. "/frames/f_" .. string.format("%03d", n) .. ".png")
            local ok_t, time = pcall(require, "ui/time")
            local us = ok_t and time and time.realtime and time.realtime() or 0
            self:_suiteLog(string.format("SHOT %03d [%s.%03d]", n, os.date("%H:%M:%S"),
                math.floor(us / 1000) % 1000))
        end)
    end
    pcall(function() require("libs/libkoreader-lfs").mkdir(self.path .. "/frames") end)
    os.execute("rm -f " .. self.path .. "/frames/*.png 2>/dev/null")
    -- 记 echo.log 当前大小, 只认之后的增量里的 WX(旧日志已含 WX, 不能全文搜)
    local ECHO_LOG = self.path .. "/echo.log"
    local s0 = 0
    do
        local f = io.open(ECHO_LOG, "r")
        if f then s0 = f:seek("end") or 0 f:close() end
    end
    self:_suiteLog(string.format("BURST ARMED s0=%d", s0))
    local tries, MAX_TRIES = 0, 1200 -- 0.25s * 1200 = 5min 超时
    local function poll()
        tries = tries + 1
        local grown = false
        local f = io.open(ECHO_LOG, "r")
        if f then
            local size = f:seek("end") or 0
            if size > s0 then
                f:seek("set", s0)
                local delta = f:read("*a") or ""
                if delta:find("WX", 1, true) then grown = true end
                s0 = size
            end
            f:close()
        end
        if grown then
            self:_suiteLog("BURST GO")
            for i = 1, 400 do
                UIManager:scheduleIn(0.05 * i, snap)
            end
            UIManager:scheduleIn(0.05 * 401, function() self:_suiteLog("BURST DONE") end)
        elseif tries < MAX_TRIES then
            UIManager:scheduleIn(0.25, poll)
        else
            self:_suiteLog("BURST TIMEOUT no WX")
        end
    end
    UIManager:scheduleIn(2, poll) -- 插件起来后 2s 开始盯
end

-- ============ VTERM_AUTOTEST=21: 光标列状态探针(219 你好+2间隙取证) ============
-- 每 2s 轮询, view 就绪且状态有变时 dump 精确状态与像素几何:
--   dimen/off/cell_w/cell_h + libvterm 光标(row,col) + 光标行 cell(chars,width)
--   + 输入模型(charlist/charpos/_vt_sent/_vt_line_start)
-- 与 fb 像素对账: 光标块画屏 x = dimen.x + _inner_off + col*cell_w。
-- 若 state col=27 而像素在 col28 → +1 在绘制; 若 state col=28 → +1 在状态。
function VTermPlugin:_runStateProbeSuite()
    local last_key = nil
    local function dump()
        local v = self.view
        if not (v and v.dimen and v.vt_lib and v.vt and v.screen) then
            UIManager:scheduleIn(2, dump)
            return
        end
        local ok, line = pcall(function()
            local state = v.vt_lib.vterm_obtain_state(v.vt)
            local p = ffi.new("VTermPos")
            v.vt_lib.vterm_state_get_cursorpos(state, p)
            local sc = v.vt_lib.vterm_obtain_screen(v.vt)
            local cell = ffi.new("VTermScreenCell")
            local cells = {}
            for c = math.max(0, p.col - 6), math.min(p.col + 6, v.cols - 1) do
                local cp = ffi.new("VTermPos"); cp.row = p.row; cp.col = c
                if v.vt_lib.vterm_screen_get_cell(sc, cp, cell) == 1 then
                    local chars = ""
                    for i = 0, 5 do
                        if cell.chars[i] == 0 then break end
                        chars = chars .. cp2utf8(cell.chars[i])
                    end
                    cells[#cells + 1] = ("%d:w%d:%q"):format(c, cell.width, chars)
                end
            end
            local key = table.concat(cells, " ") .. "|" .. p.row .. "," .. p.col
                .. "|" .. table.concat(v.charlist or {}, "")
            if key == last_key then return nil end
            last_key = key
            local ok_t, time = pcall(require, "ui/time")
            local us = ok_t and time and time.realtime and time.realtime() or 0
            local ts = string.format("[%s.%03d]", os.date("%H:%M:%S"),
                math.floor(us / 1000) % 1000)
            return string.format(
                "%s GEO dimen=%s,%s off=%s cell=%sx%s rows=%s cols=%s bar_h=%s | CUR row=%d col=%d block_x=%.1f | CELLS %s | IME len=%s sent=%s charpos=%s ls=%s bar_line=%q hold=%s snap=%q",
                ts, tostring(v.dimen.x), tostring(v.dimen.y), tostring(v._inner_off),
                tostring(v.cell_w), tostring(v.cell_h), tostring(v.rows), tostring(v.cols),
                tostring(v.bar_h),
                p.row, p.col, (v.dimen.x or 0) + (v._inner_off or 0) + p.col * (v.cell_w or 0),
                table.concat(cells, " "),
                #(v.charlist or {}), tostring(v._vt_sent), tostring(v.charpos),
                tostring(v._vt_line_start), tostring(v._vt_bar_line),
                tostring(v._vt_pe_hold), tostring(v._vt_pe_snap))
        end)
        if ok and line then self:_suiteLog(line) end
        UIManager:scheduleIn(2, dump)
    end
    UIManager:scheduleIn(2, dump)
end

function VTermPlugin:_runSpaceSelectSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() and self.view then fn() end
        end)
    end
    local function state(tag)
        local v = self.view
        local tail = table.concat(v.charlist, "", math.min(v._vt_sent + 1, #v.charlist + 1), #v.charlist)
        self:_suiteLog(("%s len=%d sent=%d tail=%q"):format(tag, #v.charlist, v._vt_sent, tail))
    end
    -- 边界单元测试: 手工复刻 separate() 净增(候选比码长), 直接调
    -- _vtKeyEventEnd(key, before_len), 断言选字提交键(空格/数字)被识别而
    -- 组词中间态(字母/自定义码延续)不误伤。不依赖码表候选内容。
    local function reset()
        local v = self.view
        v.charlist = {}; v._vt_sent = 0; v._vt_line_start = 0
        v.charpos = 1; v._vt_bar_line = nil
    end
    local function result()
        local v = self.view
        return v._vt_sent, #v.charlist, table.concat(v.charlist, "", math.min(v._vt_sent + 1, #v.charlist + 1), #v.charlist)
    end
    at(0.1, function() self:_suiteLog("SPACE-SELECT SUITE START") end)
    -- case1: mm → 空格选字 → 莫名其妙 (2码→4字, 净增)
    at(0.3, function()
        reset(); local v = self.view
        v:_bufAppend("m"); v:_bufAppend("m")
        table.remove(v.charlist); table.remove(v.charlist)
        v:_bufAppend("莫名其妙")
        local before_len = 2
        state("C1-AFTER-SEP")
        v:_vtKeyEventEnd(" ", before_len)
        state("C1-AFTER-END")
        self._s1_sent, self._s1_len, self._s1_tail = result()
    end)
    -- case2: mm → 数字2选字 → 默默无闻 (2码→4字, 净增)
    at(0.3, function()
        reset(); local v = self.view
        v:_bufAppend("m"); v:_bufAppend("m")
        table.remove(v.charlist); table.remove(v.charlist)
        v:_bufAppend("默默无闻")
        local before_len = 2
        state("C2-AFTER-SEP")
        v:_vtKeyEventEnd("2", before_len)
        state("C2-AFTER-END")
        self._s2_sent = select(1, result())
    end)
    -- case3: mmmm → 空格选字 → 莫名其妙呒 (4码→5字, 净增 1; 2026-11-29 用户实测
    -- net_chars>1 旧守卫把它误判组词中间态吞掉 → 首次空格不上字)
    at(0.3, function()
        reset(); local v = self.view
        for _ = 1, 4 do v:_bufAppend("m") end
        for _ = 1, 4 do table.remove(v.charlist) end
        v:_bufAppend("莫名其妙呒")
        v:_vtKeyEventEnd(" ", 4)
        self._s3_sent = select(1, result())
    end)
    -- case4: qq → 空格选字 → 去去 (2码→2字, 净增 0; 码与候选等长的边界)
    at(0.3, function()
        reset(); local v = self.view
        v:_bufAppend("q"); v:_bufAppend("q")
        table.remove(v.charlist); table.remove(v.charlist)
        v:_bufAppend("去去")
        v:_vtKeyEventEnd(" ", 2)
        self._s4_sent = select(1, result())
    end)
    -- 对照 case5: 自定义编码延续 k8sjk 的 8 (净增 1 个 ASCII, 必须不误放行)
    at(0.3, function()
        reset(); local v = self.view
        v:_bufAppend("k"); v:_bufAppend("8"); v:_bufAppend("s")
        v:_vtKeyEventEnd("8", 2) -- appended="8" 无汉字 → 组词中间态, sent 不动
        self._s5_sent = select(1, result())
    end)
    local check_id = 0
    local function check(name, fn)
        check_id = check_id + 1
        local id = check_id
        at(0.1, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("SCHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    check("S1 空格选字净增提交", function()
        local sent, len, tail = self._s1_sent, self._s1_len, self._s1_tail
        assert(sent == 4 and len == 4 and tail == "", "sent=" .. tostring(sent) .. " len=" .. tostring(len) .. " tail=" .. tostring(tail))
        return "sent=4"
    end)
    check("S3 净增1(4码5字)首次空格提交", function()
        assert(self._s3_sent == 5, "sent 应为 5, 实为 " .. tostring(self._s3_sent))
        return "sent=5"
    end)
    check("S4 净增0(码候选等长)首次空格提交", function()
        assert(self._s4_sent == 2, "sent 应为 2, 实为 " .. tostring(self._s4_sent))
        return "sent=2"
    end)
    check("S5 ASCII 码延续不放行", function()
        assert(self._s5_sent == 0, "sent 应保持 0, 实为 " .. tostring(self._s5_sent))
        return "sent=0"
    end)
    check("S2 数字选字净增提交", function()
        -- 这是最后执行的一次 case(case3 之后), 需重跑 case2 才拿得到值 —— 改在 case2 后立刻存快照
        local sent2 = self._s2_sent
        assert(sent2 == 4, "数字选字 sent 应为 4, 实为 " .. tostring(sent2))
        return "数字选字 sent=4"
    end)
    at(0.3, function() self:_suiteLog("SUITE DONE") end)
end

-- busybox vi 全屏编辑: 中文(删1字)/Eng(删1字符)/中文(删到行首), 过程屏面无残影,
-- :wq 落盘后 od 校验字节层(被删字符不得残留)。
function VTermPlugin:_runVimSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() then fn() end
        end)
    end
    local check_id = 0
    local function check(name, fn)
        check_id = check_id + 1
        local id = check_id
        at(0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("VCHECK%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end
    local view = function() return self.view end
    -- 全屏文本(逐行, 宽字符跳续格)
    local function screenAll()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        local rows = {}
        for r = 0, self.view.rows - 1 do
            local line, c = "", 0
            while c < self.view.cols do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                local cp = cell.chars[0]
                if cp >= 32 and cp < 0x10FFFF and cp ~= 0xFFFFFFFF then
                    line = line .. cp2utf8(cp)
                end
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            rows[#rows + 1] = line
        end
        return table.concat(rows, "\n"), rows
    end
    -- 缓冲首行(vi 的 row0)是否干净: 除空格外无任何可见字符
    local function row0Clean()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        for c = 0, self.view.cols - 1 do
            pos.row, pos.col = 0, c
            self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
            local cp = cell.chars[0]
            if cp ~= 0 and cp ~= 32 and cp ~= 0xFFFFFFFF then
                return false, cp2utf8(cp)
            end
        end
        return true
    end

    at(0.1, function()
        local f = io.open(self.path .. "/autotest.log", "a")
        if f then f:write("VIM SUITE START\n") f:close() end
    end)

    -- 启动 vi (先删旧文件: 上一轮套件留下的内容会占满首行, 使 V6 误判残留)
    at(0.2, function() view():sendBytes("rm -f /tmp/vt5.txt\n") end)
    at(0.5, function() view():addChars("vim /tmp/vt5.txt") end)
    at(0.6, function() view():addChars("\n") end)
    at(1.5, function() view():addChars("i") end) -- 插入模式

    -- V1 输入中文 → 屏上出现
    at(0.6, function() view():addChars("好") end)
    check("V1 vi输入好→屏上出现", function()
        local all = screenAll()
        assert(all:find("好", 1, true), "屏:\n" .. all)
        return "ok"
    end)

    -- V2 删除一个中文字 → 屏上消失且无残影
    at(0.5, function() view():delChar() end)
    check("V2 vi删中文字→全屏无残留", function()
        local all = screenAll()
        assert(not all:find("好", 1, true), "好残留:\n" .. all)
        return "ok"
    end)

    -- V3 输入 Eng
    at(0.4, function() view():addChars("abc") end)
    check("V3 vi输入abc→屏上出现", function()
        local all = screenAll()
        assert(all:find("abc", 1, true), "屏:\n" .. all)
        return "ok"
    end)

    -- V4 删除一个 Eng 字符
    at(0.5, function() view():delChar() end)
    check("V4 vi删c→剩ab", function()
        local all = screenAll()
        assert(all:find("ab", 1, true), "屏:\n" .. all)
        assert(not all:find("abc", 1, true), "c残留:\n" .. all)
        return "ok"
    end)

    -- V5 再输入中文 → ab好
    at(0.4, function() view():addChars("好") end)
    check("V5 vi再输好→ab好", function()
        local all = screenAll()
        assert(all:find("ab好", 1, true), "屏:\n" .. all)
        return "ok"
    end)

    -- V6 删除到行首(好,a,b 共3字) → 全部删净, 首行干净
    at(0.5, function() view():delChar() end)
    at(0.5, function() view():delChar() end)
    at(0.5, function() view():delChar() end)
    check("V6 vi删到行首→首行全净", function()
        local ok, ch = row0Clean()
        assert(ok, "首行残留: " .. tostring(ch))
        return "ok"
    end)

    -- V7 删净后输入 测试 → 落盘 → 字节校验(被删的好不得在文件里)
    at(0.4, function() view():addChars("测试") end)
    check("V7 vi输入测试→屏上出现", function()
        local all = screenAll()
        assert(all:find("测试", 1, true), "屏:\n" .. all)
        return "ok"
    end)
    at(0.5, function() view():addChars("\27") end)   -- Esc
    at(0.5, function() view():addChars(":wq\n") end) -- 落盘退出
    at(1.2, function() view():addChars("od -An -tx1 /tmp/vt5.txt\n") end)
    at(1.8, function() end) -- 等 od 输出渲染
    check("V8 od字节校验=测试UTF8且无好残留", function()
        local all = screenAll()
        assert(all:find("e6 b5 8b", 1, true), "缺支字节:\n" .. all)
        assert(all:find("e8 af 95", 1, true), "缺试字节:\n" .. all)
        assert(not all:find("e5 a5 bd", 1, true), "文件残留好字节:\n" .. all)
        return "bytes ok"
    end)

    at(0.5, function() self:_suiteLog("VIM SUITE DONE") end)
end

-- ==================== VTERM_AUTOTEST=12: vim 内真实 IME 多字词提交 ====================
-- 复现"输入 支持中文 只显示 中文": 在 vim 插入模式用 zh_CN 拼音真实按键
-- (zhichi→空格, zhongwen→空格) 逐词提交, 断言两个词都到达 PTY。
function VTermPlugin:_runImeVimSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() and self.view then fn() end
        end)
    end
    local view = function() return self.view end
    local function screenAll()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        local all = ""
        for r = 0, self.view.rows - 1 do
            local c = 0
            while c < self.view.cols do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                local cp = cell.chars[0]
                if cp >= 32 and cp < 0x10FFFF and cp ~= 0xFFFFFFFF then
                    all = all .. cp2utf8(cp)
                end
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            all = all .. "\n"
        end
        return all
    end
    local function state(tag)
        local v = self.view
        local tail = table.concat(v.charlist, "", math.min(v._vt_sent + 1, #v.charlist + 1), #v.charlist)
        self:_suiteLog(("%s len=%d sent=%d ls=%s pos=%s tail=%q"):format(tag,
            #v.charlist, v._vt_sent, tostring(v._vt_line_start), tostring(v.charpos), tail))
    end
    local function keys(list, gap)
        for _, k in ipairs(list) do
            at(gap or 0.4, function() view():addChars(k) end)
        end
    end

    at(0.1, function() self:_suiteLog("IME-VIM SUITE START") end)
    -- 本地 shell EN 逐键(用户报障场景: 一次一个字母, 必须逐字显示)
    at(1.0, function() view():addChars("a") end)
    at(0.5, function() view():addChars("b") end)
    at(0.6, function()
        local text = self:_suiteCursorLine()
        self:_suiteLog("IME-VIM 本地shell逐键: " .. ((text:find("ab", 1, true)) and "PASS" or "FAIL"))
    end)
    at(0.4, function() view():delToStartOfLine() end)
    at(0.5, function() view():sendBytes("rm -f /tmp/vt12.txt\n") end)
    at(0.8, function() view():addChars("vim /tmp/vt12.txt") end)
    at(0.8, function() view():addChars("\n") end)
    at(2.0, function() view():addChars("i") end) -- 插入模式(en 布局)
    -- EN 逐键字母: 真实键盘一次一个字母, 必须立刻出现在 vim 里
    at(0.5, function() view():addChars("A") end)
    at(0.5, function() view():addChars("B") end)
    at(0.6, function()
        local all = screenAll()
        self:_suiteLog("IME-VIM EN逐键: " .. ((all:find("AB", 1, true)) and "PASS" or "FAIL"))
    end)
    at(0.4, function() view():delChar() end)
    at(0.4, function() view():delChar() end)
    at(0.8, function() view().keyboard:setKeyboardLayout("zh_CN") end)
    keys({ "z", "h", "i", "c", "h", "i", " " }, 0.5) -- 支持
    at(0.8, function() state("AFTER-WORD1") end)
    keys({ "z", "h", "o", "n", "g", "w", "e", "n", " " }, 0.5) -- 中文
    -- CJK 退格: 1 次 ⌫ 必须删净 1 个汉字(vi 字节级需 3×\x7f, 宽字符 vim 需 1 个)
    at(0.5, function() view():delChar() end)
    at(0.6, function()
        local all = screenAll()
        self:_suiteLog("IME-VIM CJK退格: " .. ((not all:find("文", 1, true)
            or all:find("支持中", 1, true)) and "PASS" or "FAIL"))
    end)
    at(0.8, function()
        state("AFTER-WORD2")
        local all = screenAll()
        self:_suiteLog("SCREEN2:\n" .. all)
        local ok = pcall(function()
            assert(all:find("支持中", 1, true) and not all:find("支持中文", 1, true), "删除后屏幕应为 支持中")
        end)
        self:_suiteLog("IME-VIM 屏上两词: " .. (ok and "PASS" or "FAIL"))
    end)
    -- 落盘 + 十六进制校验: 直接看 vim 缓冲区里到底存了哪些字
    at(0.6, function() view().keyboard:setKeyboardLayout("en") end)
    at(0.5, function() view():addChars("\27") end)      -- Esc
    at(0.5, function() view():addChars(":wq\n") end)    -- 落盘退出
    at(1.5, function() view():addChars("od -An -tx1 /tmp/vt12.txt\n") end)
    at(2.0, function()
        local all = screenAll()
        local ok = pcall(function()
            assert(all:find("e6 94 af e6 8c 81 e4 b8 ad", 1, true),
                "文件字节不是 支持中")
        end)
        self:_suiteLog("IME-VIM 落盘字节: " .. (ok and "PASS" or "FAIL"))
    end)
    at(0.6, function()
        self:_suiteLog("IME-VIM SUITE DONE") -- 收尾自动撤掉 imetest.on(见 _suiteLog)
    end)
end

-- ==================== VTERM_AUTOTEST=13: vim 中文折行行末残留空格复现 ====================
-- 用户报障: vim 中文换行后行末残留空格。三路定位:
--   文件真有空格(od 出现 0x20 字节) = 输入路径 bug;
--   屏幕行尾是真空格(cp==0x20, screenAll 可见) = vi 重绘补空格(显示层);
--   屏幕行只是提前断行(screenAll 无空格) = busybox vi 字节列模型提前换行(固有天花板)。
function VTermPlugin:_runVimWrapSuite()
    local t = 3.2
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.pty and self.pty:isAlive() and self.view then fn() end
        end)
    end
    local view = function() return self.view end
    local function screenAll()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        local all = ""
        for r = 0, self.view.rows - 1 do
            local c = 0
            while c < self.view.cols do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                local cp = cell.chars[0]
                if cp >= 32 and cp < 0x10FFFF and cp ~= 0xFFFFFFFF then
                    all = all .. cp2utf8(cp)
                end
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            all = all .. "\n"
        end
        return all
    end
    -- 每行最长的连续空格符 run(cp==0x20 的格子; 空格子 cp==0 不算)
    local function rowTrails()
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        local out = {}
        for r = 0, self.view.rows - 1 do
            local run, maxrun = 0, 0
            local c = 0
            while c < self.view.cols do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                if cell.chars[0] == 0x20 then
                    run = run + 1
                    if run > maxrun then maxrun = run end
                else
                    run = 0
                end
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            out[r] = maxrun
        end
        return out
    end

    at(0.1, function()
        -- 字节流日志(pty.lua 载入时读 flag): 本轮先建, 套件尾删除
        local f = io.open(self.path .. "/echo.dbg.on", "w")
        if f then f:close() end
        self:_suiteLog("WRAP SUITE START")
    end)
    at(0.8, function() view():sendBytes("rm -f /tmp/vt13.txt\n") end)
    at(0.8, function() view():addChars("vim /tmp/vt13.txt") end)
    at(0.8, function() view():addChars("\n") end)
    at(2.0, function() view():addChars("i") end) -- 插入模式(en 布局)
    -- 30 个汉字(90 字节, 显示 60 格) + END: 网格 40 列必折行
    at(0.8, function()
        view():addChars(string.rep("你", 30) .. "END")
    end)
    at(1.5, function()
        local trails, dump = rowTrails(), {}
        for r, n in ipairs(trails) do
            if n > 0 then dump[#dump + 1] = ("r%d=%d"):format(r - 1, n) end
        end
        self:_suiteLog("WRAP TRAIL-SPACES: " .. (dump[1] and table.concat(dump, " ") or "none"))
        -- 行 0..3 逐格 hex dump(cp:宽), 消除 UTF-8 文本歧义
        local cell, pos = ffi.new("VTermScreenCell"), ffi.new("VTermPos")
        for r = 0, 3 do
            local parts = {}
            local c = 0
            while c < self.view.cols and c < 64 do
                pos.row, pos.col = r, c
                self.vt_lib.vterm_screen_get_cell(self.screen, pos, cell)
                parts[#parts + 1] = string.format("%x/%d", tonumber(cell.chars[0]) or 0,
                    tonumber(cell.width) or 0)
                if tonumber(cell.width) == 2 then c = c + 2 else c = c + 1 end
            end
            self:_suiteLog(("WRAP CELLS r%d: %s"):format(r, table.concat(parts, " ")))
        end
        local all = screenAll()
        self:_suiteLog("WRAP SCREEN:\n" .. all)
        local ok = pcall(function()
            assert(all:find("你", 1, true), "屏上应有汉字")
        end)
        self:_suiteLog("WRAP 屏上汉字: " .. (ok and "PASS" or "FAIL"))
        pcall(function()
            require("device").screen:shot(self.path .. "/vt13_vim.png")
        end)
    end)
    at(0.6, function() view():addChars("\27") end)   -- Esc
    at(0.5, function() view():addChars(":wq\n") end) -- 落盘退出
    at(1.5, function() view():addChars("wc -c < /tmp/vt13.txt\n") end)
    at(2.0, function()
        local all = screenAll()
        -- 文件应恰 94 字节(30×3 + END 3 + \n 1), 94 出现在屏上 = 干净
        local ok = pcall(function()
            assert(all:find("94", 1, true), "wc -c 应为 94")
        end)
        self:_suiteLog("WRAP 文件字节数94: " .. (ok and "PASS" or "FAIL"))
        self:_suiteLog("WRAP WC:\n" .. all)
    end)
    at(0.6, function()
        pcall(function()
            os.remove(self.path .. "/echo.dbg.on")
        end)
        self:_suiteLog("WRAP SUITE DONE") -- 收尾自动撤掉 imetest.on(见 _suiteLog)
    end)
end

-- ==================== VTERM_AUTOTEST=8: 快捷栏改版回归 ====================
-- 断言: 按钮条组成(Ctrl-C 已删 / ⌨ / ⇆ / ⇕ 在位), Ctrl 下划线状态,
--       方向手势开关能注册与撤销, Scrollback 开关能把 ↑/↓ 切到本地历史。
function VTermPlugin:_runToolbarSuite()
    local t = 3.4
    local function at(dt, fn)
        t = t + dt
        UIManager:scheduleIn(t, function()
            if self.view then fn() end
        end)
    end
    local n = 0
    local function check(name, fn)
        n = n + 1
        local id = n
        at(0.05, function()
            local ok, detail = pcall(fn)
            self:_suiteLog(("TB%02d %s: %s | %s"):format(id, name, ok and "PASS" or "FAIL", tostring(detail)))
        end)
    end

    at(0.1, function()
        local f = io.open(self.path .. "/autotest.log", "w")
        if f then f:write("TOOLBAR SUITE START\n") f:close() end
    end)

    -- 按钮文字收集(ButtonTable 把结果存在 self.buttons_layout, 每行一个 table)
    local function buttonTexts()
        local texts = {}
        local bt = self.dialog and self.dialog.button_table
        if not bt or not bt.buttons_layout then return texts end
        for _, row in ipairs(bt.buttons_layout) do
            for _, b in ipairs(row) do
                if type(b) == "table" and b.text then texts[#texts + 1] = tostring(b.text) end
            end
        end
        return texts
    end

    check("TB1 Ctrl-C 已删除", function()
        for _, tx in ipairs(buttonTexts()) do
            assert(not tx:find("Ctrl-C", 1, true), "仍有 Ctrl-C: " .. tx)
        end
        return "ok"
    end)

    check("TB2 新按钮在位(⌨/⇆/⇕)", function()
        local want = { ["⌨"] = false, ["⇆"] = false, ["⇕"] = false }
        for _, tx in ipairs(buttonTexts()) do
            for k in pairs(want) do if tx:find(k, 1, true) then want[k] = true end end
        end
        for k, v in pairs(want) do assert(v, "缺按钮 " .. k) end
        return "ok"
    end)

    check("TB3 Ctrl 挂起→按钮灰底, 用掉自动复位(灰底清除)", function()
        local v = self.view
        assert(v._vt_ctrl_btn, "按钮引用未抓到(findBtn 失败)")
        v:_setCtrlPending(true)
        self:_setBtnGray(v._vt_ctrl_btn, true)
        v:_ctrlWrite("c") -- Ctrl 生效: 发 \x03 并触发复位回调
        assert(not v:_ctrlPending(), "Ctrl 应被消费")
        assert(v._vt_ctrl_btn.text == "Ctrl", "按钮文案应保持 Ctrl: " .. tostring(v._vt_ctrl_btn.text))
        return "ok"
    end)

    check("TB4 方向手势开关: 开→注册, 关→撤销", function()
        local v = self.view
        -- 默认态(全新会话从未切过 ⇆)也必须已注册上下滑处理器:
        -- 启动路径现在走 setArrowGestures(false)(⇕ 翻页依赖它)
        assert(v.ges_events and v.ges_events.VTermSwipe and v.ges_events.VTermPan,
            "默认态手势未注册")
        v:setArrowGestures(true)
        assert(v._vt_arrows and v.ges_events and v.ges_events.VTermSwipe, "手势未注册")
        v:setArrowGestures(false)
        assert(not v._vt_arrows, "开关未复位")
        -- ⇆ 关: 一次拖动一发 —— swipe(快甩) + pan(墨水屏慢速拖动)都要在位,
        -- 连发状态机(hold_pan)不需要
        assert(v.ges_events.VTermSwipe, "⇆关时 swipe 应保留(上下滑动)")
        assert(v.ges_events.VTermPan and v.ges_events.VTermPanRelease
            and v.ges_events.VTermTouch, "⇆关时 pan/touch 应注册")
        -- v1.3.1 起 ⇆关也注册 hold_pan/hold_release(长按后滑动补齐, 手势路由修复)
        assert(v.ges_events.VTermHoldPan and v.ges_events.VTermHoldPanRelease,
            "⇆关时 hold_pan/hold_release 应保持注册")
        return "ok (swipe+pan 一次一发)"
    end)

    check("TB5 方向手势映射: 左/右/上/下 → 方向键", function()
        local v = self.view
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:setArrowGestures(true)
        for _, d in ipairs({ "left", "right", "up", "down" }) do
            v:onVTermSwipe(nil, { direction = d })
        end
        v._vt_write = orig
        assert(sent[1] == "\27[D" and sent[2] == "\27[C" and sent[3] == "\27[A" and sent[4] == "\27[B",
            table.concat(sent, "|"))
        return table.concat(sent, "|")
    end)

    check("TB6 Scrollback 关: ↑/↓ 走远端翻页", function()
        local v = self.view
        v._vt_sb_mode = false
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:scrollUp(false)
        v:scrollDown(false)
        v._vt_write = orig
        assert(sent[1] == "\27[5~" and sent[2] == "\27[6~", table.concat(sent, "|"))
        return table.concat(sent, "|")
    end)

    -- 先让 shell 吐够屏数, TB7 才有历史可翻
    at(0.1, function() self.view:sendBytes("seq 1 40\n") end)
    at(2.0, function() end)

    check("TB7 Scrollback 开 + 有历史: ↑ 翻本地历史", function()
        local v = self.view
        v._vt_sb_mode = true
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        local depth = v._vt_sb and v._vt_sb:depth() or 0
        local moved = v._vt_sb and v._vt_sb:scrollUp(1) or 0
        v:scrollDown(false) -- 回到底
        v._vt_write = orig
        assert(depth > 0, "没有历史行可翻(depth=0)")
        assert(moved == 1, "scrollUp 未取到历史行")
        assert(#sent == 0, "本地翻看不应给 PTY 发字节: " .. table.concat(sent, "|"))
        return "depth=" .. depth
    end)

    check("TB8 手势真实派发: 对话框层收 Gesture Event → 方向键", function()
        local v = self.view
        local Geom = require("ui/geometry")
        local Event = require("ui/event")
        v:setArrowGestures(true)
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        -- 真实链路: Input 把裸 ges 表包成 Event:new("Gesture", ges) 再进
        -- handleEvent → WidgetContainer 逐层转发 → InputContainer:onGesture
        -- → ges_events 匹配 → onVTermSwipe
        self.dialog:handleEvent(Event:new("Gesture", {
            ges = "swipe",
            direction = "left",
            pos = Geom:new{ x = v.dimen.x + 40, y = v.dimen.y + 40 },
        }))
        v._vt_write = orig
        v:setArrowGestures(false)
        assert(sent[1] == "\27[D", "swipe left 未到达 view, sent=" .. table.concat(sent, "|"))
        return "reached"
    end)

    check("TB9 ⌨ 收放: 点击重建对话框(键盘+按钮栏同步, view 换新)", function()
        local v0 = self.view
        local bt = self.dialog and self.dialog.button_table
        assert(bt and bt.buttons_layout, "ButtonTable 不存在")
        local kb_btn
        for _, row in ipairs(bt.buttons_layout) do
            for _, b in ipairs(row) do
                if type(b) == "table" and b.text == "⌨" then kb_btn = b end
            end
        end
        assert(kb_btn and kb_btn.callback, "⌨ 按钮或回调未找到")
        local t0 = v0:isKeyboardVisible()
        kb_btn:callback() -- 与真机点击同路径: ButtonTable 分发 → _toggleKeyboardBar
        local v1 = self.view
        assert(v1 ~= v0, "对话框应已重建(view 换新)")
        local t1 = v1:isKeyboardVisible()
        assert(t1 == (not t0), "键盘可见性未翻转: " .. tostring(t0) .. "→" .. tostring(t1))
        assert(v1._vt_collapsed == (not t1), "collapsed=" .. tostring(v1._vt_collapsed)
            .. " dlg_kb=" .. tostring(self.dialog.keyboard_visible)
            .. " t0=" .. tostring(t0) .. " t1=" .. tostring(t1))
        assert(v1.vt and v1._vt_sb and v1._vt_write, "重建后终端状态未重挂")
        kb_btn:callback() -- 旧按钮的闭包仍指 plugin, 复原同样有效
        local v2 = self.view
        assert(v2:isKeyboardVisible() == t0, "复原失败")
        return tostring(t0) .. "→" .. tostring(t1) .. "→" .. tostring(t0)
            .. " rows " .. v0.rows .. "→" .. v1.rows .. "→" .. v2.rows
            .. " h " .. tostring(v0.height) .. "→" .. tostring(v1.height) .. "→" .. tostring(v2.height)
    end)

    check("TB10 松手事件名: hold_release(单指标准名, 错名松手不停)", function()
        local v = self.view
        v:setArrowGestures(true)
        local ok
        for _, gr in ipairs(v.ges_events.VTermHoldPanRelease or {}) do
            if gr.ges == "hold_release" then ok = true end
        end
        v:setArrowGestures(false)
        assert(ok, "VTermHoldPanRelease 未注册 hold_release 事件")
        return "hold_release"
    end)

    check("TB11 翻看态发方向键: 自动滚回实时帧再发(否则 shell 响应被历史帧遮住)", function()
        local v = self.view
        v:setArrowGestures(true)
        v._vt_sb_mode = true
        assert(v._vt_sb and v._vt_sb:scrollUp(1) == 1, "无历史可翻")
        assert(v._vt_sb:isScrolling(), "应处于翻看态")
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:onVTermSwipe(nil, { direction = "left" })
        v._vt_write = orig
        v:setArrowGestures(false)
        assert(not v._vt_sb:isScrolling(), "发方向键后应已滚回实时帧")
        assert(sent[1] == "\27[D", "方向键应发出: " .. (sent[1] or "none"))
        v:scrollDown(false)
        return "live+sent"
    end)

    check("TB11b ⇕ 开启: 上下滑=本地翻页(等效 PageUp/PageDown), 不动 PTY", function()
        local v = self.view
        v:setArrowGestures(true)
        v._vt_sb_mode = true
        local depth = v._vt_sb:depth()
        assert(depth > 0, "无历史可翻")
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:onVTermSwipe(nil, { direction = "north" }) -- 上滑=PageUp
        assert(v._vt_sb:isScrolling(), "上滑后应处于翻看态")
        v:onVTermSwipe(nil, { direction = "south" }) -- 下滑=PageDown
        v._vt_write = orig
        v:setArrowGestures(false)
        v:scrollDown(false) -- 回实时帧
        assert(#sent == 0, "翻页不应给 PTY 发字节: " .. table.concat(sent, "|"))
        return "paged depth=" .. depth
    end)

    check("TB12 慢速拖动 pan: 注册且走节流方向键(墨水屏滑动普遍判成 pan 而非 swipe)", function()
        local v = self.view
        v:setArrowGestures(true)
        assert(v.ges_events.VTermPan and v.ges_events.VTermPanRelease, "pan 手势未注册")
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:onVTermPan(nil, { direction = "right" }) -- 首下立即发
        v:onVTermPan(nil, { direction = "right" }) -- 同方向节流(不发)
        v:onVTermPan(nil, { direction = "left" })  -- 换向立即发
        v:onVTermPanRelease(nil, {})
        v._vt_write = orig
        v:setArrowGestures(false)
        assert(sent[1] == "\27[C" and sent[2] == "\27[D",
            "pan 方向键序列错: " .. table.concat(sent, "|"))
        assert(#sent == 2, "同方向节流失效或松手后仍重复: " .. #sent)
        return table.concat(sent, "|")
    end)

    check("TB13 手势范围: 起点在网格即命中(终点滑出网格顶部/入键盘也不丢)", function()
        local Geom = require("ui/geometry")
        local v = self.view
        v:setArrowGestures(true)
        local gr = v.ges_events.VTermPan[1]
        local g = v.ges_events and v:_gridRegion()
        local in_grid = Geom:new{ x = g.x + 10, y = g.y + 10 }
        local up_out = Geom:new{ x = g.x + 10, y = math.max(1, g.y - 20) } -- 网格上方(标题区)
        local down_out = Geom:new{ x = g.x + 10, y = g.y + g.h + 60 }     -- 网格下方(键盘区)
        local ok1 = gr:match{ ges = "pan", pos = in_grid, start_pos = in_grid }
        local ok2 = gr:match{ ges = "pan", pos = up_out, start_pos = in_grid }
        local ok3 = gr:match{ ges = "pan", pos = down_out, start_pos = in_grid }
        local ok4 = gr:match{ ges = "pan", pos = up_out, start_pos = up_out }
        local ok5 = gr:match{ ges = "tap", pos = in_grid, start_pos = in_grid } -- 事件名不同
        v:setArrowGestures(false)
        assert(ok1, "网格内应命中")
        assert(ok2 and ok3, "起点在网格、终点出界应命中(上/下)")
        assert(not ok4, "全在网格外不应命中")
        assert(not ok5, "事件名不同不应命中(否则 tap 等触摸被手势吃掉)")
        return "start_pos"
    end)

    check("TB14 罗盘方向词映射: south/north/east/west(+对角主轴) → 方向键(真机 ges.log 实证)", function()
        local v = self.view
        local cases = {
            { "south", "\27[B" }, { "north", "\27[A" }, { "east", "\27[C" }, { "west", "\27[D" },
            { "south_east", "\27[B" }, { "northwest", "\27[A" }, -- 对角垂直轴优先
            { "down", "\27[B" }, { "left", "\27[D" }, -- 兼容注入测试词
        }
        for _, c in ipairs(cases) do
            assert(v:_arrowSeq(c[1]) == c[2], c[1] .. " → " .. tostring(v:_arrowSeq(c[1])))
        end
        return "compass"
    end)

    check("TB15 连发模型: 同向只发一次; 停住满 1s 事件驱动连发; 抬起停止", function()
        local v = self.view
        v._vt_sb_mode = false -- 本测试验证纯方向词映射, 关掉 ⇕ 翻页路由
        v:setArrowGestures(true)
        local sent = {}
        local orig = v._vt_write
        local orig_now = require("ui/time").now
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:onVTermPan(nil, { direction = "south" }) -- 首键
        v:onVTermPan(nil, { direction = "south" }) -- 同向不发
        v:onVTermPan(nil, { direction = "east" })  -- 换向再发一次
        assert(#sent == 2 and sent[1] == "\27[B" and sent[2] == "\27[C",
            "滑动模型序列: " .. table.concat(sent, "|"))
        -- 停住 -> 启动固定节拍连发时钟(_startRepeatClock), 抬起即停
        -- (⚠️旧断言走定时器/事件驱动模型, 现为固定节拍时钟)
        local Geom15 = require("ui/geometry")
        local c15 = Geom15:new{ x = 300, y = 300 }
        v:onVTermPan(nil, { direction = "east", pos = c15 })
        v:onVTermPan(nil, { direction = "east", pos = c15 }) -- 停住: 起连发时钟
        assert(v._vt_repeat_task ~= nil, "停住应启动连发时钟")
        v:_stopArrowRepeat() -- 手指抬起
        assert(not v._vt_arrow_dir and not v._vt_still_since, "抬起应立即停")
        v._vt_write = orig
        v:setArrowGestures(false)
        return "single+hold+stop"
    end)

    check("TB16 停顿判定: 抖动(<阈值)不重置停住起点(真机按住不动 pos 仍微动 1~4px)", function()
        local Geom = require("ui/geometry")
        local v = self.view
        v._vt_sb_mode = false -- 本测试验证纯方向词映射, 关掉 ⇕ 翻页路由
        v:setArrowGestures(true)
        -- 本测试验证**非连发态**(无时钟)的停住/抖动/真移动判定;
        -- 连发期间另有宽门槛(REPEAT_MOVE_PX), 不在此测
        v:onVTermPan(nil, { direction = "south", pos = Geom:new{ x = 100, y = 100 } }) -- 建基准+设方向
        v._vt_repeat_task = nil -- 摘掉时钟, 回到非连发判定分支
        v:onVTermPan(nil, { direction = "south", pos = Geom:new{ x = 105, y = 103 } }) -- 抖动 ~6px
        local still0 = v._vt_still_since
        assert(still0 ~= nil, "抖动应进入停住态(起算停住起点)")
        v:onVTermPan(nil, { direction = "south", pos = Geom:new{ x = 105, y = 104 } }) -- 又一抖动
        assert(v._vt_still_since == still0, "抖动不应重置停住起点")
        v._vt_repeat_task = nil -- 防连发宽门槛干扰
        v:onVTermPan(nil, { direction = "south", pos = Geom:new{ x = 140, y = 160 } }) -- 真移动 ~50px
        assert(v._vt_still_since == nil, "真移动应清空停住起点(重新计时)")
        v:setArrowGestures(false)
        return "jitter-ok"
    end)

    check("TB17 滑出网格终止: 手指拖出网格区即停状态机(键盘上按删除不误连发)", function()
        local Geom = require("ui/geometry")
        local v = self.view
        v._vt_sb_mode = false -- 本测试验证纯方向词映射, 关掉 ⇕ 翻页路由
        v:setArrowGestures(true)
        local g = v:_gridRegion()
        v:onVTermPan(nil, { direction = "south", pos = Geom:new{ x = g.x + 50, y = g.y + 50 } })
        assert(v._vt_arrow_dir, "网格内滑动应设方向")
        v:onVTermPan(nil, { direction = "south", pos = Geom:new{ x = g.x + 50, y = g.y + g.h + 100 } })
        assert(v._vt_arrow_dir == nil, "拖出网格应终止状态机")
        assert(v._vt_repeat_task == nil, "出网格后连发不应启动")
        v:setArrowGestures(false)
        return "out-stop"
    end)

    check("TB18 抬起作废停顿计时: pan 后 swipe 不双发、方向清空、连发不启动", function()
        local Geom = require("ui/geometry")
        local v = self.view
        v._vt_sb_mode = false -- 本测试验证纯方向词映射, 关掉 ⇕ 翻页路由
        v:setArrowGestures(true)
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:onVTermPan(nil, { direction = "north", pos = Geom:new{ x = 100, y = 100 } })
        v:onVTermSwipe(nil, { direction = "north" }) -- 抬起判定为 swipe
        v._vt_write = orig
        assert(#sent == 1, "pan+swipe 应只发一次(不双发): " .. #sent)
        assert(v._vt_arrow_dir == nil, "swipe 后方向状态应清空(停顿计时作废)")
        assert(v._vt_repeat_task == nil, "方向已清, 连发不得启动")
        -- 纯 swipe 手势(pan 流没发过): 仍应发一次
        local sent2 = {}
        v._vt_write = function(s) sent2[#sent2 + 1] = s end
        v:setArrowGestures(true)
        v:onVTermSwipe(nil, { direction = "west" })
        v._vt_write = orig
        v:setArrowGestures(false)
        assert(sent2[1] == "\27[D", "纯 swipe 应发一次: " .. tostring(sent2[1]))
        return "swipe-cleanup"
    end)

    check("TB19 touch 作废会话: 滑动后去键盘打字(触摸按下)立即作废停顿计时", function()
        local Geom = require("ui/geometry")
        local v = self.view
        v._vt_sb_mode = false -- 本测试验证纯方向词映射, 关掉 ⇕ 翻页路由
        v:setArrowGestures(true)
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:onVTermPan(nil, { direction = "north", pos = Geom:new{ x = 100, y = 100 } })
        assert(v._vt_arrow_dir == "north", "滑动应设方向")
        v:onVTermTouch(nil, {}) -- 手指落到键盘上打字(触摸按下)
        assert(v._vt_arrow_dir == nil and v._vt_repeat_task == nil, "touch 应作废滑动会话")
        assert(v._vt_last_pan_pos == nil, "touch 应清位置基准")
        -- 停顿计时代号已失效: 即使 1s 到期回调跑, dir=nil → 连发不启动
        assert(v._vt_repeat_task == nil, "作废后连发不得启动")
        v._vt_write = orig
        v:setArrowGestures(false)
        return "touch-reset"
    end)

    check("TB20 会话编辑: update 覆盖原会话 / 另存为新增一份", function()
        local tmp = self.path .. "/test_sessions_tmp.json"
        local wf = io.open(tmp, "w")
        if wf then wf:write("[]") wf:close() end -- 空文件起步, 避开 load 的默认会话 fallback
        local sm = SessionMgr.new(tmp)
        sm:add({ type = "ssh", name = "A", host = "1.1.1.1", port = 22, user = "root" })
        sm:update(1, { type = "ssh", name = "A2", host = "2.2.2.2", port = 2222, user = "root" })
        local l = sm:list()
        assert(#l == 1 and l[1].name == "A2" and l[1].host == "2.2.2.2" and l[1].port == 2222,
            "update 应覆盖原会话")
        sm:add({ type = "ssh", name = "B", host = "3.3.3.3", port = 22, user = "root" }) -- 另存为
        assert(#sm:list() == 2 and sm:list()[2].name == "B", "另存为应新增一份")
        -- 覆盖后落盘验证
        local sm2 = SessionMgr.new(tmp)
        assert(#sm2:list() == 2 and sm2:list()[1].name == "A2", "修改应已落盘")
        os.remove(tmp)
        return "update+save-as"
    end)

    check("TB21 回车发 CR: addChars(\\n) 实发 \\r(raw 模式 TUI 如 pi agent 只认 CR 为发送)", function()
        local v = self.view
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:addChars("\n")
        v._vt_write = orig
        assert(sent[1] == "\r", "回车应发 CR(0x0D), 实得: " ..
            (sent[1] and string.format("0x%02X", string.byte(sent[1])) or "nil"))
        return "CR"
    end)

    check("TB22 字号热切换: 对话框重建+格子重算, PTY/scrollback 会话保持", function()
        local v0 = self.view
        local old_rows, old_cols = v0.rows, v0.cols
        local old_sb = self._vt_sb
        local old_vt, old_pty = self.vt, self.pty
        -- 设置跨运行持久化(上次跑套件可能留了值), 目标字号选一个与当前不同的
        local cur_fs = G_reader_settings:readSetting("vterm_font_size") or 18
        local new_fs = (cur_fs == 24) and 18 or 24
        self:_changeFontSize(new_fs)
        local v1 = self.view
        assert(v1 and v1 ~= v0, "view 应为重建后的新实例")
        assert(self.vt == old_vt and self.pty == old_pty, "PTY/vt 应原样保留")
        assert(self._vt_sb == old_sb, "scrollback 应原样保留")
        assert(v1.font_size == new_fs, "新 view 字号=" .. tostring(v1.font_size))
        assert(v1.rows ~= old_rows or v1.cols ~= old_cols,
            ("网格应重算: rows %d→%d cols %d→%d cell %s→%sx%s w %s→%s fs %s→%s"):format(
            old_rows, v1.rows, old_cols, v1.cols,
            tostring(v0.cell_w), tostring(v1.cell_w), tostring(v1.cell_h),
            tostring(v0.width), tostring(v1.width),
            tostring(v0.font_size), tostring(v1.font_size)))
        assert(v1.vt == old_vt and v1._vt_write and v1._vt_sb, "终端状态未挂回新 view")
        assert(self.pty:isAlive(), "PTY 应存活")
        -- 还原默认字号 18(不守恒进入时的任意值: 历史污染值会让后续 mode4
        -- 的折行敏感断言错位), 重建一次同时验证切换可往返
        self:_changeFontSize(18)
        return ("rows %d→%d cols %d→%d pty-alive"):format(old_rows, self.view.rows, old_cols, self.view.cols)
    end)

    -- TB23 ⇆关闭时上下滑 = PuTTY 式阶梯: ⇕关=↑/↓(逐行), ⇕开=远端 PageUp/PageDown
    -- (⇆开+⇕开=本地历史翻页见 TB11b; ⇆开+⇕关=带连发方向手势见 TB5/TB12)
    check("TB23 ⇆关上下滑→方向键(⇕关)/ 翻页键(⇕开)", function()
        local v = self.view
        v:setArrowGestures(false) -- ⇆ 关: swipe/pan 注册, 按 ⇕ 分派
        assert(v.ges_events.VTermSwipe ~= nil, "⇆关时 swipe 注册应保留")
        assert(v.ges_events.VTermPan ~= nil, "⇆关时 pan 应注册(墨水屏慢速拖动)")
        -- v1.3.1 起 ⇆关也注册 hold_pan/hold_release(长按滑动路由补齐)
        assert(v.ges_events.VTermHoldPan ~= nil, "⇆关时 hold_pan 应保持注册")
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        -- ⇕ 关(⇆关): 上下滑归 mouse(无动作, 闭包为 nil) — 用户定稿 2026-11-10
        v._vt_sb_mode = false
        local up = v:_pageAction("north")
        local down = v:_pageAction("south")
        assert(up == nil and down == nil, "⇕关(⇆关)时上下滑应归 mouse(nil)")
        -- ⇕ 开: 上滑=PageUp 下滑=PageDown(远端)
        v._vt_sb_mode = true
        local p_up = v:_pageAction("north")
        local p_down = v:_pageAction("south")
        assert(p_up and p_down, "⇕开时上下滑应有翻页动作")
        p_up(); p_down()
        assert(sent[#sent - 1] == "\27[5~" and sent[#sent] == "\27[6~",
            "应发 PageUp/PageDown: " .. tostring(sent[#sent - 1]) .. "/" .. tostring(sent[#sent]))
        -- ⇕开(⇆关) 左右滑 = ←/→ arrow(用户定稿 2026-11-10)
        local right = v:_pageAction("east")
        assert(right ~= nil, "⇕开时左右滑应有 arrow 动作")
        right()
        assert(sent[#sent] == "\27[C", "应发 →: " .. tostring(sent[#sent]))
        -- 慢速拖动(pan): 墨水屏的实际手势路径 —— 一次拖动只发一发;
        -- 同手势收尾的 swipe 不得补发; 抬手后新手势才再发。
        sent = {}
        v:onVTermPan(nil, { direction = "north" })
        v:onVTermPan(nil, { direction = "north" })   -- 同手势第二帧: 不重发
        v:onVTermSwipe(nil, { direction = "north" }) -- 收尾 swipe: 去重
        v:onVTermPanRelease(nil, {})                 -- 抬手: 会话结束
        v:onVTermPan(nil, { direction = "south" })   -- 新手势: PageDown
        assert(#sent == 2 and sent[1] == "\27[5~" and sent[2] == "\27[6~",
            "pan 一次一发/去重失败: " .. table.concat(sent, "|"))
        -- ⇕开(⇆关) 左右滑 = ←/→ arrow, 且滑停不离开屏幕能持续触发(用户定稿 2026-11-10):
        -- 走 ⇆开 同款连发状态机(_vtAction sb_only), 不再走 _pagePan 一次性路径。
        sent = {}
        v:onVTermPan(nil, { direction = "west" })   -- 首键: ←
        v:onVTermPan(nil, { direction = "east" })   -- 换向: →
        assert(sent[1] == "\27[D" and sent[2] == "\27[C",
            "⇕开(⇆关)左右滑应发 ←/→: " .. table.concat(sent, "|"))
        -- 停住起连发时钟: ⇆关 但 ⇕开, 存活判据必须放行(旧代码只认 _vt_arrows 会误停)
        local Geom23 = require("ui/geometry")
        local c23 = Geom23:new{ x = 300, y = 300 }
        v:onVTermPan(nil, { direction = "east", pos = c23 })
        v:onVTermPan(nil, { direction = "east", pos = c23 }) -- 停住: 起连发时钟
        assert(v._vt_repeat_task ~= nil, "⇕开(⇆关)滑停应启动连发时钟")
        assert(v:_sbOnlyMode() == true, "⇕开(⇆关)应命中 sb_only")
        v:_stopArrowRepeat()
        -- 还原 ⇆ 开启(套件其它用例的假设)
        v._vt_sb_mode = false
        v._vt_write = orig
        v:setArrowGestures(true)
        return "↑/↓ + 5~/6~ + pan-once + sb-only ←/→ + 停住连发"
    end)

    -- TB24 长按终端区: 不弹 InputText 的剪贴板面板(复制/粘贴/全选), 且抬指一并消费
    check("TB24 长按不弹剪贴板面板", function()
        local v = self.view
        local shown = 0
        local orig_show = UIManager.show
        UIManager.show = function() shown = shown + 1 end
        local ok, err = pcall(function() v:onHoldTextBox(nil, {}) end)
        UIManager.show = orig_show
        assert(ok, tostring(err))
        assert(shown == 0, "长按仍弹出面板: shown=" .. shown)
        assert(v._hold_handled == true, "hold 未标记消费")
        assert(v:onHoldReleaseTextBox(nil, {}) == true, "hold_release 未被消费")
        return "no-popup"
    end)

    -- TB25 Ctrl 变换域: 全控制字符(Ctrl+]=0x1D vim 跳 tag / Space→NUL / ?→DEL)
    -- + ESC 序列不变换 + 无挂起透传
    check("TB25 Ctrl 变换: a→0x01 ]→0x1D v→0x16 Space→NUL ESC序列透传 无挂起透传", function()
        local v = self.view
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        v:_setCtrlPending(true)
        v:_ctrlWrite("a")
        v:_setCtrlPending(true)
        v:_ctrlWrite("]")
        v:_setCtrlPending(true)
        v:_ctrlWrite("v")
        v:_setCtrlPending(true)
        v:_ctrlWrite("\27[A") -- ESC 序列: 不变换
        v:_setCtrlPending(true)
        v:_ctrlWrite(" ")
        v:_setCtrlPending(false)
        v:_ctrlWrite("x")     -- 无挂起: 透传
        v._vt_write = orig
        assert(sent[1] == "\1" and sent[2] == "\29" and sent[3] == "\22",
            string.format("%q|%q|%q", sent[1], sent[2], sent[3]))
        assert(sent[4] == "\27[A", "ESC 序列不应被 Ctrl 变换")
        assert(sent[5] == "\0", "Ctrl+Space 应为 NUL")
        assert(sent[6] == "x", "无挂起应透传")
        return "01/1D/16/esc/00/pass"
    end)

    -- TB26 翻页手势(用户定稿 2026-11-10): ⇕开(⇆关)=裸 5~/6~; ⇆开+⇕关+Shift=裸 5~/6~;
    -- ⇆开+⇕开=scroll(本地翻页); collapsed 保持 shift 缓存仍发裸序列
    check("TB26 翻页手势: ⇕开→5~/6~; ⇆开+Shift→5~/6~; ⇆+⇕→scroll", function()
        local v = self.view
        local sent = {}
        local orig = v._vt_write
        v._vt_write = function(s) sent[#sent + 1] = s end
        local kbd = v.keyboard
        v._vt_arrows = false
        v._vt_sb_mode = true
        v.keyboard = { shiftmode = false }
        v:_pageAction("north")()
        v:_pageAction("south")()
        assert(sent[1] == "\27[5~" and sent[2] == "\27[6~",
            "⇕开应发裸 5~/6~: " .. table.concat(sent, "|"))
        -- ⇆开+⇕关+Shift: 裸 PgUp/PgDn
        sent = {}
        v._vt_sb_mode = false
        v._vt_arrows = true
        v.keyboard.shiftmode = true
        v:_vtAction("north")()
        v:_vtAction("south")()
        assert(sent[1] == "\27[5~" and sent[2] == "\27[6~",
            "Shift+⇆开(⇕关)应发裸 5~/6~: " .. table.concat(sent, "|"))
        v._vt_arrows = false
        -- collapsed: keyboard 无 shiftmode, _vt_shift_mode 缓存保持(仍在 stub 区间)
        -- (sb_mode 关: shift+⇕开=scroll 走本地翻页不经 _vt_write; 此处测 shift+⇆开 裸序列)
        v._vt_sb_mode = false
        v._vt_collapsed = true
        v._vt_arrows = true
        v.keyboard = {}
        sent = {}
        v:_vtAction("north")()
        v:_vtAction("south")()
        assert(sent[1] == "\27[5~" and sent[2] == "\27[6~",
            "collapsed-shift: " .. table.concat(sent, "|"))
        v._vt_collapsed = false
        v._vt_arrows = false
        v._vt_sb_mode = false
        v.keyboard = kbd
        v._vt_write = orig
        return "5~/6~+scroll-table"
    end)

    -- TB27 Ctrl+] 经真实键盘入口(长按弹窗同款 keyboard:addChar)诊断:
    -- en 直通与 zh IME 挂载两布局, 记录 charlist/sent/pending/包装层状态
    check("TB27 Ctrl* + keyboard:addChar(']') en/zh 两布局 → 0x1D", function()
        local v = self.view
        local orig_layout = G_reader_settings:readSetting("keyboard_layout") or "en"
        local orig = v._vt_write
        local sent = {}
        v._vt_write = function(s) sent[#sent + 1] = s end
        local function st(tag)
            self:_suiteLog(("TB27 %s: cl=%d sent=%d pend=%s ime=%s inst=%s"):format(tag,
                #v.charlist, v._vt_sent or -1, tostring(v:_ctrlPending()),
                tostring(v._vt_ime_active), tostring(rawget(v, "addChars") ~= nil)))
        end
        for _, layout in ipairs({ "en", "zh_CN" }) do
            v.keyboard:setKeyboardLayout(layout)
            st(layout .. "-before")
            local n0 = #v.charlist
            v:_setCtrlPending(true)
            v.keyboard:addChar("]") -- 长按弹窗选 ] 的同款入口(VirtualKey→addChar)
            st(layout .. "-after")
            sent[#sent + 1] = layout
            sent[#sent + 1] = (#v.charlist > n0) and table.concat(
                { v.charlist[n0 + 1] and string.format("%02x", v.charlist[n0 + 1]:byte() or 0) or "?" }) or "nochar"
            sent[#sent + 1] = "END"
        end
        v._vt_write = orig
        v.keyboard:setKeyboardLayout(orig_layout)
        local dump = {}
        for i, s in ipairs(sent) do
            dump[#dump + 1] = i .. ":" .. string.format("%q", s)
        end
        self:_suiteLog("TB27 sent-dump: " .. table.concat(dump, " "))
        local ok_en = sent[1] == "\29"
        local ok_zh = sent[5] == "\29"
        assert(ok_en and ok_zh,
            ("en=%s zh=%s dump=%s"):format(tostring(sent[1]), tostring(sent[5]),
            table.concat(dump, " ")))
        return "en+zh both 0x1D"
    end)

    -- TB29 设置对话框"关于"按键 + 弹窗(精简版: 勾选行/待定态/应用保存语义
    -- 已修复且历轮全绿, 本轮未涉及 → 不再重复测试; 只测本轮改动的关于入口)
    check("TB29 设置对话框关于按键+弹窗", function()
        self:showSettings()
        local dlg
        for _, e in ipairs(UIManager._window_stack or {}) do
            local w = e.widget
            if w and w.widget_frame and w.left_widget and w.right_widget then dlg = w end
        end
        assert(dlg, "设置对话框未打开")
        local bt = dlg.widget_frame[1][4][1] -- [4]=CenterContainer → [1]=ButtonTable
        local about_cb
        for _, row in ipairs(bt.buttons_layout or {}) do
            for _, b in ipairs(row) do
                if type(b) == "table" and type(b.text) == "string"
                    and (b.text:find("关于") or b.text:find("bout")) then
                    about_cb = b.callback
                end
            end
        end
        assert(about_cb, "关于按键未找到")
        about_cb()
        local info_top
        for _, e in ipairs(UIManager._window_stack or {}) do
            if e.widget and type(e.widget.text) == "string"
                and e.widget.text:find(VTERM_VERSION, 1, true) then
                info_top = e.widget
            end
        end
        assert(info_top, "关于弹窗未出现")
        UIManager:close(info_top)
        -- 油漆完成后再截图留证并关对话框
        UIManager:scheduleIn(0.8, function()
            pcall(function()
                require("device").screen:shot(self.path .. "/vt_settings_shot.png")
            end)
            pcall(function() dlg:onClose() end)
        end)
        return "about-ok"
    end)

    -- TB33 会话编辑器链路诊断: 打开→模拟键盘改名→getText(与 collect 同源)
    -- (mgr 层 update/save 已真机实证正常: RENAMED_DIAG 落盘成功)

    -- TB31 点击标题栏 = 全屏刷新: 点击层挂在 OverlapGroup 底层且回调可用
    check("TB31 标题栏点击刷新层挂载+回调", function()
        local tb = self.dialog and self.dialog.title_bar
        assert(tb and rawget(tb, "_vt_tap"), "标题栏点击层未挂载")
        assert(tb[1] == tb._vt_tap, "点击层应在最底层(首位)")
        assert(type(tb._vt_tap.onTapTitleRefresh) == "function", "刷新回调缺失")
        assert(tb._vt_tap:onTapTitleRefresh() == true, "回调应返回 true(消费手势)")
        return "tap-layer ok"
    end)

    -- TB32 菜单/标题简化: 终端标题只显会话名(本地=VTerm Terminal, SSH=名称)
    check("TB32 终端标题只显会话名", function()
        local tt = self.dialog.title_bar and self.dialog.title_bar.title
        assert(tt == "VTerm Terminal", "标题应只显会话名, 实得: " .. tostring(tt))
        return "title=" .. tostring(tt)
    end)

    -- TB33 触摸鼠标: 鼠标模式(pty 跟踪 DECSET)开启时 tap=点击/拖动/滚轮 → SGR
    -- (真机 ges.log 实证 touch 事件 pos=nil → 点击在 tap 处按下+释放, 拖动在
    --  hold_pan 首个事件建立按下)
    check("TB33 触摸鼠标 SGR 翻译", function()
        local v = self.view
        local orig_send = v.sendBytes
        local sent = {}
        v.sendBytes = function(_, seq) sent[#sent + 1] = seq end
        local oldpty = v.pty
        v.pty = { mouse_click = true, mouse_drag = true, mouse_sgr = true }
        local r = v:_gridRegion()
        -- pos 用完整 Geom(真机手势事件如此; 缺 w/h 会让 contains() 算术崩)
        local c = Geom:new{ x = r.x + math.floor(r.w / 2), y = r.y + math.floor(r.h / 2), w = 1, h = 1 }
        v._vt_mouse_down = nil
        v:onTapTextBox(nil, { pos = c }) -- 点击 = 按下+释放
        v:onVTermPan(nil, { pos = Geom:new{ x = c.x + v.cell_w * 2, y = c.y, w = 1, h = 1 } }) -- 拖动: 建立按下
        v:onVTermPan(nil, { pos = Geom:new{ x = c.x + v.cell_w * 4, y = c.y, w = 1, h = 1 } }) -- 拖动: motion
        v:onVTermPanRelease(nil, {}) -- 抬起
        v:onVTermSwipe(nil, { direction = "north", pos = c }) -- 滚轮×3
        v.pty = oldpty
        v.sendBytes = orig_send
        assert(sent[1] and sent[1]:match("\27%[<0;%d+;%d+M$"), "点击按下缺失: " .. tostring(sent[1]))
        assert(sent[2] and sent[2]:match("\27%[<0;%d+;%d+m$"), "点击释放缺失: " .. tostring(sent[2]))
        assert(sent[3] and sent[3]:match("\27%[<0;%d+;%d+M$"), "拖动按下缺失: " .. tostring(sent[3]))
        assert(sent[4] and sent[4]:match("\27%[<32;%d+;%d+M$"), "拖动 motion 缺失: " .. tostring(sent[4]))
        assert(sent[5] and sent[5]:match("\27%[<0;%d+;%d+m$"), "拖动释放缺失: " .. tostring(sent[5]))
        assert(sent[6] and sent[6]:match("\27%[<64;%d+;%d+M$"), "滚轮缺失: " .. tostring(sent[6]))
        assert(#sent == 8, "应 8 发(点2+拖2+滚3): n=" .. #sent)
        return "sgr ok n=" .. #sent
    end)

    -- TB37 特殊功能键区长按 ↑/↓ 满 1s 发 PgUp/PgDn，并在持续按住时以 5Hz 连发
    check("TB37 长按↑/↓=单发PgUp/PgDn(无连发); 轻点=方向键; Shift+轻点=PgUp/PgDn", function()
        local bt = self.dialog.button_table
        local btn_up, btn_dn
        for _, row in ipairs(bt.buttons_layout or bt.buttons or {}) do
            for _, b in ipairs(row) do
                if type(b) == "table" then
                    if b.text == "↑" then btn_up = b end
                    if b.text == "↓" then btn_dn = b end
                end
            end
        end
        assert(btn_up and btn_dn, "未找到↑/↓按钮")

        local v = self.view
        local sent = {}
        local orig_send = v.sendBytes
        v.sendBytes = function(_, seq) sent[#sent + 1] = seq end
        v._vt_sb_mode = false -- TB26 遗留还原: 防 sendPg 走 scrollUp 而非 sendBytes
        local hr = btn_up.ges_events.HoldReleaseSelectButton
        assert(hr and hr[1] and hr[1].ges == "hold_release" and hr[1].range == nil,
            "HoldReleaseSelectButton 应不限区域(range=nil)")

        -- 1. 轻点: 普通方向键
        sent = {}
        btn_up.callback()
        assert(#sent == 1 and sent[1] == "\27[A", "轻点↑应发\27[A: " .. tostring(sent[1]))

        -- 2. 长按: 无条件单发 PgUp, 且后续 tap 被吞(不双发)
        sent = {}
        btn_up.hold_callback()
        assert(#sent == 1 and sent[1] == "\27[5~", "长按↑应单发PgUp: " .. tostring(sent[1]))
        btn_up.callback() -- 抬手 tap: 应被 _sent_pg 吞掉
        assert(#sent == 1, "长按后的 tap 不应补发")

        -- 3. ↓ 同理: 单发 PgDn
        sent = {}
        btn_dn.hold_callback()
        assert(#sent == 1 and sent[1] == "\27[6~", "长按↓应单发PgDn: " .. tostring(sent[1]))
        btn_dn.callback()
        assert(#sent == 1, "↓ 长按后的 tap 不应补发")

        -- 4. Shift 挂起: 轻点 ↑ 也发 PgUp
        sent = {}
        local old_shift = v._vt_shift_mode
        local old_kbd = v.keyboard
        v._vt_shift_mode = true
        v.keyboard = { shiftmode = true }
        btn_up.callback()
        assert(#sent == 1 and sent[1] == "\27[5~", "Shift+轻点↑应发PgUp: " .. tostring(sent[1]))
        v.keyboard = old_kbd
        v._vt_shift_mode = old_shift

        v.sendBytes = orig_send
        return "arrow-hold-oneshot ok"
    end)

    -- TB38 "右键"组合键: Ctrl 挂起后点 "/" = 最近触摸格子发单次右键 + 未使能不发
    check("TB38 右键组合键: Ctrl挂起点/发右键(最近格子); 鼠标未使能不发", function()
        local v = self.view
        local sent = {}
        local orig_send = v.sendBytes
        v.sendBytes = function(_, seq) sent[#sent + 1] = seq end
        local oldpty = v.pty
        v.pty = { mouse_click = true, mouse_drag = true, mouse_sgr = true }
        local r = v:_gridRegion()
        local c = Geom:new{
            x = r.x + 3 * v.cell_w + math.floor(v.cell_w / 2),
            y = r.y + 4 * v.cell_h + math.floor(v.cell_h / 2),
            w = 1, h = 1,
        }
        local bt = self.dialog.button_table
        local btn_slash
        for _, row in ipairs(bt.buttons_layout or bt.buttons or {}) do
            for _, b in ipairs(row) do
                if type(b) == "table" and b.text == "/" then btn_slash = b end
            end
        end
        assert(btn_slash and btn_slash.callback, "未找到 / 按钮")

        -- 场景 A: 点按 = 左键且记录最近格子
        sent = {}
        v._vt_last_cell = nil
        v:onTapTextBox(nil, { pos = c })
        assert(#sent == 2, "点按应发左键按下+释放: " .. #sent)
        assert(sent[1] == "\27[<0;4;5M" and sent[2] == "\27[<0;4;5m", "左键序列错误: " .. tostring(sent[1]))
        assert(v._vt_last_cell and v._vt_last_cell.col == 4 and v._vt_last_cell.row == 5, "应记录最近格子")

        -- 场景 B: Ctrl 挂起 + 点 "/" = 在最近格子发右键按下+释放, Ctrl 被消费
        sent = {}
        self._vt_ctrl_pending = true
        btn_slash.callback()
        assert(#sent == 2, "Ctrl+/ 应发右键按下+释放: " .. #sent)
        assert(sent[1] == "\27[<2;4;5M" and sent[2] == "\27[<2;4;5m", "右键序列错误: " .. tostring(sent[1]))
        assert(self._vt_ctrl_pending == false, "Ctrl 应被消费")

        -- 场景 C: Ctrl 未挂起 + 点 "/" = 普通字符
        sent = {}
        self._vt_ctrl_pending = false
        btn_slash.callback()
        assert(#sent == 1 and sent[1] == "/", "Ctrl 未挂起时 / 应发普通字符: " .. tostring(sent[1]))

        -- 场景 D: Ctrl 挂起但鼠标未使能 = "/" 退回普通字符
        sent = {}
        v.pty = { mouse_click = false, mouse_drag = false }
        self._vt_ctrl_pending = true
        btn_slash.callback()
        assert(#sent == 1 and sent[1] == "/", "未使能时 / 应退普通字符: " .. tostring(sent[1]))
        assert(self._vt_ctrl_pending == true, "未使能时 Ctrl 不应被消费")

        v.pty = oldpty
        v.sendBytes = orig_send
        return "rclick-ctrl-slash ok"
    end)

    -- TB39 无修饰左键拖拽: hold_pan 建立左键按下态 → motion 32 → 抬手释放
    check("TB39 左键拖拽 (motion 32)", function()
        local v = self.view
        local sent = {}
        local orig_send = v.sendBytes
        v.sendBytes = function(_, seq) sent[#sent + 1] = seq end
        local oldpty = v.pty
        v.pty = { mouse_click = true, mouse_drag = true, mouse_sgr = true }
        local r = v:_gridRegion()
        local c1 = Geom:new{ x = r.x + 2 * v.cell_w, y = r.y + 2 * v.cell_h, w = 1, h = 1 }
        local c2 = Geom:new{ x = r.x + 6 * v.cell_w, y = r.y + 4 * v.cell_h, w = 1, h = 1 }
        local c3 = Geom:new{ x = r.x + 10 * v.cell_w, y = r.y + 8 * v.cell_h, w = 1, h = 1 }

        v:onVTermHoldPan(nil, { pos = c1 })
        assert(#sent == 1 and sent[1] == "\27[<0;3;3M", "左键按下错误: " .. tostring(sent[1]))

        v:onVTermHoldPan(nil, { pos = c2 })
        assert(#sent == 2 and sent[2] == "\27[<32;7;5M", "拖动 motion 错误: " .. tostring(sent[2]))

        v:onVTermHoldPan(nil, { pos = c3 })
        assert(#sent == 3 and sent[3] == "\27[<32;11;9M", "第二拍 motion 错误: " .. tostring(sent[3]))

        v:onVTermHoldPanRelease(nil, {})
        assert(#sent == 4 and sent[4] == "\27[<0;11;9m", "释放错误: " .. tostring(sent[4]))
        assert(v._vt_mouse_down == nil and v._vt_mouse_btn == nil, "拖拽后状态应复位")

        v.pty = oldpty
        v.sendBytes = orig_send
        return "drag-32 ok"
    end)

    -- TB34 会话编辑器链路: 已下线——编辑器 getText/collect/update 全链路
    -- 已真机两次实证通过; 且真机套件里开 MultiInputDialog 会挂起设备。

    at(1.2, function()
        self:_suiteLog("TOOLBAR SUITE DONE")
        -- 视觉留证: 静默截图(Device.screen:shot, 不用 Screenshoter——
        -- 它会弹"已保存"通知且无超时, 无人值守时挡住输入让真机假死)
        local ok = pcall(function()
            require("device").screen:shot(self.path .. "/vterm_toolbar.png")
        end)
        self:_suiteLog("SHOT " .. (ok and "OK" or "FAIL"))
        -- 套件跑完自动退出, 便于无人值守(模拟器/真机)
        UIManager:scheduleIn(20, function() self:closeTerminal() end)
    end)

    -- TB35 vim 触摸鼠标 E2E: 真实 vim(mouse=a) → 真实 DECSET 跟踪 → 触摸→SGR
    -- (放在 TB30 字号/收放实验之后, 避免重建竞态; 用 sendBytes 直发启动命令
    --  绕过 addChars 沙箱, 排除打字路径干扰)
    UIManager:scheduleIn(11.5, function()
        if not self.view or not self.dialog then return end
        pcall(function()
            self.view:sendBytes("seq 1 20 > /tmp/vt35.txt\r")
            self.view:sendBytes("vim /tmp/vt35.txt\r")
        end)
    end)
    UIManager:scheduleIn(14.0, function()
        if not self.view or not self.dialog then
            self:_suiteLog("TB35 no-view skip")
            return
        end
        local v = self.view
        self:_suiteLog("TB35 state: pty=" .. tostring(v.pty ~= nil)
            .. " click=" .. tostring(v.pty and v.pty.mouse_click)
            .. " drag=" .. tostring(v.pty and v.pty.mouse_drag)
            .. " la=" .. tostring(v.pty and v.pty.line_active))
        if not (v.pty and v.pty.mouse_drag) then
            -- vim 未开: 再直发一次(排除启动竞态)
            pcall(function() v:sendBytes("vim /tmp/vt35.txt\r") end)
        end
    end)
    UIManager:scheduleIn(16.0, function()
        if not self.view or not self.dialog then
            self:_suiteLog("TB35 no-view skip2")
            return
        end
        local ok, err = pcall(function()
            local v = self.view
            -- vim 启动后经真实读侧 DECSET 跟踪开启鼠标模式
            assert(v.pty.mouse_drag == true, "vim 未开启 1002 拖动跟踪")
            local sent = {}
            local orig = v.sendBytes
            v.sendBytes = function(_, seq) sent[#sent + 1] = seq end
            local r = v:_gridRegion()
            local c = Geom:new{
                x = r.x + 4 * v.cell_w + math.floor(v.cell_w / 2),
                y = r.y + v.cell_h + math.floor(v.cell_h / 2),
                w = 1, h = 1,
            }
            v:onTapTextBox(nil, { pos = c })     -- tap = 点击(按下+释放)
            v.sendBytes = orig
            -- 新语义: tap 处按下+释放 = 2 发
            assert(sent[1] and sent[1]:match("\27%[<0;5;2M$"),
                "点击 SGR 错: " .. tostring(sent[1]))
            assert(sent[2] and sent[2]:match("\27%[<0;5;2m$"), "释放缺失")
            assert(sent[1] and sent[1]:match("\27%[<0;5;2M$"),
                "点击 SGR 错: " .. tostring(sent[1]))
            assert(sent[2] and sent[2]:match("\27%[<0;5;2m$"), "释放缺失")
            self:_suiteLog("TB35 vim-mouse SGR ok: " .. table.concat(sent, " "))
        end)
        if not ok then self:_suiteLog("TB35 ERROR: " .. tostring(err)) end
        -- 拖选(pan 建立按下 + motion + 抬起) → vim VISUAL 选区 → 截图留证
        pcall(function()
            local v = self.view
            local r = v:_gridRegion()
            local c1 = Geom:new{ x = r.x + 2 * v.cell_w, y = r.y + 2 * v.cell_h + math.floor(v.cell_h / 2), w = 1, h = 1 }
            local c2 = Geom:new{ x = r.x + 30 * v.cell_w, y = r.y + 9 * v.cell_h + math.floor(v.cell_h / 2), w = 1, h = 1 }
            v:onVTermPan(nil, { pos = c1 })  -- 按下(建立 _vt_mouse_down)
            v:onVTermPan(nil, { pos = c2 })  -- motion 拖动
            v:onVTermPanRelease(nil, {})     -- 抬起(此时仍 VISUAL: vim 拖选后保持模式)
            self:_suiteLog("TB35 drag done")
        end)
    end)
    UIManager:scheduleIn(17.5, function()
        if not self.view then return end
        pcall(function()
            require("device").screen:shot(self.path .. "/vt_visual_shot.png")
        end)
        self:_suiteLog("TB35 visual shot ok")
    end)
    UIManager:scheduleIn(19.0, function()
        if not self.view then return end
        pcall(function()
            self.view:sendBytes("\27")    -- 退出 VISUAL
            self.view:sendBytes("\27:q!\r")
        end)
    end)
    -- TB36 vim 退出后翻历史页 → 网格变黑复现: 背景色直方图 dump + 截图
    UIManager:scheduleIn(20.5, function()
        if not self.view then return end
        pcall(function()
            local v = self.view
            v._vt_bg_hist = {}
            v._vt_arrows = false
            v._vt_sb_mode = true
            v:_ensureLive()
            for _ = 1, 3 do v._vt_sb:scrollUp(1) end
            v:queueDirty(Geom:new{ x = v.dimen.x, y = v.dimen.y, w = v.dimen.w, h = v.dimen.h })
        end)
    end)
    UIManager:scheduleIn(22.0, function()
        if not self.view then return end
        pcall(function()
            require("device").screen:shot(self.path .. "/vt_hist_shot.png")
        end)
        local hist = self.view and self.view._vt_bg_hist
        if hist then
            for k, n in pairs(hist) do self:_suiteLog("TB36 bg-hist " .. k .. " = " .. n) end
            if not next(hist) then self:_suiteLog("TB36 bg-hist EMPTY(无非默认背景)") end
        end
        self:_suiteLog("TB36 hist shot done")
    end)

    -- TB30 探针(DONE 截图后、closeTerminal 前): 用户实测字号12收键盘顶部越界
    -- → 切 12 号 → 截图(展开态) → 收键盘 → 状态日志+截图 → 还原
    local function vt30state(tag)
        local v = self.view
        local d = v and v.dimen
        self:_suiteLog(("TB30 %s: rows=%s cell=%s dimen=%s,%s,%s,%s h=%s extra=%s vgoff=%s"):format(
            tag, tostring(v and v.rows), tostring(v and v.cell_h),
            d and d.x or -1, d and d.y or -1, d and d.w or -1, d and d.h or -1,
            tostring(v and v.height), tostring(v and v._vt_extra_h),
            tostring(self.dialog and self.dialog.vgroup and self.dialog.vgroup._offsets
                and self.dialog.vgroup._offsets[3] or "?")))
    end
    UIManager:scheduleIn(8.0, function()
        if not self.view or not self.dialog then return end
        pcall(function()
            self:_suiteLog("TB30 font12 rebuild start")
            self:_changeFontSize(12)
        end)
        UIManager:scheduleIn(1.2, function()
            vt30state("show-font12")
            pcall(function()
                require("device").screen:shot(self.path .. "/vt_kbshow_shot.png")
            end)
        end)
        UIManager:scheduleIn(1.4, function()
            pcall(function()
                self:_suiteLog("TB30 kbhide visible=" .. tostring(self.dialog:isKeyboardVisible()))
                self:_toggleKeyboardBar()
            end)
        end)
        UIManager:scheduleIn(2.6, function()
            vt30state("hide-font12")
            pcall(function()
                require("device").screen:shot(self.path .. "/vt_kbhide_shot.png")
            end)
            self:_suiteLog("TB30 kbhide shot done")
        end)
        UIManager:scheduleIn(2.8, function()
            pcall(function() self:_toggleKeyboardBar() end) -- 还原展开态
        end)
        UIManager:scheduleIn(3.0, function()
            pcall(function() self:_changeFontSize(18) end) -- 还原字号
        end)
    end)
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

return VTermPlugin
