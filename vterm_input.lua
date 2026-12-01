--[[--
VTermView 输入沙箱与行编辑: IME 安全草稿缓冲、事件边界提交、Ctrl 修饰、
行内光标模型(charpos)、退格/历史/翻页键。
]]--
local ffi = require("ffi")
local util = require("util")
local common = require("vterm_common")

local SEQ_UP, SEQ_DOWN = common.SEQ_UP, common.SEQ_DOWN
local SEQ_LEFT, SEQ_RIGHT = common.SEQ_LEFT, common.SEQ_RIGHT
local SEQ_PGUP, SEQ_PGDN = common.SEQ_PGUP, common.SEQ_PGDN
local SEQ_HOME, SEQ_END = common.SEQ_HOME, common.SEQ_END
local liveImeCode = common.liveImeCode

-- 行中光标回拉到已提交行尾(组词/行尾追加前): 复用两处(_vtKeyEventEnd 的
-- IME 组词写入与行尾提交路径)。pos>clin 表示已在行尾, 无需发键。
local function pullToLineTail(view, pos, clin)
    if pos <= clin then
        view:sendBytes(string.rep(SEQ_RIGHT, clin + 1 - pos))
        view.charpos = clin + 1
    end
end

local M = {}

function M.install(VTermView)
-- ==================== 输入沙箱(IME 安全) ====================

-- 草稿缓冲追加(UTF-8 逐字)
function VTermView:_bufAppend(chars)
    local list = util.splitToChars(chars)
    for i = 1, #list do
        table.insert(self.charlist, list[i])
    end
    self.charpos = #self.charlist - (self._vt_line_start or 0) + 1 -- 行内相对
end

-- 输入事件边界: 键盘 tap 经 inputbox.addChars/delChar 入口, 入口外层包一层
-- "事件收口", 收口处按缓冲差分把已定稿内容提交给 PTY。
-- 分层:
--   zh 系布局: IME 先把实例字段包装成 WrappedFunction(内部编辑走 raw_method_call
--             直达类方法, 绕过一切 func 层) —— _wrapImeFunc 在其 func 外再包边界,
--             并打 _vt_ime_active 标记;
--   en 等布局: 无 IME, _installInputBoundary 用 util.wrapMethod 挂边界。
-- 边界层的 END 调用带 IME 活跃检查: IME 内部 raw 写入(组词/候选预览)若途经
-- 兜底层, 一律静默 —— 只有键盘事件收口才做提交判定。
-- 差分规则(_vtKeyEventEnd):
--   尾字符 ']'              → 候选预览未收口, 组词中, 不发;
--   净增且增量 ≠ 所按字符   → IME 组词写入(含首字母裸候选), 不发;
--   净增且增量 == 所按字符  → 直通字符(空格/回车/标点), 发送;
--   净零/净减               → 分隔键提交/组词收口, 发送未发尾部。
function VTermView:_installInputBoundary()
    local cur = rawget(self, "addChars")
    if type(cur) == "table" then
        -- IME WrappedFunction 在场: 由 _wrapImeFunc 负责; 自己的边界(_vt_own)
        -- 已在场: 不重复装(切 zh→en→zh→en 时 IME revert 会把上一次的边界原样写回)
        return
    end
    local class_add = self.addChars
    util.wrapMethod(self, "addChars", function(ib, chars, skip_cb, skip_tc)
        ib._vt_pre_pos = ib.charpos -- 按键前光标(行中插入判定用; IME raw 写直达类方法不经过此处)
        local before_len = #ib.charlist
        class_add(ib, chars, skip_cb, skip_tc)
        local cur = rawget(ib, "addChars")
        if type(cur) == "table" and cur._vt_ime_active then
            ib:refreshInputBar() -- IME 内部 raw 写入(组词/预览), 静默
        else
            ib:_vtKeyEventEnd(chars, before_len)
        end
    end, nil)
    local class_del = self.delChar
    util.wrapMethod(self, "delChar", function(ib)
        class_del(ib)
        ib:refreshInputBar()
    end, nil)
    rawget(self, "addChars")._vt_own = true
    rawget(self, "delChar")._vt_own = true
end

