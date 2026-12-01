--[[--
VTerm 终端网格视图:继承 InputText 以复用 InputDialog / VirtualKeyboard 集成,
但渲染、输入与脏区管理完全接管。

集成三原则(对齐官方 terminal.koplugin 的 TermInputText):
1. init 绝不改动 self.dimen / self.width / self.height —— InputDialog 全屏模式
   依赖探针实例(for_measurement_only)诚实测高,谎报尺寸会造成布局残留空洞;
2. paintTo 把 libvterm 单元网格画进 InputText 文本区原点,并记录绝对坐标;
3. 局部刷新标脏到 self.parent(顶层对话框) —— UIManager 只重绘顶层 widget,
   标脏在子 widget 上永远无人消费,表现为"内容已到、屏幕从不刷新"。

中文输入(拼音/笔画 IME)沙箱:
KOReader 的 zh 键盘通过 util.wrapMethod 包装 inputbox 的 addChars/delChar 做
"原地候选"组词 —— 组合期间反复在缓冲区里写候选预览(如 你[妮泥…])再删除重写,
且内部编辑必须能走 inputbox.addChars:raw_method_call(实例字段必须保持其
WrappedFunction,覆盖即崩)。因此 VTermView 的 addChars/delChar 一律只写
本地草稿缓冲(绝不直接碰 PTY),提交统一走 UIManager:nextTick 合并 ——
同一次按键事件的 IME 删除+重写在事件收口后才结算,不会中途外泄:
  - 尾字符是 ']' → 候选预览未收口,组词中,不发;
  - 否则全部未发尾部一次性提交。
代价: IME 首字母落入的首候选(草稿)会先发后退格(需 PTY 置 IUTF8),
字节流自校正,最终内容正确。
]]

local Blitbuffer = require("ffi/blitbuffer")
local bit = require("bit")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local InputText = require("ui/widget/inputtext")
local RenderText = require("ui/rendertext")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local ffi = require("ffi")
local util = require("util")
local Screen = require("device").screen

-- 方向/功能键序列常量: 生产路径复用, 免每次手势重建字面量。
local SEQ_UP, SEQ_DOWN = "\27[A", "\27[B"
local SEQ_LEFT, SEQ_RIGHT = "\27[D", "\27[C"
local SEQ_PGUP, SEQ_PGDN = "\27[5~", "\27[6~"
local SEQ_HOME, SEQ_END = "\27[H", "\27[F"
-- 罗盘制方向→方向键(真机 ges.log 实证全是 south/north/east/west), 对角取主轴
-- 垂直轴优先(终端 ↑/↓ 最常用); 列表顺序即优先级, 收敛成文件局部免每次分配表。
local ARROW_MAP = {
    north = SEQ_UP, south = SEQ_DOWN, east = SEQ_RIGHT, west = SEQ_LEFT,
    up = SEQ_UP, down = SEQ_DOWN, right = SEQ_RIGHT, left = SEQ_LEFT,
}
local ARROW_AXES = { "north", "south", "east", "west", "up", "down", "right", "left" }

-- 行中光标回拉到已提交行尾(组词/行尾追加前): 复用两处(_vtKeyEventEnd 的
-- IME 组词写入与行尾提交路径)。pos>clin 表示已在行尾, 无需发键。
local function pullToLineTail(view, pos, clin)
    if pos <= clin then
        view:sendBytes(string.rep(SEQ_RIGHT, clin + 1 - pos))
        view.charpos = clin + 1
    end
end

local VTermView = InputText:extend{
    name = "VTermView",
    vt = nil,
    screen = nil,
    vt_lib = nil,
    rows = 24,
    cols = 80,
    font_size = 18,
    cell_w = 10,
    cell_h = 20,
    baseline = 15,
    face_mono = nil,
    face_cjk = nil,
    _inner_off = 0,
    _cell_tmp = nil,
    _pos_tmp = nil,
    _vt_sent = 0,          -- charlist 前缀中已提交到 PTY 的字符数(charlist 跨行累积)
    _vt_line_start = 0,    -- 当前行在 charlist 中的起点(上个回车时的 _vt_sent)
                           -- 行中光标模型: charpos = 光标在**当前行**内的位置(1..行长+1),
                           -- ←/→ 同步移动本地与 shell 光标; 打字/⌫ 按 charpos 插入/删除,
                           -- 全局下标 = _vt_line_start + charpos - 1
    _vt_bar_line = nil,    -- 输入条"本行中文镜像": 已提交内容(shell 回显为 ? 的部分)
    _vt_ctrl_pending = false,
    _vt_local = false,     -- 本地会话(busybox vi 字节级退格适配)
    _vt_dirty = nil,
    _vt_refresh_pending = false,
    _vt_write = nil,       -- main.lua 注入的 PTY 写入+回读闭包
    _vt_sb = nil,          -- scrollback.lua 实例(本地滚动历史)
    _vt_sb_mode = false,   -- ⇕ 翻页层: true=上下滑发 PgUp/PgDn(⇆关)/翻本地历史(⇆开)
    _vt_page_dir = nil,    -- ⇆关: 本次拖动已处理的翻页方向(pan 流与收尾 swipe 去重)
    _vt_arrows = false,    -- 方向手势开关: true=网格上滑动发方向键
    _vt_shift_mode = false,-- Shift 挂起状态缓存(跨键盘收起/全屏持久化)
    _vt_plugin = nil,      -- main.lua(插件单例): Ctrl 挂起状态存这里——
                           -- ⚠️真机实证 view 实例会随 dialog 重建而分叉, 状态存
                           -- view 上会被写进旧实例(点 Ctrl 改 self.view, 手势到
                           -- 的却是另一个实例), Ctrl+触摸→右键恒失效。
    _vt_arrow_ges = nil,   -- 已注册的手势对象(关闭时摘除)
    STABLE_PX = 12,        -- 手指停住判定阈值(px): 位移小于此视为抖动, 不重置停顿计时
    SWIPE_UNIT = 120,      -- 同向拖动累计多少像素才发一发(防误触/刷屏; 约两行字高)
    REPEAT_DELAY = 1.0,    -- 停住满多少秒开始连发
    REPEAT_PERIOD = 0.2,   -- 连发周期(秒): 5 次/秒(用户定稿)
    _vt_collapsed = false, -- ⌨ 收起态(按钮栏+软键盘全收): tap 网格唤回
    _vt_toggle_cb = nil,   -- main.lua 注入的收放切换回调
    _vt_extra_h = 0,       -- 收起手术后额外占位高度(原按钮栏空间, 网格扩展区)
}

