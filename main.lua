--[[--
VTerm 增强终端插件入口: 生命周期 / 主菜单 / 会话编辑器。
终端运行时见 vterm_terminal.lua, 对话框附属 UI 见 vterm_ui.lua,
自测套件见 vterm_autotest.lua, 视图与输入见 vterm_view*.lua。
]]--
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local PTY = require("pty")
local SessionMgr = require("session_mgr")
local UIManager = require("ui/uimanager")
local VTermFFI = require("vterm_ffi")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("vterm_i18n")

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

-- 自测触发检测: 正常启动零加载(2859 行套件只在需要时才 require)。
-- 环境变量优先; 真机 KUAL 无法注入环境变量, 改放 imetest.on(内容=模式号, 空文件默认 12)。
local function autotestMode(path)
    local mode = os.getenv("VTERM_AUTOTEST")
    if mode then return mode end
    local ff = io.open(path .. "/imetest.on", "r")
    if not ff then return nil end
    local m = ff:read("*a") or ""
    ff:close()
    return m:match("^%s*(%d+)%s*$") or "12"
end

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

    -- 4. 模拟器/真机自动化测试钩子(按需加载, 套件见 vterm_autotest.lua)
    local mode = autotestMode(self.path)
    if mode then
        local autotest = require("vterm_autotest")
        autotest.install(VTermPlugin)
        autotest.start(self, mode)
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

-- 功能模块把方法挂到插件类(纯方法集合, 无运行时状态)
require("vterm_terminal").install(VTermPlugin)
require("vterm_ui").install(VTermPlugin)

return VTermPlugin