-- IME 在场时包装其 func 为键盘事件边界(仅键盘事件触发 END; IME 内部 raw
-- 编辑走 raw_call 绕过 func, 且途经兜底层时被 _vt_ime_active 静默)
function VTermView:_wrapImeFunc()
    local w = rawget(self, "addChars")
    if type(w) ~= "table" or w._vt_ime_active or w._vt_own then return end
    w._vt_ime_active = true
    local ime_add = w.func
    w.func = function(ib, char, orig_char)
        ib._vt_pre_pos = ib.charpos -- 按键前光标(行中插入判定用)
        -- preedit 快照: 提交瞬间 separate 会清 IME 码, 而屏幕上的码必须
        -- 保持到远端回显覆盖(见 _vtHoldPreedit) —— 在 ime_add 清码**之前**
        -- 抓当前码, 提交置 hold 时用它让 paintTo 继续画码(bb 任何来源的
        -- 重绘都不闪"回删")。
        do
            local lit, code = liveImeCode()
            ib._vt_pe_code_key = lit .. (code or "")
        end
        local before_len = #ib.charlist
        ime_add(ib, char, orig_char)
        ib:_vtKeyEventEnd(char, before_len)
    end
    local wd = rawget(self, "delChar")
    if type(wd) == "table" and not wd._vt_bound_del then
        wd._vt_bound_del = true
        local ime_del = wd.func
        wd.func = function(ib)
            ime_del(ib)
            ib:refreshInputBar()
        end
    end
end

-- 行尾提交公共尾(键盘事件收口 _vtKeyEventEnd 与触摸选字 _vtCommitDraft 共用;
-- 触摸选字绕过事件边界, 曾把这一整段复制一份, 两份逐字同步维护)。
-- 光标先回拉到已提交行尾, 记账后逐字符发 PTY, 再处理无缝 preedit/补刷。
function VTermView:_vtCommitTail(tail, after_len, pos, clin)
    local ls = self._vt_line_start or 0
    pullToLineTail(self, pos, clin)
    self._vt_sent = after_len
    if tail:find("\n", 1, true) or tail:find("\r", 1, true) then
        self._vt_bar_line = nil      -- 回车: 本行结束, 清空中文镜像
        self._vt_line_start = after_len -- 新行起点
        self.charpos = 1             -- 新行行首(防上一事件残留行中位置误判插入)
    else
        self._vt_bar_line = (self._vt_bar_line or "") .. tail
        self.charpos = after_len - ls + 1 -- 行尾追加: 光标复位到行尾(同上)
    end
    -- 逐字符发送: 真机探针实证整串多字节一次 write 时, 真机 bash(系统
    -- busybox 1.28 的 readline, 非 UTF-8 locale)会把首字符拆成坏字节回显
    -- (嗯→å??); 逐字符 write+回显时 readline 整行重印、字节原样(真实
    -- 终端逐键等效)。_ctrlWrite 单字符粒度仍受 Ctrl 修饰语义约束。
    local cur_col0 = self:_vtCursorCol()
    for _, ch in ipairs(util.splitToChars(tail)) do
        self:_ctrlWrite(ch)
    end
    -- 直通字符已随 tail 发出: 清引擎 _literal。否则残留直通字(典型=空格,
    -- 0x20 在引擎直通记录范围内)被 paintTo 的 preedit 覆盖画成隐形字,
    -- 光标块画在 cur_x+宽度 = 右移 1 格(219 实测「你好+2 间隙」: pe=" "
    -- 宽=17px=1 格, 格子全对、唯独光标块错位; 退格不触及引擎故 +1 恒定)。
    -- preedit 只该有未发草稿, 已发送内容以远端回显为准。
    local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
    if IME and IME._live then IME._live._literal = nil end
    -- preedit 无缝提交(2026-11-28 用户报 SSH 会话「nihao 回删再上屏」):
    -- 提交后暂不清光标行的 preedit 标脏 —— 拼音码继续显示, 等远端回显的
    -- damage 到达(同一次刷新里码被「你好」覆盖 = 无缝替换)。清码与回显
    -- 分两次刷 = 视觉回删, SSH 延迟波动决定合并与否(字节流取证: 异常
    -- 两次零 PTY 字节, 被删的是本地画的 preedit)。2s 超时兜底(实测 SSH 回显
    -- 52ms~843ms 波动, 0.5s 曾被慢回显越过=回删复发; 远端不回显/断线时
    -- 残影 2s 后仍清)。仅提交含汉字时启用, 回车换行直接刷。
    -- ⚠ 回显先行判定(2026-11-29): _ctrlWrite 的 write-roundtrip 会同步处理
    -- 回显(本地会话实锤: RX damage 11.941 早于 HOLD set 11.943) —— 回显已
    -- 落格时 hold 前提不成立, 只会把过期码快照画在已更新的「你好」上直到
    -- 2s 超时(「你好nihao」闪现)。光标已前进=回显已覆盖 → 跳过 hold。
    if self._vt_imebar_active and tail:find("\r", 1, true) == nil
        and tail:find("\n", 1, true) == nil and tail:match("[\228-\233]")
        and (self:_vtCursorCol() or 0) <= (cur_col0 or 0) then
        self:_vtHoldPreedit()
    end
    -- 上字(含汉字提交)后延迟补刷一帧(见 _vtScheduleBandWash)
    if self._vt_imebar_active and tail:match("[\228-\233]")
        and tail:find("\r", 1, true) == nil then
        self:_vtScheduleBandWash()
    end
    -- 提交即刷条带: 净零提交(无候选预览可删)时本事件无缓冲改动, 不补刷则
    -- 条带残留上一帧的组词草稿(选中字已发送却仍显示)
    self:refreshInputBar()