-- 收起手术后: vgroup 排版时让 view 多占 _vt_extra_h(原按钮栏的空间),
-- 否则网格扩展行会画进 vgroup 之外的区域留下按钮栏残影。
function VTermView:getSize()
    local sz = InputText.getSize(self)
    if self._vt_extra_h and self._vt_extra_h > 0 then
        sz = sz:copy()
        sz.h = sz.h + self._vt_extra_h
    end
    return sz
end

function VTermView:init()
    -- 字号用户可调(G_reader_settings 持久化, main.lua 设置入口写), 默认 18
    local G_reader_settings = rawget(_G, "G_reader_settings")
    local saved_fs = G_reader_settings and G_reader_settings:readSetting("vterm_font_size")
    if saved_fs then self.font_size = saved_fs end -- 类默认 18 在场, 有存值即覆盖

    InputText.init(self)

    -- InputDialog 会先造一个 for_measurement_only 探针实例测行高,
    -- 探针的 rows/cols 无意义,字体测量也不必做
    if self.for_measurement_only then return end

    -- 西文等宽字体 + 中文 CJK 字体(KOReader 内置 noto/NotoSansCJKsc)
    self.face_mono = Font:getFace("DroidSansMono.ttf", self.font_size)
        or Font:getFace("infont", self.font_size)
    self.face_cjk = Font:getFace("NotoSansCJKsc-Regular.otf", self.font_size)
        or self.face_mono

    -- 测量单宽基准单元格(getFace 内部已按 DPI 缩放)
    local glyph_m = RenderText:getGlyph(self.face_mono, string.byte("M"), false)
    self.cell_w = glyph_m and glyph_m.ax or math.floor(self.font_size * 0.6)
    local h, asc = self.face_mono.ftsize:getHeightAndAscender()
    self.cell_h = math.ceil(h)
    self.baseline = math.floor(asc + 0.5)

    -- 候选字条: 独立窄条带, 固定在分配区最底(下沿=键盘按钮行), 与上方网格
    -- 绝不重叠 —— 候选字永远不遮挡终端输出。条带高度按 CJK 字形实际墨高
    -- + 西文降部预留(字体行高含大量上下留白, 直接用它会把文字顶得离键盘
    -- 很远并白吃一整行); 上沿一条细线紧贴网格末行。
    -- 字体统一: 拼音辣条(imebar)在场时, 条带改用它的 "cfont" 与它算出的墨高,
    -- 与辣条自身条带完全一致(用户要求"字体统一/完全用拼音辣条取代内置字条")。
    -- 字号直接问辣条 getFontSize()(用户设置 + 自适应默认它已算好), 不再跨插件
    -- 复制公式 —— 以前两边靠注释互相提醒同步, 改一处漏一处就高度不一致。旧版
    -- imebar 没这个查询时回退到同 key 同公式的本地副本。
    -- cfont 是 KOReader 全局资源; 辣条未安装时这个 face 仍存在, 视觉退化为
    -- "换了个字体", 但候选内容/交互不变, 可接受。
    local ime_api = package.loaded["imebar_api"]
    local G_settings = rawget(_G, "G_reader_settings")
    local font_saved = G_settings and G_settings:readSetting("imebar_font_size")
    local bar_base
    if ime_api and type(ime_api.getFontSize) == "function" then
        local ok, fs = pcall(ime_api.getFontSize)
        if ok and type(fs) == "number" and fs >= 18 then bar_base = fs end
    end
    bar_base = bar_base or ((type(font_saved) == "number" and font_saved >= 18 and font_saved <= 64)
        and font_saved or (function()
            local short = math.min(Screen:getWidth(), Screen:getHeight())
            return short > 600 and math.min(64, 24 + math.floor((short - 600) / 100)) or 24
        end)())
    local ok_face, bar_face = pcall(function() return Font:getFace("cfont", bar_base) end)
    if ok_face and bar_face then
        local g_cjk, g_desc
        pcall(function()
            g_cjk = RenderText:getGlyph(bar_face, 0x5019, false)
            g_desc = RenderText:getGlyph(bar_face, 0x67, false)
        end)
        self.bar_face = bar_face
        self.cjk_ink_h = (g_cjk and g_cjk.bb and g_cjk.bb:getHeight()) or math.ceil(self.cell_h * 0.85)
        self.cjk_ink_t = (g_cjk and g_cjk.t) or math.floor(self.cell_h * 0.7)
        self.cjk_desc = math.max(0, (g_desc and g_desc.bb and (g_desc.bb:getHeight() - g_desc.t)) or 0)
    else
        local g_cjk = RenderText:getGlyph(self.face_cjk, 0x5019, false) -- 候
        local g_desc = RenderText:getGlyph(self.face_cjk, 0x67, false)  -- g
        self.cjk_ink_h = (g_cjk and g_cjk.bb:getHeight()) or math.ceil(self.cell_h * 0.85)
        self.cjk_ink_t = (g_cjk and g_cjk.t) or math.floor(self.cell_h * 0.7) -- 基线到墨迹顶
        self.cjk_desc = math.max(0, (g_desc and (g_desc.bb:getHeight() - g_desc.t)) or 0)
        self.bar_face = self.face_cjk
    end
    -- 上下留白 0, 与 imebar 的 pad_v=0 对齐(用户要求字条紧贴文字统一高度)。
    self.bar_h = math.max(1, self.cjk_ink_h + self.cjk_desc)
    local local_bar_h = self.bar_h
    -- 条带高度以辣条为准(widget 模式它画在这条带里): 字体/字号已在上面问
    -- getFontSize() 对齐, 两边度量的 ink_h+desc 天然相等。⚠ getBarHeight 是信任
    -- 边界: 真机见过它偶发返回异常大值(153px vs 正常 61px), 只在 <=1.5x 本地
    -- 度量时才采纳, 否则回退本地值 —— 绝不无条件信任。这个 self.bar_h 是后续
    -- 网格预留 + 条带锚点 + widget 高度的**唯一来源**(见 _vtImeBandRect)。
    if ime_api and type(ime_api.getBarHeight) == "function" then
        local ok, bh = pcall(ime_api.getBarHeight)
        if ok and type(bh) == "number" and bh > 0 and bh <= local_bar_h * 1.5 then
            self.bar_h = bh
        end
    end
    self.bar_h_full = self.bar_h -- 条带全高; 非 IME 布局归零给网格腾行
    self.cols = math.max(20, math.floor(self.width / self.cell_w))
    -- InputText 结构: FrameContainer(margin+bordersize+padding) > TextBoxWidget
    -- 网格从该内边距之后起画。
    -- 网格可用高 = 网格顶(y+off) 到条带顶(框架底-bar_h): 即框架高 - 条带 - 上内边距。
    -- 旧公式 height-bar_h 少算了一个 off(框架底比内容底低 off), 末行与条带/键盘
    -- 之间总空出约一行(用户报「光标和软键盘间总有 1 行空白」)。
    self._inner_off = (self.margin or 0) + (self.bordersize or 0) + (self.padding or 0)
    local frame_h = (self.dimen and self.dimen.h) or (self.height + 2 * self._inner_off)
    self.avail_rows_h = math.max(self.bar_h, frame_h - self.bar_h - self._inner_off)
    self.rows = math.max(3, math.floor(self.avail_rows_h / self.cell_h))

    self._cell_tmp = ffi.new("VTermScreenCell")
    self._pos_tmp = ffi.new("VTermPos")

    -- 输入沙箱: 类方法只做草稿缓冲, 提交由事件边界按差分判定
    self._vt_sent = 0
    self:_watchKeyboardLayout()
    if rawget(self, "addChars") then
        self:_wrapImeFunc()           -- zh 系布局: IME wrapped 已在场
        self._vt_bar_visible = true   -- IME 布局显示输入条
    else
        self:_installInputBoundary()  -- en 等: 兜底边界
        self._vt_bar_visible = false  -- 直通布局隐藏输入条
    end
    -- 条带高度按布局生效(EN 布局 grid 多吃 1~2 行); init 时无需 resize 回调
    self:_vt_setBarVisible(self._vt_bar_visible)
    -- 拼音辣条(imebar.koplugin)在场时, 把它的候选出口接到 vterm 自绘条带位:
    -- 复用引擎增强模式(完整候选/数字选字/翻页/v 模式), 候选串画在本 view 预留
    -- 的条带上 —— 不新建 widget、不盖功能键。未安装/关闭则无副作用。
    self:_vt_tryImebar()
