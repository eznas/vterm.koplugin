--[[--
VTerm 对话框附属 UI: 标题栏时钟/电量、关于弹窗、设置(字号/历史行数/标题栏开关)。
]]--
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local _ = require("vterm_i18n")
local VERSION = require("vterm_common").VERSION

local M = {}

function M.install(VTermPlugin)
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

-- 关于弹窗: 名称版本 + 简介 + 刷新提示 + GitHub(无 ⓘ 图标)。
-- 整体用 smallinfofont 小字号, 链接一行放得下(InfoMessage 单一字号, 不做混排)。
function VTermPlugin:showAbout()
    local Font = require("ui/font")
    local T = require("ffi/util").template
    local text = table.concat({
        T(_("%1 %2"), _("VTerm 增强终端"), VERSION),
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

end

return M