end

-- 键盘事件收口的提交判定(详见上方分层注释)
-- 行中插入模型: 光标(charpos)停在已提交行内时, 直通字符按 InputText 语义
-- 插到光标处(同步发 PTY, readline 在其光标处插入, 两端一致);
-- IME 组词只支持行尾 —— 光标在行中时先回拉到已提交行尾再继续组词。
function VTermView:_vtKeyEventEnd(char, before_len)
    local after_len = #self.charlist
    local pre_pos = self._vt_pre_pos
    self._vt_pre_pos = nil
    if after_len <= self._vt_sent then return end
    local ls = self._vt_line_start or 0
    local tail = table.concat(self.charlist, "", self._vt_sent + 1, after_len)
    -- 候选预览未收口(尾字符 ])只该在 zh IME 组词中拦截。无差别拦截曾让
    -- Ctrl+](控制字节 0x1D, vim 跳 tag)和 en 布局的字面 ](shell glob)
    -- 永远发不出去。放行条件: 非 IME 布局, 或 Ctrl 挂起(按控制字节处理)。
    local w = rawget(self, "addChars")
    local ime_active = type(w) == "table" and w._vt_ime_active
    if tail:sub(-1) == "]" and ime_active and not self:_ctrlPending() then
        return end -- 候选预览未收口,组词中
    -- 已提交行长(行内坐标): 当前行的已提交部分 = charlist[ls+1.._vt_sent]
    local clin = self._vt_sent - ls
    if after_len > before_len then
        local appended = table.concat(self.charlist, "", before_len + 1, after_len)
        -- 回车 \n→\r 映射: 对账前规范化(addChars 入口已把 \n 转成 \r,
        -- 差分比较必须同步, 否则回车会被误判成 IME 组词写入而静默)
        local norm_c = char and char:gsub("\r", "\n") or char
        local norm_a = appended:gsub("\r", "\n")
        -- ⚠ 选字提交(空格/数字): 候选比拼音码长时(mm→莫名其妙, 2 字母→4 汉字)
        -- 净增, appended=候选字≠所按键, 会被下面"组词写入"分支吞掉 → 第一次
        -- 选字不上字, 下次空格才连草稿一起发(带多余空格)、退格随之错乱。用户
        -- 实测「非 vterm 界面正常」证明引擎无问题, 只在本差分边界误判。
        -- 判据: IME 活跃 + IME 提交键(空格或数字) + appended 含汉字(候选写入;
        -- 自定义编码延续 k8sjk 的 8 只追加 ASCII, 不误伤) + 有未提交码。
        -- ⚠ 不能用 net_chars>1: 码与候选等长±1 的选字(mmmm 4码→「莫名其妙呒」
        -- 5字, 净增 1)会被误判组词中间态吞掉 → 第一次空格不上字, 第二次才全发
        -- 带多余空格(2026-11-29 219 实测; mm→莫名其妙 2→4 净增 2 只是巧合命中)。
        -- 翻页(→/←)是 compose key 前面已 return; v 模式单空格走 vCommit 独立
        -- return 不到这里 —— 均不误伤。
        local is_commit_key = char == " " or (type(char) == "string" and #char == 1
            and char:byte() >= 48 and char:byte() <= 57) -- 空格 or 0-9 数字选字
        local sep_commit = ime_active and is_commit_key
            and appended:match("[\228-\233]") ~= nil -- UTF-8 汉字首字节
            and before_len > self._vt_sent
        if norm_a ~= norm_c and not sep_commit then
            -- IME 组词写入: 光标在行中先回拉已提交行尾(组词区只认行尾)
            local pos = pre_pos or clin + 1
            pullToLineTail(self, pos, clin)
            return
        end
        -- 直通字符 + 光标在已提交行内 → 真行中插入
        local pos = pre_pos or clin + 1
        if pos >= 1 and pos <= clin then
            local ch = table.remove(self.charlist) -- 摘掉刚追加在尾部的副本
            table.insert(self.charlist, ls + pos, ch)
            self._vt_sent = after_len -- 整行(含新字符)都已提交
            self.charpos = pos + 1
            self:_ctrlWrite(ch)       -- shell 在其光标处插入, 与本地一致
            if ch:find("\r", 1, true) then
                self._vt_bar_line = nil    -- 回车: 本行结束
                self._vt_line_start = after_len
                self.charpos = 1
            else
                local bchars = util.splitToChars(self._vt_bar_line or "")
                table.insert(bchars, pos, ch)
                self._vt_bar_line = table.concat(bchars)
            end
            self:refreshInputBar()
            return
        end
    end
    -- 行尾路径(IME 提交/行尾追加): 光标停在行中时先回拉
    --
    -- 但"净减"不等于提交: 继续打拼音/切候选时, 新候选串可能比上一条短
    -- (单候选提示没有方括号), 这只是组词中间态。误当提交会把候选文字发给
    -- 终端, 随后 IME 删预览又按"已提交字符"补发退格(vim 里表现为前一个词
    -- 被吃掉)。字母与候选切换键只会刷新候选, 一律不发送。
    local function is_compose_key(c)
        if not c then return false end
        -- →/← 是多字节(3B),必须先于单字节判据匹配;否则辣条增强模式下
        -- 输入框只留拼音草稿(无 ']' 兜底),翻页键会把草稿冲发进 PTY。
        if c == "→" or c == "←" then return true end
        if #c ~= 1 then return false end
        local b = c:byte()
        return (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
    end
    -- 只在 IME 布局生效: EN 直通布局里字母就是真实输入, 逐键必须立刻发
    -- (曾误拦 → 英文打字整串不显示, 只有按空格/回车才吐出来)
    if ime_active and is_compose_key(char) then
        return
    end
    local pos = pre_pos or clin + 1
    self:_vtCommitTail(tail, after_len, pos, clin)
end

-- libvterm 光标列(0-based); 未挂 vt 返回 nil。提交路径判回显先行用。
function VTermView:_vtCursorCol()
    if not (self.vt_lib and self.vt) then return nil end
    local state = self.vt_lib.vterm_obtain_state(self.vt)
    local p = ffi.new("VTermPos")
    self.vt_lib.vterm_state_get_cursorpos(state, p)
    return p.col
end

function VTermView:_vtCommitDraft()
    local after_len = #self.charlist
    if after_len <= (self._vt_sent or 0) then
        self:refreshInputBar()
        return
    end
    local tail = table.concat(self.charlist, "", self._vt_sent + 1, after_len)
    -- 组词中间态(尾 ']')不提交; 选字后 stack 已清空, 正常不会有 ']'
    if tail:sub(-1) == "]" then
        self:refreshInputBar()
        return
    end
    local ls = self._vt_line_start or 0
    local pos = self.charpos or (after_len - ls + 1)
    local clin = (self._vt_sent or 0) - ls
    self:_vtCommitTail(tail, after_len, pos, clin)
end

-- 合并式提交已由事件边界(_vtKeyEventEnd)取代, 见 _installInputBoundary 注释

-- Ctrl 修饰 + PTY 写入
function VTermView:_ctrlWrite(data)
    if self:_ctrlPending() then
        -- 标准 C0 控制字符变换: Ctrl+<chr(0x40..0x5F)> = chr(code-0x40)。
        -- 覆盖 A-Z(既有)与 @ [ \ ] ^ _(Ctrl+]=0x1D 是 vim 帮助跳 tag 的
        -- 标准键); 小写字母同变换; Space→NUL(0x00); ?→DEL(0x7F)。
        -- 其余(ESC 序列/数字/符号)不变换, 首字符之外原样透传。
        local b = data:sub(1, 1):byte()
        if b then
            local ctrl
            if b >= 0x61 and b <= 0x7A then
                ctrl = b - 0x60
            elseif b >= 0x40 and b <= 0x5F then
                ctrl = b - 0x40
            elseif b == 0x20 then
                ctrl = 0x00
            elseif b == 0x3F then
                ctrl = 0x7F
            end
            if ctrl then
                data = string.char(ctrl) .. data:sub(2)
            end
        end
        self:_setCtrlPending(false)
        -- Ctrl 是一次性修饰: 用掉后通知按钮把下划线撤掉
        if self._vt_on_ctrl_used then self:_vt_on_ctrl_used() end
    end
    if self._vt_write then self._vt_write(data) end
