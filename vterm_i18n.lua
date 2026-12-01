--[[--
轻量双语: 文案原文即中文; KOReader 界面语言非 zh* 时自动切英文对照表
(中文走 gettext 原样返回; 每次调用现读语言, 菜单重建即切换, 无需重启)。
]]--
local gettext = require("gettext")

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

return _