end

-- 拼音辣条(imebar.koplugin)在场时, 候选走它的引擎增强模式, 条带位由本 view
-- 提供(不新建 widget、不盖功能键)。检测按辣条兼容指南: API 表存在 ≠ 可用
-- (装过但被禁用也会写入 loaded), isEnabled() 明确说"没启用"就整场放弃;
-- 旧版没有 isEnabled 时靠注册的返回值判定。
function VTermView:_vt_tryImebar()
    local api = package.loaded["imebar_api"]
    if not api then return end
    if (self.bar_h or 0) <= 0 then return end -- EN 直通布局无条带
    if type(api.registerAnchor) ~= "function" and type(api.mountExternal) ~= "function" then return end
    if type(api.isEnabled) == "function" then
        local ok, on = pcall(api.isEnabled)
        if ok and not on then return end -- 装了解但禁用: 本次终端不重试, 重新打开生效
    end
    self._vt_imebar_want = true
    self._vt_imebar_retry = 0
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
        if registered then
            -- 尽力再静态 mount 一次(让当前键盘立刻显示), 失败也无妨(锚点会兜底)
            if type(api.mountExternal) == "function" then
                pcall(api.mountExternal, kb, rect)
            end
            self._vt_imebar_want = nil
            self._vt_imebar_active = true
            self._vt_imebar_retry = 0
        end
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
    local ime_text = self._vt_imebar_active and (self._vt_imebar_text or "")
    if not ime_text then
        return table.concat(self.charlist, "", self._vt_sent + 1, #self.charlist)
    end
    local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
    local live = IME and IME._live
    -- 直通字符(大写首字母/未映射符号)不进引擎码桶, 引擎记在 _literal; 不拼上
    -- 则预览缺字符(vterm 打 "Test": T 隐形, 只显 est)
    local lit = (live and not live.v_text and live._literal) or ""
    local code = (live and not live.v_text and live.imebar_code) or nil
    if not code or code == "" then
        if lit ~= "" then return lit .. ime_text end
        return ime_text
    end
    if ime_text ~= "" then return lit .. code .. " " .. ime_text end
    return lit .. code -- 组合中无候选(自定义码前缀)时也显码
    -- (返回前不截尾: 调用方条带 TextWidget 自带宽度截断; preedit 路径单独截)
end

-- 条带按布局自适应: IME 布局保留全高(组词/候选唯一绘制处), 直通布局归零。
-- 返回 rows 是否变化(调用方负责 vterm_set_size + pty winsize 同步)。
function VTermView:_vt_setBarVisible(visible)
    local target = visible and (self.bar_h_full or 0) or 0
    if (self.bar_h or 0) == target then return false end
    self.bar_h = target
    local old_rows = self.rows
    -- 与 init 同公式: 框架高 - 条带 - 上内边距(见 init 注释)
    local frame_h = (self.dimen and self.dimen.h) or (self.height + 2 * (self._inner_off or 0))
    self.avail_rows_h = math.max(self.bar_h, frame_h - self.bar_h - (self._inner_off or 0))
    self.rows = math.max(3, math.floor(self.avail_rows_h / self.cell_h))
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
    return self.rows ~= old_rows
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

-- ANSI 16 色的近似亮度(xterm 默认色板, e-ink 灰阶映射用)
local _ANSI16_LUM = { 0, 61, 121, 182, 22, 84, 143, 205, 85, 76, 149, 226, 28, 104, 178, 255 }
local _CUBE_LV = { 0, 95, 135, 175, 215, 255 }

-- indexed 色 → 亮度(xterm 256 色板: 0-15 标准, 16-231 6x6x6 立方, 232-255 灰阶)
local function indexedLum(idx)
    if idx >= 232 and idx <= 255 then
        return 8 + (idx - 232) * 10
    elseif idx < 16 then
        return _ANSI16_LUM[idx] or 0
    end
    local i = idx - 16
    local lv = _CUBE_LV
    return math.floor((lv[math.floor(i / 36) + 1] * 30
        + lv[math.floor((i % 36) / 6) + 1] * 59
        + lv[i % 6 + 1] * 11) / 100)
end

-- Color8(灰阶)按亮度 memo: 整屏重绘里每个非默认背景格都会调 _cellBgGray,
-- 亮度只有 0-255 共 256 种(+ 深色 indexed 重映射的 180), 缓存后零逐格 cdata 分配。
local _gray_cache = {}
local function gray(lum)
    local c = _gray_cache[lum]
    if not c then
        c = Blitbuffer.Color8(lum)
        _gray_cache[lum] = c
    end
    return c
end

-- cell 背景色 → e-ink 灰阶 Color8。
-- **2026-11-21 用户定调两步走**: ①背景渲染停用 —— tmux/pi 等应用的灰背景
-- (状态行/面板/高亮/bce 填充)在墨水屏上全是噪音; ②但 vim VISUAL 触摸选区
-- 必须有视觉反馈 —— 本地 vim 选区 = indexed 248(浅灰), 白名单放行。
-- 其余一律不画, 只留白底黑字 + reverse 反白(黑底白字是文字语义不算背景)。
-- 历史教训(留档): ①libvterm 默认 pen bg=RGB 黑, 按亮度渲染会涂黑全屏历史;
-- ②termux 彩色输出行尾 bce 擦除填深色 bg 空白格, 恢复主屏后成洗不掉的
-- 灰块(灰在 fb 里, full 刷新如实重刷); ③VTermScreenCell 无 s 成员, 字符在
-- chars[] uint32 码点数组(空格=32, 空=0), FFI 结构上访问 .s 直接崩溃。
function VTermView:_cellBgGray(cell)
    local bg = cell.bg
    if not bg then return nil end
    if bit.band(bg.type, 0x01) == 0x01 and bg.indexed.idx == 248 then
        -- 选区灰 168 向白挪 1/3 → 197(用户定调"调浅1/3", 真机目视偏深)
        local lum = indexedLum(248)
        return gray(lum + math.floor((255 - lum) / 3))
    end
    return nil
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
            local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
            local live = IME and IME._live
            ib._vt_pe_code_key = (live and not live.v_text
                and ((live._literal or "") .. (live.imebar_code or ""))) or ""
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
    local wadd = rawget(self, "addChars")
    if type(wadd) == "table" and wadd._vt_ime_active and is_compose_key(char) then
        return
    end
    local pos = pre_pos or clin + 1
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

-- libvterm 光标列(0-based); 未挂 vt 返回 nil。提交路径判回显先行用。
function VTermView:_vtCursorCol()
    if not (self.vt_lib and self.vt) then return nil end
    local state = self.vt_lib.vterm_obtain_state(self.vt)
    local p = ffi.new("VTermPos")
    self.vt_lib.vterm_state_get_cursorpos(state, p)
    return p.col
end

-- 保持 preedit 显示直到远端回显覆盖它(见 _vtKeyEventEnd 提交段注释)。
-- 记录当前光标行屏幕 y; queueDirty 收到覆盖该行的标脏(回显 damage)即解除;
-- 2s 超时兜底强制清(实测回显最慢 843ms, 0.5s 会被越过)。
local function holdlog(view, msg)
    local ok_t, time = pcall(require, "ui/time")
    local us = ok_t and time and time.realtime and time.realtime() or 0
    local f = io.open("/mnt/us/koreader/plugins/vterm.koplugin/hold_probe.log", "a")
    if f then
        f:write(string.format("[%s.%03d] ", os.date("%H:%M:%S"), math.floor(us / 1000) % 1000),
            msg, string.char(10))
        f:close()
    end
end
function VTermView:_vtHoldPreedit()
    if not (self._vt_imebar_active and self.screen and self.vt_lib and self.vt) then return end
    local state = self.vt_lib.vterm_obtain_state(self.vt)
    if not state or not self.dimen then return end
    local p = ffi.new("VTermPos")
    self.vt_lib.vterm_state_get_cursorpos(state, p)
    if p.row < 0 or p.row >= self.rows then return end
    self._vt_pe_hold = self.dimen.y + (self._inner_off or 0) + p.row * self.cell_h
    self._vt_pe_snap = self._vt_pe_code_key -- 提交前码快照(paintTo hold 期间续画)
    holdlog(self, "HOLD set y=" .. tostring(self._vt_pe_hold) .. " snap=" .. tostring(self._vt_pe_snap))
    UIManager:scheduleIn(2.0, function()
        if self._vt_pe_hold and self.dimen then
            self._vt_pe_hold = nil
            self._vt_pe_snap = nil -- 兜底强清: 快照一并作废
            holdlog(self, "HOLD timeout-force")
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

function VTermView:_vtCommitDraft()
    local after_len = #self.charlist
    if after_len <= (self._vt_sent or 0) then
        self:refreshInputBar()
        return
    end
    local ls = self._vt_line_start or 0
    local tail = table.concat(self.charlist, "", self._vt_sent + 1, after_len)
    -- 组词中间态(尾 ']')不提交; 选字后 stack 已清空, 正常不会有 ']'
    if tail:sub(-1) == "]" then
        self:refreshInputBar()
        return
    end
    local pos = self.charpos or (after_len - ls + 1)
    local clin = (self._vt_sent or 0) - ls
    pullToLineTail(self, pos, clin)
    self._vt_sent = after_len
    if tail:find("\n", 1, true) or tail:find("\r", 1, true) then
        self._vt_bar_line = nil
        self._vt_line_start = after_len
        self.charpos = 1
    else
        self._vt_bar_line = (self._vt_bar_line or "") .. tail
        self.charpos = after_len - ls + 1
    end
    local cur_col0 = self:_vtCursorCol()
    for _, ch in ipairs(util.splitToChars(tail)) do
        self:_ctrlWrite(ch)
    end
    -- 同 _vtKeyEventEnd: 已发送的直通字符清引擎 _literal(防隐形 pe 顶格)
    local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
    if IME and IME._live then IME._live._literal = nil end
    -- 触摸选字提交同样保持 preedit 无缝(与 _vtKeyEventEnd 提交段同理由);
    -- 回显先行判定同 _vtKeyEventEnd(write-roundtrip 已落格则跳过 hold)
    if self._vt_imebar_active and tail:find("\r", 1, true) == nil
        and tail:find("\n", 1, true) == nil and tail:match("[\228-\233]")
        and (self:_vtCursorCol() or 0) <= (cur_col0 or 0) then
        self:_vtHoldPreedit()
    end
    -- 上字(含汉字提交)后延迟补刷一帧(见 _vtScheduleBandWash), 同 _vtKeyEventEnd
    if self._vt_imebar_active and tail:match("[\228-\233]")
        and tail:find("\r", 1, true) == nil then
        self:_vtScheduleBandWash()
    end
    self:refreshInputBar()
end

-- 合并式提交已由事件边界(_vtKeyEventEnd)取代, 见 _installInputBoundary 注释

-- 刷新候选字条区域: 从网格末行下沿到分配区底(=键盘上沿), 含细线与候选字;
-- 条带内的旧文字必须整块重绘, 否则局部刷新会留下上一帧的字形残影
function VTermView:refreshInputBar()
    if (self.bar_h or 0) <= 0 then return end -- 直通布局无条带(组词不用)
    if not self.dimen then return end
    local off = self._inner_off
    -- widget 模式不标脏条带区: 白底/细线/候选全由 ImeBar widget 用 "ui" 波形
    -- 自刷。这里再标脏会随 _vtFlush 走 fast(A2) 波形重刷同一区域 —— A2 只有
    -- 黑白两级, 灰色细线直接刷没, 与 widget 的 ui 刷一灭一现 = 输入时细线
    -- 闪烁(219 真机实测)。非 widget 模式仍需标脏(自绘条带在这里重画)。
    if not self._vt_imebar_active then
        local avail_h = self.avail_rows_h or (self.rows * self.cell_h)
        self:queueDirty(Geom:new{
            x = self.dimen.x + off,
            y = self.dimen.y + off + self.rows * self.cell_h,
            w = self.cols * self.cell_w,
            h = (avail_h + self.bar_h + off) - self.rows * self.cell_h,
        })
    end
    -- widget 模式：拼音码画在终端光标处(网格内)，增删码要连带刷掉光标行的
    -- 旧 preedit 字形，否则残影。组词时光标在末行，标脏整个末行足够且便宜。
    if self._vt_imebar_active and self.screen and self.vt_lib and self.vt then
        local state = self.vt_lib.vterm_obtain_state(self.vt)
        if state then
            local p = ffi.new("VTermPos")
            self.vt_lib.vterm_state_get_cursorpos(state, p)
            if p.row >= 0 and p.row < self.rows then
                -- preedit 无缝提交: hold 激活时跳过本次清码标脏(见
                -- _vtKeyEventEnd 提交段注释) —— 码保持显示直到回显覆盖它
                local row_y = self.dimen.y + off + p.row * self.cell_h
                if self._vt_pe_hold ~= row_y then
                    self:queueDirty(Geom:new{
                        x = self.dimen.x + off,
                        y = row_y,
                        w = self.cols * self.cell_w,
                        h = self.cell_h,
                    })
                end
            end
        end
    end
end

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

-- 网格整体区域(翻看/手势刷新用)
function VTermView:_gridRegion()
    local off = self._inner_off
    return Geom:new{
        x = self.dimen.x + off,
        y = self.dimen.y + off,
        w = self.cols * self.cell_w,
        h = self.rows * self.cell_h,
    }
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

-- ==================== 渲染与局部刷屏 ====================

function VTermView:setDirtyRegion(start_row, end_row)
    local r1 = math.max(0, start_row)
    local r2 = math.min(self.rows - 1, end_row)
    if r2 < r1 then return end
    local off = self._inner_off
    local refresh_region = Geom:new{
        x = self.dimen.x + off,
        y = self.dimen.y + off + r1 * self.cell_h,
        w = self.cols * self.cell_w,
        h = (r2 - r1 + 1) * self.cell_h,
    }
    -- 关键: 标脏到顶层对话框(UIManager 只消费顶层 widget 的脏区)
    self:queueDirty(refresh_region)
end

-- 光标移动不再脏化新旧两整行(滚动输出时的频闪主因): 只脏新旧两格的窄条。
-- 输出场景 damage 已覆盖所在行, bbox 合并后窄条不放大刷新区; 纯回车/退格
-- 这类无 damage 的移动就只剩两格窄条, e-ink 刷新面积从两行降到两格。
-- 文件局部助手: 定义一次, 每次 movecursor 回调零额外闭包/表分配。
local function dirtyCursorCell(view, ox, oy, cw, ch, r, c)
    if r >= 0 and r < view.rows and c >= 0 and c < view.cols then
        view:queueDirty(Geom:new{
            x = ox + c * cw,
            y = oy + r * ch,
            w = cw, h = ch,
        })
    end
end

function VTermView:cursorMoved(old_row, old_col, row, col)
    local off = self._inner_off
    local ox, oy = self.dimen.x + off, self.dimen.y + off
    local cw, ch = self.cell_w, self.cell_h
    dirtyCursorCell(self, ox, oy, cw, ch, old_row, old_col)
    dirtyCursorCell(self, ox, oy, cw, ch, row, col)
end

-- e-ink 防频闪: 80ms 合并窗口, 把连续的 damage/光标移动/输入条刷新
-- 合并成一次局部刷新(逐字符独立刷新会造成打字顿挫感)。
-- 突发自适应: 窗口期内又来 damage(输出突发, 如滚动日志)则把冲刷再推 100ms,
-- 突发期间约 180ms 一刷; 突发结束后最后一刷立即跟上, 静止打字仍 80ms 跟手。
-- 大范围重绘(清屏/全屏 TUI, ≥60% 网格)升级 "ui" 波形去残影, 小区域仍 "fast"。
local BURST_EXTRA = 0.10

function VTermView:_vtFlush()
    self._vt_refresh_pending = false
    self._vt_extended = false
    self._vt_refresh_fn = nil
    if not self._vt_dirty then return end
    local mode = "fast"
    local gw, gh = self.cols * self.cell_w, self.rows * self.cell_h
    if self.dimen and self.dimen.x and gw > 0 and gh > 0
        and self._vt_dirty.w * self._vt_dirty.h >= 0.6 * gw * gh then
        mode = "ui"
    end
    UIManager:setDirty(self.parent or self, mode, self._vt_dirty)
    self._vt_dirty = nil
end

function VTermView:queueDirty(region)
    -- 回显 damage 到达 = 该行将被本次重绘覆盖 → 解除 preedit 保持
    -- (提交后码与回显字在同一行, 合并成一次无缝刷新)
    if self._vt_pe_hold then
        holdlog(self, string.format("QD hold_y=%s region y=%d h=%d w=%d",
            tostring(self._vt_pe_hold), region.y, region.h, region.w))
    end
    if self._vt_pe_hold and region.y + region.h > self._vt_pe_hold
        and region.y <= self._vt_pe_hold + (self.cell_h or 0) then
        self._vt_pe_hold = nil
        self._vt_pe_snap = nil -- 回显覆盖该行: 码已被汉字替换, 快照作废
        holdlog(self, "HOLD clear-by-damage y=" .. tostring(region.y) .. " h=" .. tostring(region.h) .. " w=" .. tostring(region.w))
    end
    if self._vt_dirty then
        local d = self._vt_dirty
        local x2 = math.max(d.x + d.w, region.x + region.w)
        local y2 = math.max(d.y + d.h, region.y + region.h)
        d.x = math.min(d.x, region.x)
        d.y = math.min(d.y, region.y)
        d.w = x2 - d.x
        d.h = y2 - d.y
    else
        self._vt_dirty = Geom:new{ x = region.x, y = region.y, w = region.w, h = region.h }
    end
    if self._vt_refresh_pending then
        -- 突发中: 每轮合并只延期一次(80→+100ms), 防饥饿(连续输出约 180ms 一刷)
        if not self._vt_extended and self._vt_refresh_fn then
            UIManager:unschedule(self._vt_refresh_fn)
            self._vt_refresh_fn = nil
            local fn = function() self:_vtFlush() end
            self._vt_refresh_fn = fn
            UIManager:scheduleIn(BURST_EXTRA, fn)
        end
        return
    end
    self._vt_refresh_pending = true
    self._vt_extended = false
    local fn = function() self:_vtFlush() end
    self._vt_refresh_fn = fn
    -- 单行小脏区定向提速(2026-11-29 用户反馈打字/候选回显比系统页慢):
    -- 80ms 合并窗口是为多行突发输出防频闪设计的, 打字只脏光标行±窄条,
    -- 等 80ms 纯亏。≤2 行的脏区把窗口降到 20ms——同一按键的行脏区+光标
    -- 窄条(毫秒级先后到达)仍能合并成一刷, 延迟砍掉 3/4; 多行突发仍走
    -- 80ms(+)防频闪。
    local small = self.cell_h and region.h <= 2 * self.cell_h
    UIManager:scheduleIn(small and 0.02 or 0.08, fn)
end

function VTermView:paintTo(bb, x, y)
    -- 记录绝对位置,供 setDirtyRegion 换算屏幕坐标
    self.dimen.x = x
    self.dimen.y = y

    -- 辣条 widget 模式：首次拿到绝对坐标后延迟挂载/注册(不能在 paintTo 里
    -- UIManager:show，改 widget 栈要在绘制之外)。去重靠 _vt_imebar_mount_pending。
    if self._vt_imebar_want and not self._vt_imebar_active then
        self:_vt_scheduleImebarMount()
    end

    local off = self._inner_off
    local gx = x + off
    local gy = y + off
    local gw = self.cols * self.cell_w
    local gh = self.rows * self.cell_h

    -- 无 screen 的 view 什么都不画(2026-11-21 219 白屏防御): 切键盘布局经
    -- InputDialog:reinit 重建 view, 重建瞬间/damage 竞态里可能拿到未挂 screen 的
    -- VTermView(vt=nil)。它若先画白底再 return 会盖住真会话 = 白屏。根治在 main.lua
    -- 的 reinit hook 补挂 vt/screen; 这里是通用底线——检查必须早于白底 paintRect。
    if not self.screen then return end

    -- 纯白背景打底：widget 模式下铺到「条带顶」为止(高度 avail_h + off)，
    -- 条带区(bar_h)完全交给 ImeBar widget。此前铺到条带下沿，vterm 因网格变化
    -- 重绘时白底会盖掉 widget 刚画的候选字(两者 paintTo 顺序不固定) → 概率性
    -- 花屏/闪字(C 排查)。条带顶 = dimen.y+off+avail_h+off = gy+avail_h+off。
    -- 非 widget 模式(自绘条带)仍需铺到条带下沿。
    local avail_h = self.avail_rows_h or gh
    -- 白底范围: widget 模式铺到条带顶(gy+avail_h), 自绘模式连条带一起铺到框架底
    -- (gy+avail_h+bar_h = y+框架高)。avail_h 已含上内边距校正(见 init), 不再加 off。
    local bg_h = (self._vt_imebar_active and avail_h) or (avail_h + (self.bar_h or 0))
    bb:paintRect(gx, gy, gw, bg_h, Blitbuffer.COLOR_WHITE)

    -- preedit 保持解除点: 本次重绘真正开始执行时才解除(回显已标 echo_seen),
    -- 解除与覆盖严格同帧 —— 本次重绘画 cell("你好")同时码让位, 无缝替换。
    -- 解除若放在 queueDirty(回显 damage 到达处), 与正式重绘之间隔着 80ms
    -- 合并窗口, 空窗内任何重绘源(full 刷新/时钟)都会画出"码消失"的回删帧
    -- (探针实锤: hold 生命周期正确而回删仍在)。
    if self._vt_pe_hold and self._vt_pe_echo_seen then
        self._vt_pe_hold = nil
        self._vt_pe_snap = nil
        self._vt_pe_echo_seen = nil
        holdlog(self, "HOLD release-at-paint")
    end

    local screen = self.screen
    local vt_lib = self.vt_lib
    local cell = self._cell_tmp
    local pos = self._pos_tmp
    local cell_w = self.cell_w
    local cell_h = self.cell_h
    local baseline = self.baseline

    for r = 0, self.rows - 1 do
        pos.row = r -- 共享 _pos_tmp: 翻看分支不用它, 实时分支每行必须重设
        -- 翻看历史时优先用 scrollback 的行快照(实时屏仍在 libvterm 里)
        local row_cells = self._vt_sb and self._vt_sb:rowCells(r)
        if row_cells then
            local c = 0
            while c < self.cols do
                local cell_r = row_cells[c]
                local w = tonumber(cell_r.width) or 1
                local codepoint = cell_r.chars[0]
                -- 背景(选区灰度/反色)先画: 空格子(chars[0]=0)也画, 否则
                -- vim VISUAL 选区延伸到行尾空白时高亮"看不出来"
                local bgc = cell_r.bg and self:_cellBgGray(cell_r)
                if not bgc and cell_r.attrs.reverse == 1 then
                    bgc = Blitbuffer.COLOR_BLACK
                end
                if bgc then
                    bb:paintRect(gx + c * cell_w, gy + r * cell_h,
                        (w > 0 and w or 1) * cell_w, cell_h, bgc)
                end
                if w > 0 and codepoint ~= 0 and codepoint ~= 0xFFFFFFFF then
                    local is_cjk = (w == 2)
                    local face = is_cjk and self.face_cjk or self.face_mono
                    local glyph = RenderText:getGlyph(face, codepoint, cell_r.attrs.bold == 1)
                    local px = gx + c * cell_w
                    local py = gy + r * cell_h + baseline
                    local fg = (cell_r.attrs.reverse == 1) and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
                    if glyph and glyph.bb then
                        bb:colorblitFrom(glyph.bb, px + glyph.l, py - glyph.t, 0, 0,
                            glyph.bb:getWidth(), glyph.bb:getHeight(), fg)
                    end
                    c = c + w
                else
                    c = c + 1
                end
            end
        else
            local c = 0
            while c < self.cols do
                pos.col = c
                vt_lib.vterm_screen_get_cell(screen, pos, cell)
                local w = tonumber(cell.width)
                local codepoint = cell.chars[0]

                -- 背景(选区灰度/反色)先画: 空格子也画(同 row_cells 分支)
                local bgc = self:_cellBgGray(cell)
                if not bgc and cell.attrs.reverse == 1 then
                    bgc = Blitbuffer.COLOR_BLACK
                end
                if bgc then
                    bb:paintRect(gx + c * cell_w, gy + r * cell_h,
                        (w > 0 and w or 1) * cell_w, cell_h, bgc)
                end

                if w > 0 and codepoint ~= 0 and codepoint ~= 0xFFFFFFFF then
                    local is_bold = (cell.attrs.bold == 1)
                    local is_cjk = (w == 2)
                    local face = is_cjk and self.face_cjk or self.face_mono
                    local glyph = RenderText:getGlyph(face, codepoint, is_bold)

                    local px = gx + c * cell_w
                    local py = gy + r * cell_h + baseline

                    local fg_color = (cell.attrs.reverse == 1) and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK

                    if glyph and glyph.bb then
                        bb:colorblitFrom(
                            glyph.bb,
                            px + glyph.l,
                            py - glyph.t,
                            0, 0,
                            glyph.bb:getWidth(),
                            glyph.bb:getHeight(),
                            fg_color
                        )
                    end
                    c = c + w
                else
                    c = c + 1
                end
            end
        end
    end

    -- 绘制终端光标(翻看历史时不画: 光标属于实时屏)
    if not (self._vt_sb and self._vt_sb:isScrolling()) then
        local state = vt_lib.vterm_obtain_state(self.vt)
        local cur_pos = ffi.new("VTermPos")
        vt_lib.vterm_state_get_cursorpos(state, cur_pos)
        if cur_pos.row >= 0 and cur_pos.row < self.rows and cur_pos.col >= 0 and cur_pos.col < self.cols then
            local cur_x = gx + cur_pos.col * cell_w
            local cur_y = gy + cur_pos.row * cell_h
            local cursor_drawn = false
            -- 辣条 widget 模式：拼音码 raw 写在 charlist 草稿尾部但不发 PTY，
            -- 终端网格里看不到。把它作为预编辑覆盖画在光标处(输入窗口显拼音)，
            -- 候选字则由锚定 widget 画在下方条带 —— 两者分工与系统拼音一致。
            if self._vt_imebar_active then
                local IME = package.loaded["ui/data/keyboardlayouts/generic_ime"]
                local live = IME and IME._live
                -- 直通字符(大写首字母/未映射符号)在引擎 _literal 里, 不进码桶;
                -- 不拼上则 preedit 缺字符(vterm 打 "Test": T 隐形, 只显 est)
                local lit = (live and not live.v_text and live._literal) or ""
                local code = (live and not live.v_text and live.imebar_code) or nil
                local pe = lit .. (code or "")
                -- preedit 无缝提交: hold 期间码已被 separate 清空, 但屏幕必须
                -- 继续显示提交前的码(bb 任何来源重绘都不闪"回删"), 直到远端
                -- 回显覆盖(hold 解除同帧, 码被"你好"替换)
                if pe == "" and self._vt_pe_hold and self._vt_pe_snap then
                    pe = self._vt_pe_snap
                end
                -- 防失控截尾: preedit 超出半屏宽就不画(宽字符布局残留的超长串
                -- 曾把 invertRect 光标块推出网格 onto 键盘区成灰方块)
                if #pe > 40 then pe = pe:sub(-40) end
                if pe ~= "" then
                    -- pi agent 等 TUI 输入框是 reverse 黑底(网格绘制 2028 行:
                    -- reverse=1 画黑底白字), 拼音码写死黑字压黑底=完全看不见
                    -- (用户报「首字母显示黑色光标, 看不到字母」)。先铺白底再画
                    -- 黑字, 任何宿主背景下 preedit 都清晰; 光标块移到码末尾。
                    local tw = TextWidget:new{ text = pe, face = self.face_mono,
                        fgcolor = Blitbuffer.COLOR_BLACK }
                    local tw_w = tw:getSize().w
                    bb:paintRect(cur_x, cur_y, tw_w, cell_h, Blitbuffer.COLOR_WHITE)
                    tw:paintTo(bb, cur_x, cur_y + baseline - tw:getBaseline())
                    tw:free()
                    bb:invertRect(cur_x + tw_w, cur_y, cell_w, cell_h)
                    cursor_drawn = true
                end
            end
            if not cursor_drawn then bb:invertRect(cur_x, cur_y, cell_w, cell_h) end
        end
    end

    -- 候选字条: 高度严格 = bar_h(字体决定), 紧贴键盘上方(下沿=按钮栏顶, 与
    -- widget 模式 _vtImeBandRect 同一几何)。真机缝隙远大于模拟器, 居中会把字条
    -- 推到半空。仅 IME(zh)布局显示候选文字。
    local band_bottom = self:_vtImeBandBottom()
    local band_top = band_bottom - (self.bar_h or 0)
    if self._vt_bar_visible == false then return end
    if (self.bar_h or 0) <= 0 then return end -- 直通布局: 条带高度已归零
    -- 辣条 widget 本体模式：白底+细线+候选文字全部由 ImeBar widget 在锚定矩形
    -- 里绘制。这里必须整个退出（连白底/细线都不画）—— 否则与 widget 在完全
    -- 相同的矩形上双重绘制，还用 fast(A2) 与 ui 两种波形刷同一区域，是残影
    -- 清不干净的根源。条带白底已由本函数开头的大背景(:1593)铺底，无空洞。
    if self._vt_imebar_active then return end
    bb:paintRect(gx, band_top, gw, band_bottom - band_top, Blitbuffer.COLOR_WHITE)
    bb:paintRect(gx, band_top, gw, 2, Blitbuffer.COLOR_LIGHT_GRAY)
    -- 非 widget 模式(EN/原生回退)：仍画草稿条带。
    -- 条带只显示当前组词草稿: 已提交字词选中即发送、选中即从条带消失,
    -- 不残留干扰后续组词(已提交内容以终端网格回显为准)。
    -- _vt_bar_line 镜像仍维护(行中编辑/退格同步用), 只是不再上屏。
    local draft = self:_vtBarDraftText()
    if draft ~= "" then
        local max_w = gw - 8
        -- ⚠️一律黑字: 本条带刷新走 queueDirty("fast" 波形), 真机 e-ink A2 只刷
        -- 黑白两级 —— 灰字(COLOR_GRAY)在真机上直接消失(辣条 widget 的灰字
        -- 走 "ui" 波形所以正常)。提示语义靠 "[En]" 前缀区分, 不靠灰度。
        local tw = TextWidget:new{ text = draft, face = self.bar_face, fgcolor = Blitbuffer.COLOR_BLACK }
        if tw:getSize().w > max_w then
            draft = RenderText:getSubTextByWidth(draft, self.bar_face, max_w - cell_w, false, false) .. "…"
            tw:free()
            tw = TextWidget:new{ text = draft, face = self.bar_face, fgcolor = Blitbuffer.COLOR_BLACK }
        end
        -- 墨迹在条带内垂直居中: 上方到分割线、下方到键盘的空白相等
        local area_top = band_top + 2
        local area_h = band_bottom - area_top
        local ink_top_y = area_top
            + math.max(0, math.floor((area_h - (self.cjk_ink_h or 0)) / 2))
        local baseline = ink_top_y + (self.cjk_ink_t or 0)
        local ty = baseline - tw:getBaseline()
        if ty < gy then ty = gy end
        tw:paintTo(bb, gx + 4, ty)
        tw:free()
    end
end

return VTermView