end

-- 按钮行/方向键等直接发送通道。
-- ⚠️不 refreshInputBar: 候选条内容只由 charlist/_vt_bar_line 驱动, 而它们
-- 只在 addChars/delChar/_vtKeyEventEnd 里改(这三处已各自显式刷新)。方向键/
-- PgUp·Dn/鼠标序列/连发 tick 从不改候选条, 若在这里刷新会给每个导航键与
-- 每个 0.2s 连发 tick 招来一次全宽脏区 + 整屏 paintTo(纯浪费, 且易触发 ui 波形)。
function VTermView:sendBytes(seq)
    if not seq or #seq == 0 then return end
    self:_ctrlWrite(seq)
end

-- 类方法 = 纯草稿缓冲编辑(键盘直通与 IME 内部 raw 调用都落在这里):
-- 绝不直接发送, 提交统一由事件边界(_vtKeyEventEnd)按差分判定
function VTermView:addChars(chars, skip_callback, skip_table_concat)
    if not chars or #chars == 0 then return end
    -- 终端 Enter 语义: 软键盘回车发 \n(LF), 但 raw 模式的 TUI(pi agent 等)
    -- 只认 \r(CR) 为"发送"、\n 是换行。统一改发 \r: canonical shell 由 tty
    -- 的 icrnl 转回 \n, readline 两者皆收, 三种场景全兼容。
    chars = chars:gsub("\n", "\r")
    self:_bufAppend(chars)
    self:refreshInputBar()
