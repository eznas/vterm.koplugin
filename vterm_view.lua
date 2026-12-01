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
local Font = require("ui/font")
local Geom = require("ui/geometry")
local InputText = require("ui/widget/inputtext")
local RenderText = require("ui/rendertext")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local bit = require("bit")
local ffi = require("ffi")
local Screen = require("device").screen
local liveImeCode = require("vterm_common").liveImeCode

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

-- 网格行数统一公式(init / 条带收放 / 键盘收起手术三处共用, 曾各抄一份):
-- 框架高(+extra) - 条带 - 上内边距; 末行与条带/键盘之间不留空行。
-- 返回 rows 是否变化(调用方负责 vterm_set_size + pty winsize 同步)。
function VTermView:_vtRecomputeRows(extra_h)
    local off = self._inner_off or 0
    local bar_h = self.bar_h or 0
    local frame_h = (self.dimen and self.dimen.h) or (self.height + 2 * off)
    self.avail_rows_h = math.max(bar_h, frame_h + (extra_h or 0) - bar_h - off)
    local old_rows = self.rows
    self.rows = math.max(3, math.floor(self.avail_rows_h / self.cell_h))
    return self.rows ~= old_rows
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
    self:_vtRecomputeRows()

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

-- cell 背景色 → e-ink 灰阶 Color8。
-- **2026-11-21 用户定调两步走**: ①背景渲染停用 —— tmux/pi 等应用的灰背景
-- (状态行/面板/高亮/bce 填充)在墨水屏上全是噪音; ②但 vim VISUAL 触摸选区
-- 必须有视觉反馈 —— 本地 vim 选区 = indexed 248(浅灰), 白名单放行。
-- 其余一律不画, 只留白底黑字 + reverse 反白(黑底白字是文字语义不算背景)。
-- 历史教训(留档): ①libvterm 默认 pen bg=RGB 黑, 按亮度渲染会涂黑全屏历史;
-- ②termux 彩色输出行尾 bce 擦除填深色 bg 空白格, 恢复主屏后成洗不掉的
-- 灰块(灰在 fb 里, full 刷新如实重刷); ③VTermScreenCell 无 s 成员, 字符在
-- chars[] uint32 码点数组(空格=32, 空=0), FFI 结构上访问 .s 直接崩溃。
-- 选区灰 168 向白挪 1/3 → 197(用户定调"调浅1/3", 真机目视偏深)是常量,
-- 直接给最终值, 不再逐格换算 256 色板(整屏重绘每格都要过这里)。
local _SELECTION_GRAY
local function selectionGray(cell)
    local bg = cell.bg
    if bg and bit.band(bg.type, 0x01) == 0x01 and bg.indexed.idx == 248 then
        _SELECTION_GRAY = _SELECTION_GRAY or Blitbuffer.Color8(197)
        return _SELECTION_GRAY
    end
    return nil
end

-- 单格绘制(背景→字形): scrollback 快照行与 libvterm 实时格字段布局一致
-- (width/chars[0]/attrs/bg), 两条渲染路径共用一份循环, 不再各抄一遍。
-- 返回该格占的列数(宽字符 2, 其余 1)。
local function drawCell(bb, view, cell, gx, gy, r, c, cell_w, cell_h, baseline)
    local w = tonumber(cell.width) or 1
    local codepoint = cell.chars[0]
    local bgc = selectionGray(cell)
    if not bgc and cell.attrs.reverse == 1 then
        bgc = Blitbuffer.COLOR_BLACK
    end
    if bgc then
        bb:paintRect(gx + c * cell_w, gy + r * cell_h,
            (w > 0 and w or 1) * cell_w, cell_h, bgc)
    end
    if w > 0 and codepoint ~= 0 and codepoint ~= 0xFFFFFFFF then
        local face = (w == 2) and view.face_cjk or view.face_mono
        local glyph = RenderText:getGlyph(face, codepoint, cell.attrs.bold == 1)
        if glyph and glyph.bb then
            local fg = (cell.attrs.reverse == 1) and Blitbuffer.COLOR_WHITE
                or Blitbuffer.COLOR_BLACK
            bb:colorblitFrom(glyph.bb,
                gx + c * cell_w + glyph.l, gy + r * cell_h + baseline - glyph.t,
                0, 0, glyph.bb:getWidth(), glyph.bb:getHeight(), fg)
        end
        return w
    end
    return 1
end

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
    if self._vt_pe_hold and region.y + region.h > self._vt_pe_hold
        and region.y <= self._vt_pe_hold + (self.cell_h or 0) then
        self._vt_pe_hold = nil
        self._vt_pe_snap = nil -- 回显覆盖该行: 码已被汉字替换, 快照作废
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
        -- 突发中: 每轮合并只延期一次(80→+100ms), 防饥饿(连续输出约 180ms 一刷)。
        -- ⚠ _vt_extended 必须在延期时置 true —— 漏置等于每次脏区都重新延期,
        -- 连续输出永远等不到 flush(标志名存实亡的旧补丁)。
        if not self._vt_extended and self._vt_refresh_fn then
            self._vt_extended = true
            UIManager:unschedule(self._vt_refresh_fn)
            UIManager:scheduleIn(BURST_EXTRA, self._vt_refresh_fn)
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
        local c = 0
        while c < self.cols do
            local cell_r
            if row_cells then
                cell_r = row_cells[c]
            else
                pos.col = c
                vt_lib.vterm_screen_get_cell(screen, pos, cell)
                cell_r = cell
            end
            c = c + drawCell(bb, self, cell_r, gx, gy, r, c, cell_w, cell_h, baseline)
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
                -- 直通字符(大写首字母/未映射符号)在引擎 _literal 里, 不进码桶;
                -- 不拼上则 preedit 缺字符(vterm 打 "Test": T 隐形, 只显 est)
                local lit, code = liveImeCode()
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
    if self._vt_bar_visible == false or (self.bar_h or 0) <= 0 then return end
    -- 辣条 widget 本体模式：白底+细线+候选文字全部由 ImeBar widget 在锚定矩形
    -- 里绘制。这里必须整个退出（连白底/细线都不画）—— 否则与 widget 在完全
    -- 相同的矩形上双重绘制，还用 fast(A2) 与 ui 两种波形刷同一区域，是残影
    -- 清不干净的根源。条带白底已由本函数开头的大背景铺底，无空洞。
    if self._vt_imebar_active then return end
    local band_bottom = self:_vtImeBandBottom()
    local band_top = band_bottom - self.bar_h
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

-- 输入 / IME 条带 / 手势三块按职责拆到独立模块, 把方法挂回本类
require("vterm_ime").install(VTermView)
require("vterm_input").install(VTermView)
require("vterm_gesture").install(VTermView)

return VTermView
