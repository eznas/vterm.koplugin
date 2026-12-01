--[[--
vterm 共享常量与微助手: view 核心 / IME 条带 / 输入 / 手势四个模块共用。
]]--
local M = {}

M.VERSION = "v1.5.11" -- "关于"弹窗展示(发布时与 _meta.lua 一起 bump)

-- 方向/功能键序列常量: 生产路径复用, 免每次手势重建字面量。
M.SEQ_UP, M.SEQ_DOWN = "\27[A", "\27[B"
M.SEQ_LEFT, M.SEQ_RIGHT = "\27[D", "\27[C"
M.SEQ_PGUP, M.SEQ_PGDN = "\27[5~", "\27[6~"
M.SEQ_HOME, M.SEQ_END = "\27[H", "\27[F"

-- 引擎活实例的直通字符 + 拼音码(组词中才有效; v 模式/无引擎返回空)。
-- 三处消费(提交前快照/条带草稿/preedit 覆盖)共用同一表达式, 避免抄三份漂移。
function M.liveImeCode()
    local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
    local live = IME and IME._live
    if not live or live.v_text then return "", nil end
    return live._literal or "", live.imebar_code
end

return M