end

function VTermView:delChar()
    local n = #self.charlist
    if n == 0 then
        -- 草稿缓冲为空: 方向键调出的历史命令等内容在 shell 的 readline 行上,
        -- 不经过草稿缓冲(方向键直接发 PTY 字节)——此时 ⌫ 必须盲发真实退格,
        -- 由 readline/程序自行处理, 否则历史命令无法逐字符删除。
        self:_ctrlWrite("\127")
        return
    end
    local ls = self._vt_line_start or 0
    local clin = self._vt_sent - ls -- 当前行已提交长度
    local pos = self.charpos or (n - ls + 1)
    -- 草稿区(IME 组词, 只存在于 charlist 尾部): 只删本地草稿不发,
    -- 光标回到新末尾 —— 组词编辑不触碰已提交行
    if pos > clin + 1 then
        table.remove(self.charlist)
        self.charpos = #self.charlist - ls + 1
        self:refreshInputBar()
        return
    end
    if pos <= 1 then
        -- 行首/本行模型为空(典型: ↑ 调出的历史命令不在模型里): 盲发退格,
        -- 由 readline/lineedit 自行处理 —— 否则历史命令无法逐字删除
        self:_ctrlWrite("\127")
        return
    end
    local gidx = ls + pos - 1 -- 行内下标 → charlist 全局下标
    if gidx < 1 or gidx > n then return end
    local ch = table.remove(self.charlist, gidx)
    self.charpos = pos - 1
    if gidx <= self._vt_sent then
        -- 删已提交字符 = 真实终端退格; 输入条镜像按行内位置同步
        self._vt_sent = self._vt_sent - 1
        -- 不变式 sent ≥ ls(行起点不能越过提交前缀): 历史回溯等脏状态下
        -- ⌫ 可能把 sent 减穿 ls, 不钳制则后续 maxpos=0 光标错乱
        if self._vt_sent < ls then self._vt_line_start = self._vt_sent end
        -- 删除语义分派: raw 模式且不在 shell 提示符行 = 全屏编辑器。
        -- 退格粒度按编辑器身份(bin/editor.kind 实时读, 见 PTY:editorByteLevel):
        -- 字符级 utf8 vim = 1 个 \x7f 删 1 字; 字节级 busybox vi 需 #字节 个
        -- \x7f 删净。无文件(nil)保守按字节级。
        local byte_level = true
        if self.pty then byte_level = self.pty:editorByteLevel() end
        if self._vt_local and self.pty and not self.pty:isCanonical()
            and not self.pty:lineActive() then
            if byte_level then
                self:_ctrlWrite(string.rep("\127", #ch))
            else
                self:_ctrlWrite("\127")
            end
        else
            self:_ctrlWrite("\127")
        end
        local bchars = util.splitToChars(self._vt_bar_line or "")
        if pos <= #bchars + 1 then table.remove(bchars, pos - 1) end
        self._vt_bar_line = table.concat(bchars)
    end
    self:refreshInputBar()
end

function VTermView:delWord(left_to_cursor)
    self:sendBytes("\23") -- Ctrl+W (Lua 转义是十进制: 23 = 0x17)
end

function VTermView:delToStartOfLine()
    -- Ctrl-U: shell 删"行首到光标"; 视图模型同步(影子行合成的行内容依据)
    local ls = self._vt_line_start or 0
    local clin = self._vt_sent - ls
    local pos = math.max(1, math.min(self.charpos or (clin + 1), clin + 1))
    for _ = 1, pos - 1 do
        table.remove(self.charlist, ls + 1)
    end
    self._vt_sent = math.max(ls, self._vt_sent - (pos - 1))
    if self._vt_bar_line then
        local bchars = util.splitToChars(self._vt_bar_line)
        for _ = 1, math.min(pos - 1, #bchars) do
            table.remove(bchars, 1)
        end
        self._vt_bar_line = #bchars > 0 and table.concat(bchars) or nil
    end
    self.charpos = 1
    self:sendBytes("\21") -- Ctrl+U (21 = 0x15; 原先写成 \025=25 实际发的是 Ctrl-Y)
end

-- 行中光标模型: ←/→ 同步移动本地 charpos(行内相对)与 shell readline 光标。
-- 有未提交草稿时 shell 行终点 = 已提交前缀末尾, 光标钳制于此。
function VTermView:leftChar(skip_callback)
    local ls = self._vt_line_start or 0
    local n, sent = #self.charlist, self._vt_sent
    local maxpos = math.max(1, (n > sent) and (sent - ls + 1) or (n - ls + 1))
    local pos = math.min(self.charpos or maxpos, maxpos)
    self.charpos = math.max(1, pos - 1)
    self:sendBytes(SEQ_LEFT)
end

function VTermView:rightChar(skip_callback)
    local ls = self._vt_line_start or 0
    local n, sent = #self.charlist, self._vt_sent
    local maxpos = math.max(1, (n > sent) and (sent - ls + 1) or (n - ls + 1))
    local pos = math.min(self.charpos or maxpos, maxpos)
    self.charpos = math.min(pos + 1, maxpos)
    self:sendBytes(SEQ_RIGHT)
end

function VTermView:upLine(skip_callback)
    self.charpos = nil -- 换历史行: 行内容整体被 shell 替换, 光标模型重置
    self:sendBytes(SEQ_UP)
end

function VTermView:downLine(skip_callback)
    self.charpos = nil
    self:sendBytes(SEQ_DOWN)
end

function VTermView:goToStartOfLine(skip_callback)
    self.charpos = 1 -- 行首键同步光标模型(有草稿时 readline 也在提交行内移动)
    self:sendBytes(SEQ_HOME)
end

function VTermView:goToEndOfLine(skip_callback)
    local ls = self._vt_line_start or 0
    local n, sent = #self.charlist, self._vt_sent
    self.charpos = (n > sent) and (sent - ls + 1) or (n - ls + 1)
    self:sendBytes(SEQ_END)
end

function VTermView:scrollUp(skip_callback, lines)
    if self._vt_sb_mode and self._vt_sb then
        if self._vt_sb:scrollUp(lines or 1) > 0 then self:queueDirty(self:_gridRegion()) end
        return
    end
    self:sendBytes(SEQ_PGUP) -- PageUp
end

function VTermView:scrollDown(skip_callback, lines)
    if self._vt_sb_mode and self._vt_sb then
        -- 单次脏化: 滚动有位移 或 已回到底(实时帧) 都要重画, 但两种条件
        -- 同时成立时只标一次(合并进 queueDirty 本就会做, 这里省一次 _gridRegion 分配)。
        if self._vt_sb:scrollDown(lines or 1) > 0
            or not self._vt_sb:isScrolling() then
            self:queueDirty(self:_gridRegion())
        end
        return
    end
    self:sendBytes(SEQ_PGDN) -- PageDown
end


end

return M
