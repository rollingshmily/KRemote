-- 全局 KOReader 界面遥控导航引擎（v0.5.0 · 自适应 Tab 浅色高亮不挡图标 + 退出防重绘已释放控件 + 模态确认框 Back 必关）
--
-- 设计哲学（不硬编码任何第三方插件名、私有字段名或私有翻页函数）：
--   1. 纯 KOReader 公共底座采集：
--      * 严格沿 KOReader 事件传播树 ipairs(node) 扫描（与手指触控 WidgetContainer:propagateEvent 100% 同源），
--        自动排除从未挂载的幽灵字段；
--      * 按 UIManager:_repaint 规则自顶向下扫描至首个 covers_fullscreen 窗口，自动透采上层内容框外暴露的边缘导航热区；
--      * 框架级过滤非交互控件（被动 TextBoxWidget.TapImage、滚动条、背景 TapClose/TapOutside 护罩、整条隐形热区、父容器壳）。
--   2. 纯几何三层信息架构（一级主导航栏 / 正文内容区 / 次级工具栏）：
--      * 自动识别底部均布主导航栏（3~7 等宽项）与顶部紧密等宽分段 Tab 栏（3~6 项），初次唤醒默认落在一级导航当前激活 Tab；
--      * 翻页/滚屏后挂载单次 post-paint 钩子，同帧把圆环稳稳落在正文新页第 1 项，绝不跳回顶栏或底栏；
--      * 严格逐级返回：支持 onBack 的子页先退上一页 -> 顶层正文区先退回一级主导航栏防误退 -> 导航栏再按 Back 才关闭本层。
--   3. 纯原生全手势交互：
--      * 点击发原生 Gesture("tap")，长按发原生 Gesture("hold"+"hold_release")；
--      * 内容边缘自动驱动标准 ScrollableContainer / 分页器 / 原生 Gesture("swipe", west|east|north|south)；
--      * KOReader 核心顶部菜单 TouchMenu 走内置 FocusManager.FORCED_FOCUS 细下划线，零 Device 篡改、零底层重绘。

local Event = require("ui/event")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")

local ok_log, logger = pcall(require, "logger")
if not ok_log then logger = nil end

local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
if not ok_bb then Blitbuffer = nil end

local ok_fm, FocusManager = pcall(require, "ui/widget/focusmanager")
if not ok_fm then FocusManager = nil end

local ok_time, time_mod = pcall(require, "ui/time")
if not ok_time then time_mod = nil end

local Theme = require("kremote_lib/ui_theme")

local M = {}

local enabled = true
local show_target_numbers = false

-- KOReader 内置 FocusManager 标志（无需篡改 Device:hasDPad 即可驱动 TouchMenu 原生细下划线）
local FORCED_FOCUS = (FocusManager and FocusManager.FORCED_FOCUS) or 4
local NOT_FOCUS = (FocusManager and FocusManager.NOT_FOCUS) or 2

-- 弱表记录 TouchMenu 实例是否已通过方向键点亮原生焦点
local tm_focused_hosts = setmetatable({}, { __mode = "k" })
-- 弱表记录 TouchMenu 顶栏停驻在纯动作图标（如返回书架 filemanager）上的高亮控件，按 OK 才触发动作
local tm_parked_tab_hosts = setmetatable({}, { __mode = "k" })

-- 极细透明小圆环指针状态
local ptr = {
    host = nil,            -- 当前顶层窗口引用
    target = nil,          -- 当前指向的目标描述
    ring_rect = nil,       -- 上一次绘制圆环的屏幕包围盒（用于精准擦除）
    dirty_all = false,     -- 上一次绘制是否落在半覆屏窗口下层暴露区（需全栈合成）
    preferred_x = nil,     -- 上下换行时记忆的列中心 X 坐标
    pending_refocus = nil, -- 翻页/滚屏/切 Tab 后的 post-paint 同帧定焦任务
    last_nav_x = nil,      -- 上次通过 OK/方向键点击一级主导航栏时的中心 X
    last_nav_pos = nil,    -- 上次激活的一级导航栏位置（"bottom" / "top"）
    nav_mode = nil,        -- 显式层级锁："bar"（锁死在 Tab 导航栏，左右永远连切 Tab 绝不自动上屏）/ "content"（已由上下键显式上屏）
    nav_pos = nil,         -- 当 nav_mode == "bar" 时锁定的导航栏位置（"bottom" / "top"）
    idle_fn = nil,         -- 15 秒无操作自动隐藏定时器
}

-- 弱表记录已挂圆环绘制钩子的顶层窗口 -> 包装函数
local hooked_paint_hosts = setmetatable({}, { __mode = "k" })

local IDLE_HIDE_SEC = 15

-- 前向声明（供 post-paint 钩子与透采规则调用）
local collectTargets
local pickInitialTargetIndex
local resolveBottomBarMeta
local isInstantSwitchBottomAction
local ensurePaintHook

local function getNow()
    if time_mod and type(time_mod.now) == "function" then
        local ok, t = pcall(time_mod.now)
        if ok and t then
            return t
        end
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- 开关与基础判定
-- ---------------------------------------------------------------------------
function M.setEnabled(val)
    enabled = (val ~= false)
    if not enabled then
        M.clearPointer()
    end
end

function M.setShowTargetNumbers(value)
    if show_target_numbers == (value == true) then return end
    M.clearPointer()
    show_target_numbers = value == true
end

function M.isEnabled()
    return enabled == true
end

function M.isReaderTop(top)
    if not top then
        return false
    end
    local ReaderUI = package.loaded["apps/reader/readerui"]
    return ReaderUI ~= nil and top == ReaderUI.instance
end

local function isMainHostWidget(w)
    if not w then
        return false
    end
    if M.isReaderTop(w) then
        return true
    end
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    return FileManager ~= nil and w == FileManager.instance
end

function M.shouldIntercept(top)
    if not enabled or not top then
        return false
    end
    if M.isReaderTop(top) then
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- 窗口栈与 KOReader 核心 TouchMenu 识别
-- ---------------------------------------------------------------------------
local function isWidgetInStack(target)
    if not target then
        return false
    end
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        if stack[i] and stack[i].widget == target then
            return true
        end
    end
    return false
end

local function getTopNonToast()
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and not w.toast then
            return w
        end
    end
    return nil
end

local function extractTouchMenu(w)
    if type(w) ~= "table" then
        return nil
    end
    if type(w.closeMenu) == "function" and type(w.backToUpperMenu) == "function" then
        return w
    end
    local child = w[1]
    if type(child) == "table" and type(child.closeMenu) == "function" and type(child.backToUpperMenu) == "function" then
        return child
    end
    return nil
end

local function clearParkedTouchMenuTab(top, tm)
    if not top or not tm_parked_tab_hosts[top] then
        return
    end
    local prev_icon = tm_parked_tab_hosts[top]
    tm_parked_tab_hosts[top] = nil
    local dirty_rect = (tm and tm.bar and tm.bar.dimen) or (type(prev_icon) == "table" and prev_icon.dimen) or nil
    if isWidgetInStack(top) then
        UIManager:setDirty((tm and tm.show_parent) or top, "ui", dirty_rect)
    end
end

local function closeTouchMenuSafely(container, tm)
    clearParkedTouchMenuTab(container, tm)
    M.clearPointer()
    if tm then
        tm_focused_hosts[tm] = nil
        if type(tm.closeMenu) == "function" then
            pcall(tm.closeMenu, tm)
        end
    end
    if container and isWidgetInStack(container) then
        pcall(UIManager.close, UIManager, container)
    end
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local rui = ReaderUI and ReaderUI.instance
    if rui and type(rui.handleEvent) == "function" then
        pcall(rui.handleEvent, rui, Event:new("CloseConfigMenu"))
    end
    UIManager:setDirty(nil, "ui")
end

-- ---------------------------------------------------------------------------
-- 模式 A：KOReader 核心顶部菜单（TouchMenu）严格两层原生 FORCED_FOCUS 导航
--   * 第 1 层（顶部一级图标栏：刚呼出未按 ↓ 或 sel_y == 1）：
--     - ← / →：100% 切换一级菜单图标（通过 bar.icon_widgets[k].callback 同步顶部高亮框 + 列表预览），
--       且焦点稳稳留在顶栏 (nx, 1)，绝不强行拽进子菜单、绝不被子菜单翻页抢走！
--     - ↓（或顶栏已聚焦时 OK）：明确进入下方子菜单列表第 1 项 (y = 2)；
--     - Back：深层子菜单栈退上一级，否则关闭菜单。
--   * 第 2 层（子菜单列表区：按 ↓ 进入后，is_focused and sel_y >= 2）：
--     - ↑ / ↓：列表上下移动（第 1 页第 1 项按 ↑ 退回顶栏；多页列表首尾自动翻页）；
--     - ← / →：仅在子菜单内翻页或深层子菜单第 1 页退上一级（绝不越层乱切一级菜单）；
--     - Back：深层子菜单退上一级；一级子菜单先退回顶栏一级图标，再按 Back 关闭菜单。
-- ---------------------------------------------------------------------------
local function findTouchMenuRowCol(tm, row_idx)
    if type(tm.layout) ~= "table" then
        return nil
    end
    local row = tm.layout[row_idx]
    if type(row) ~= "table" then
        return nil
    end
    local pref_col = tonumber(tm.cur_tab) or (tm.selected and tonumber(tm.selected.x)) or 1
    if row[pref_col] then
        return pref_col
    end
    for x, item in pairs(row) do
        if type(x) == "number" and item then
            return x
        end
    end
    return nil
end

-- 强制清除 TouchMenu 顶栏所有 IconButton 的反黑状态（image.invert = false），
-- 彻底根治 KOReader IconButton:onFocus() 反色在切 Tab 后残留下实心黑块的问题！
-- 顶栏本身已有原生开口选中方框指示当前一级菜单，绝不需要反黑糊图标。
local function clearTouchMenuIconFocus(tm)
    local icons = (tm.bar and type(tm.bar.icon_widgets) == "table" and tm.bar.icon_widgets)
        or (type(tm.layout) == "table" and type(tm.layout[1]) == "table" and tm.layout[1])
    if type(icons) ~= "table" then
        return
    end
    local dirty_any = false
    for _, icon_w in ipairs(icons) do
        if type(icon_w) == "table" then
            if type(icon_w.image) == "table" and icon_w.image.invert then
                icon_w.image.invert = false
                dirty_any = true
            end
            if type(icon_w.onUnfocus) == "function" then
                pcall(icon_w.onUnfocus, icon_w)
            end
        end
    end
    if dirty_any and tm.bar and tm.bar.dimen then
        UIManager:setDirty(tm.show_parent or tm, "ui", tm.bar.dimen)
    end
end

local function unfocusTouchMenuSubItem(tm)
    local sel = tm.selected
    if type(sel) == "table" and (tonumber(sel.y) or 1) >= 2
            and type(tm.layout) == "table" and type(tm.layout[sel.y]) == "table" then
        local item = tm.layout[sel.y][sel.x]
        if type(item) == "table" then
            if type(item.handleEvent) == "function" then
                pcall(item.handleEvent, item, Event:new("Unfocus"))
            elseif type(item.onUnfocus) == "function" then
                pcall(item.onUnfocus, item)
            end
            local reg = (type(item.getFocusIndicatorRegion) == "function" and item:getFocusIndicatorRegion())
                or item.dimen
            if reg then
                UIManager:setDirty(tm.show_parent or tm, "ui", reg)
            end
        end
    end
end

local function focusTouchMenuCell(tm, x, y)
    if type(tm.moveFocusTo) ~= "function" then
        return false
    end
    clearTouchMenuIconFocus(tm)
    local ok, moved = pcall(tm.moveFocusTo, tm, x, y, FORCED_FOCUS)
    if ok and moved then
        tm_focused_hosts[tm] = true
        return true
    end
    return false
end

local function focusTouchMenuTabBar(tm, tab_x)
    local x = tonumber(tab_x) or tonumber(tm.cur_tab) or (tm.selected and tonumber(tm.selected.x)) or 1
    local n_icons = (type(tm.layout) == "table" and type(tm.layout[1]) == "table") and #tm.layout[1] or 0
    if n_icons > 0 then
        x = math.max(1, math.min(n_icons, x))
    end
    unfocusTouchMenuSubItem(tm)
    clearTouchMenuIconFocus(tm)
    -- 仅逻辑定位于顶栏 (x, 1)，使用 NOT_FOCUS 绝不触发 IconButton:onFocus() 反黑！
    if type(tm.moveFocusTo) == "function" then
        pcall(tm.moveFocusTo, tm, x, 1, NOT_FOCUS)
    end
    tm.selected = { x = x, y = 1 }
    tm_focused_hosts[tm] = true
    if tm.bar and tm.bar.dimen then
        UIManager:setDirty(tm.show_parent or tm, "ui", tm.bar.dimen)
    end
    return true
end

local function focusTouchMenuFirstItem(tm, prefer_last)
    if type(tm.layout) ~= "table" or #tm.layout < 2 then
        return focusTouchMenuTabBar(tm)
    end
    local target_y = prefer_last and #tm.layout or 2
    local col = findTouchMenuRowCol(tm, target_y)
    if col then
        return focusTouchMenuCell(tm, col, target_y)
    end
    return false
end

local function scheduleTouchMenuRefocus(top, tm, prefer_last)
    local function apply()
        if not enabled or not isWidgetInStack(top) then
            return
        end
        focusTouchMenuFirstItem(tm, prefer_last)
    end
    if type(UIManager.nextTick) == "function" then
        UIManager:nextTick(apply)
    else
        apply()
    end
end

-- 判断 TouchMenu 顶栏第 idx 项是否为“无子菜单面板、点击即执行外部动作/关闭菜单”的纯动作图标
-- （典型如 ReaderMenu 顶栏的 filemanager 返回文件浏览器图标：#tab == 0 且带 callback 直接关闭当前书籍）。
-- 左右切 Tab 路过此类图标时仅高亮停驻而不自动触发 callback，避免误退出书籍或阻断前往最右侧三道杠主菜单。
local function isActionOnlyTouchMenuTab(tm, idx)
    local tabs = tm and tm.tab_item_table
    local tab = type(tabs) == "table" and tabs[idx] or nil
    if type(tab) ~= "table" or type(tab.callback) ~= "function" then
        return false
    end
    if #tab > 0 or tab.panel ~= nil or tab._sui_qs_panel then
        return false
    end
    if type(tab.sub_item_table) == "table" or type(tab.sub_item_table_func) == "function" then
        return false
    end
    return true
end

local function parkTouchMenuActionTab(top, tm, nx)
    focusTouchMenuTabBar(tm, nx)
    local icons = (tm.bar and type(tm.bar.icon_widgets) == "table" and tm.bar.icon_widgets)
        or (type(tm.layout) == "table" and type(tm.layout[1]) == "table" and tm.layout[1])
    local icon = type(icons) == "table" and icons[nx] or nil
    if top and type(icon) == "table" then
        ensurePaintHook(top)
        tm_parked_tab_hosts[top] = icon
        local dirty_rect = (tm.bar and tm.bar.dimen) or icon.dimen
        UIManager:setDirty(tm.show_parent or top, "ui", dirty_rect)
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    else
        tm_parked_tab_hosts[top] = nil
    end
    return true
end

-- Activate once, keep keyboard focus on the new icon and refresh the menu
-- body in the same frame. A shorter tab also exposes some of the window below.
local function activateTouchMenuTab(top, tm, nx)
    clearParkedTouchMenuTab(top, tm)
    local old = tm.dimen and Geom:new{ x=tm.dimen.x, y=tm.dimen.y, w=tm.dimen.w, h=tm.dimen.h }
    unfocusTouchMenuSubItem(tm)
    local icon = tm.bar and tm.bar.icon_widgets and tm.bar.icon_widgets[nx]
    local ok, err
    if icon and type(icon.callback) == "function" then
        ok, err = pcall(icon.callback)
    elseif type(tm.switchMenuTab) == "function" then
        ok, err = pcall(tm.switchMenuTab, tm, nx)
    end
    if not ok then
        if logger and logger.warn then logger.warn("KRemote: menu tab switch failed", nx, err) end
        return false
    end
    if getTopNonToast() ~= top then
        tm_focused_hosts[tm] = nil
        return true
    end
    focusTouchMenuTabBar(tm, nx)
    local rect = tm.dimen
    local shrunk = old and rect and old.h > rect.h
    if shrunk then rect = old end
    UIManager:setDirty(shrunk and "all" or top, "ui", rect)
    -- Match the touch path's completed frame before processing the next key.
    if UIManager.forceRePaint then UIManager:forceRePaint() end
    return true
end

local function handleTouchMenuKey(top, tm, btn, gesture)
    if ptr.host then
        M.clearPointer()
    end
    clearTouchMenuIconFocus(tm)

    local is_focused = tm_focused_hosts[tm] == true
    local cur_tab = tonumber(tm.cur_tab) or 1
    local sel = tm.selected or { x = cur_tab, y = 1 }
    local sel_x = tonumber(sel.x) or cur_tab
    local sel_y = tonumber(sel.y) or 1
    local row_cnt = type(tm.layout) == "table" and #tm.layout or 0
    local in_submenu_list = is_focused and (sel_y >= 2)
    local stack_depth = type(tm.item_table_stack) == "table" and #tm.item_table_stack or 0

    -- 逐级 Back：深层子菜单退上一级 -> 一级子菜单先退回顶栏一级图标 -> 顶栏再按 Back 关闭菜单
    if btn == "back" then
        if stack_depth > 0 and type(tm.backToUpperMenu) == "function" then
            pcall(tm.backToUpperMenu, tm, true)
            scheduleTouchMenuRefocus(top, tm, false)
            return true
        end
        if in_submenu_list then
            clearParkedTouchMenuTab(top, tm)
            return focusTouchMenuTabBar(tm, tonumber(tm.cur_tab) or sel_x)
        end
        clearParkedTouchMenuTab(top, tm)
        tm_focused_hosts[tm] = nil
        return false
    end

    if btn == "ok" then
        if gesture == "long" then
            if not in_submenu_list then
                return false
            end
            local item = tm.layout and tm.layout[sel_y] and tm.layout[sel_y][sel_x]
            if item then
                if type(item.onHoldSelect) == "function" then
                    pcall(item.onHoldSelect, item)
                elseif type(tm.onHold) == "function" then
                    pcall(tm.onHold, tm)
                elseif type(tm.sendHoldEventToFocusedWidget) == "function" then
                    pcall(tm.sendHoldEventToFocusedWidget, tm)
                end
            end
            return true
        end

        -- 刚呼出菜单尚未做任何方向键操作，再按 OK 直接一键收起菜单
        if not is_focused then
            closeTouchMenuSafely(top, tm)
            return true
        end

        -- 焦点停在顶栏一级图标（y == 1）：按 OK 进入当前一级菜单的子菜单第 1 项
        if sel_y == 1 then
            if sel_x ~= cur_tab then
                activateTouchMenuTab(top, tm, sel_x)
                if isWidgetInStack(top) then
                    scheduleTouchMenuRefocus(top, tm, false)
                else
                    tm_focused_hosts[tm] = nil
                end
                return true
            end
            if row_cnt >= 2 then
                return focusTouchMenuFirstItem(tm, false)
            end
            return true
        end

        local item = tm.layout and tm.layout[sel_y] and tm.layout[sel_y][sel_x]
        if item then
            local prev_stack_depth = stack_depth
            local prev_item_table = tm.item_table
            if type(item.onTapSelect) == "function" then
                pcall(item.onTapSelect, item)
            elseif type(tm.onPress) == "function" then
                pcall(tm.onPress, tm)
            elseif type(tm.onMenuSelect) == "function" and item.item then
                pcall(tm.onMenuSelect, tm, item.item, false)
            elseif type(tm.sendTapEventToFocusedWidget) == "function" then
                pcall(tm.sendTapEventToFocusedWidget, tm)
            end
            if isWidgetInStack(top) then
                local cur_depth = type(tm.item_table_stack) == "table" and #tm.item_table_stack or 0
                if cur_depth ~= prev_stack_depth or tm.item_table ~= prev_item_table then
                    scheduleTouchMenuRefocus(top, tm, false)
                else
                    local keep_y = math.min(sel_y, type(tm.layout) == "table" and #tm.layout or sel_y)
                    local col = findTouchMenuRowCol(tm, keep_y)
                    if col then
                        if type(UIManager.nextTick) == "function" then
                            UIManager:nextTick(function()
                                if enabled and isWidgetInStack(top) then
                                    focusTouchMenuCell(tm, col, keep_y)
                                end
                            end)
                        else
                            focusTouchMenuCell(tm, col, keep_y)
                        end
                    end
                end
            else
                tm_focused_hosts[tm] = nil
            end
            return true
        end
        closeTouchMenuSafely(top, tm)
        return true
    end

    if btn == "down" then
        -- 从顶栏（含刚呼出未聚焦或停驻在动作图标上）按 ↓：明确进入下方当前可见子菜单第 1 项
        if not in_submenu_list then
            clearParkedTouchMenuTab(top, tm)
            return focusTouchMenuFirstItem(tm, false)
        end
        if sel_y < row_cnt then
            local col = findTouchMenuRowCol(tm, sel_y + 1)
            if col then
                return focusTouchMenuCell(tm, col, sel_y + 1)
            end
        end
        local cur_p = tonumber(tm.page) or 1
        local total_p = tonumber(tm.page_num) or 1
        if total_p > 1 and cur_p < total_p and type(tm.onNextPage) == "function" then
            pcall(tm.onNextPage, tm)
            scheduleTouchMenuRefocus(top, tm, false)
            return true
        end
        return focusTouchMenuFirstItem(tm, false)
    end

    if btn == "up" then
        -- 刚呼出未聚焦或已在顶栏：聚焦并稳留在顶部一级图标栏（绝不反直觉跳去底部）
        if not in_submenu_list then
            if is_focused and sel_y == 1 and sel_x ~= cur_tab and isActionOnlyTouchMenuTab(tm, sel_x) then
                return parkTouchMenuActionTab(top, tm, sel_x)
            end
            clearParkedTouchMenuTab(top, tm)
            return focusTouchMenuTabBar(tm, cur_tab)
        end
        if sel_y > 2 then
            local col = findTouchMenuRowCol(tm, sel_y - 1)
            if col then
                return focusTouchMenuCell(tm, col, sel_y - 1)
            end
        elseif sel_y == 2 then
            local cur_p = tonumber(tm.page) or 1
            local total_p = tonumber(tm.page_num) or 1
            if total_p > 1 and cur_p > 1 and type(tm.onPrevPage) == "function" then
                pcall(tm.onPrevPage, tm)
                scheduleTouchMenuRefocus(top, tm, true)
                return true
            end
            -- 子菜单第 1 页第 1 项按 ↑：丝滑退回顶部一级菜单图标栏
            return focusTouchMenuTabBar(tm, cur_tab)
        end
        return true
    end

    if btn == "left" or btn == "right" then
        local dx = (btn == "right") and 1 or -1
        local tab_cnt = type(tm.tab_item_table) == "table" and #tm.tab_item_table or 0
        local icon_cnt = (type(tm.layout) == "table" and type(tm.layout[1]) == "table") and #tm.layout[1] or 0
        local n_tabs = math.max(tab_cnt, icon_cnt)

        -- 第 1 层（尚未按 ↓ 进入子菜单，或焦点停在顶栏 y == 1）：
        -- 横向 100% 切换顶部一级菜单（快捷 / 书架 / 设置 / 搜索 / 工具 / 帮助），且稳稳停留在顶栏 (nx, 1)！
        if not in_submenu_list then
            if n_tabs > 1 then
                local cur_x = (is_focused and sel_y == 1) and sel_x or cur_tab
                local nx = ((cur_x - 1 + dx + n_tabs) % n_tabs) + 1
                if nx <= tab_cnt then
                    if isActionOnlyTouchMenuTab(tm, nx) then
                        parkTouchMenuActionTab(top, tm, nx)
                    else
                        clearParkedTouchMenuTab(top, tm)
                        activateTouchMenuTab(top, tm, nx)
                    end
                else
                    clearParkedTouchMenuTab(top, tm)
                    focusTouchMenuTabBar(tm, nx)
                end
                return true
            end
            clearParkedTouchMenuTab(top, tm)
            return focusTouchMenuTabBar(tm, cur_tab)
        end

        -- 第 2 层（用户已按 ↓ 进入子菜单列表）：
        -- 横向严格只在子菜单内翻页或深层退上级，绝不越层乱切顶栏一级菜单！
        local cur_p = tonumber(tm.page) or 1
        local total_p = tonumber(tm.page_num) or 1
        if total_p > 1 then
            if dx > 0 and cur_p < total_p and type(tm.onNextPage) == "function" then
                pcall(tm.onNextPage, tm)
                scheduleTouchMenuRefocus(top, tm, false)
                return true
            elseif dx < 0 and cur_p > 1 and type(tm.onPrevPage) == "function" then
                pcall(tm.onPrevPage, tm)
                scheduleTouchMenuRefocus(top, tm, false)
                return true
            end
        end

        if dx < 0 and stack_depth > 0 and type(tm.backToUpperMenu) == "function" then
            pcall(tm.backToUpperMenu, tm, true)
            scheduleTouchMenuRefocus(top, tm, false)
            return true
        end

        -- 已在子菜单边界（无更多页可翻）：留在当前项，不越层乱跳顶栏
        return true
    end

    return false
end

-- ---------------------------------------------------------------------------
-- 模式 B：极细透明小圆环绘制 + "ui" 16 级灰度微刷 + 同帧 post-paint 定焦
-- ---------------------------------------------------------------------------
local function getRingRadius()
    return math.max(5, math.floor(Theme.dp(5.5) + 0.5))
end

-- 计算 Tab 栏浅色高亮矩形（100% 自适应任意插件的 target.dimen 格子大小，不挡图标也不碰相邻 Tab）
local function computeTabHighlightRect(d)
    local pad_x = (d.w >= d.h * 2.1) and math.min(math.floor(d.w * 0.12), Theme.dp(12))
        or math.max(2, math.floor(d.w * 0.04))
    local pad_y = (d.h >= Theme.dp(34)) and math.max(4, math.floor(d.h * 0.10))
        or math.max(2, math.floor(d.h * 0.06))
    local hx = math.floor(d.x + pad_x)
    local hy = math.floor(d.y + pad_y)
    local hw = math.max(8, math.floor(d.w - pad_x * 2))
    local hh = math.max(8, math.floor(d.h - pad_y * 2))
    return hx, hy, hw, hh
end

local function makeDirtyBox(px, py)
    local r = getRingRadius()
    local pad = r + math.max(4, math.floor(Theme.dp(2.5) + 0.5))
    local sw = Theme.screenWidth()
    local sh = Theme.screenHeight()
    local x0 = math.max(0, math.floor(px - pad))
    local y0 = math.max(0, math.floor(py - pad))
    local x1 = math.min(sw, math.ceil(px + pad))
    local y1 = math.min(sh, math.ceil(py + pad))
    return Geom:new{
        x = x0,
        y = y0,
        w = math.max(1, x1 - x0),
        h = math.max(1, y1 - y0),
    }
end

local function makeTargetDirtyBox(target)
    if show_target_numbers then
        return Geom:new{ x = 0, y = 0, w = Theme.screenWidth(), h = Theme.screenHeight() }
    end
    if target and target.is_primary_nav_item and target.dimen then
        local hx, hy, hw, hh = computeTabHighlightRect(target.dimen)
        local sw = Theme.screenWidth()
        local sh = Theme.screenHeight()
        local x0 = math.max(0, hx - 3)
        local y0 = math.max(0, hy - 3)
        local x1 = math.min(sw, hx + hw + 3)
        local y1 = math.min(sh, hy + hh + 3)
        return Geom:new{
            x = x0,
            y = y0,
            w = math.max(1, x1 - x0),
            h = math.max(1, y1 - y0),
        }
    end
    return makeDirtyBox(target.px, target.py)
end

-- Tab 栏透明浅色高亮（C 加速 darkenRect 透明叠加 14% 极浅灰 + 1px 浅灰细边）：
-- 保留下方图标和文字的轮廓。
local function paintTabHighlight(bb, d)
    if not bb or not d then
        return
    end
    local hx, hy, hw, hh = computeTabHighlightRect(d)
    if type(bb.darkenRect) == "function" then
        bb:darkenRect(hx, hy, hw, hh, 0.14)
    elseif type(bb.multiplyRectRGB) == "function" and Blitbuffer and Blitbuffer.ColorRGB24 then
        bb:multiplyRectRGB(hx, hy, hw, hh, Blitbuffer.ColorRGB24(0xDD, 0xDD, 0xDD))
    end
    local edge_col = (Blitbuffer and Blitbuffer.Color8 and Blitbuffer.Color8(0x98))
        or (Blitbuffer and Blitbuffer.COLOR_GRAY)
        or Theme.color.faint
    if type(bb.paintBorder) == "function" then
        bb:paintBorder(hx, hy, hw, hh, 1, edge_col, 0)
    end
end

-- 极细镂空透明双层小圆环（外径 ~24px：1~2px 白外轮廓 + 2px 炭灰环，环心完全透明）
local function paintRingPointer(bb, px, py)
    if not bb then
        return
    end
    local cx = math.floor(px)
    local cy = math.floor(py)
    local r = getRingRadius()
    local ring_w = math.max(2, math.floor(Theme.dp(1.1) + 0.5))
    local halo_w = math.max(1, math.floor(Theme.dp(0.8) + 0.5))
    local ink, white = Theme.color.ink, Theme.color.paper

    if type(bb.paintCircle) == "function" then
        bb:paintCircle(cx, cy, r + halo_w, white, halo_w)
        bb:paintCircle(cx, cy, r, ink, ring_w)
    elseif type(bb.paintBorder) == "function" then
        local d = r * 2
        bb:paintBorder(cx - r - halo_w, cy - r - halo_w, d + halo_w * 2, d + halo_w * 2, halo_w, white, r + halo_w)
        bb:paintBorder(cx - r, cy - r, d, d, ring_w, ink, r)
    end
end

local function paintPointerVisual(bb, target)
    if not bb or not target then
        return
    end
    if target.is_primary_nav_item and target.dimen then
        paintTabHighlight(bb, target.dimen)
    else
        paintRingPointer(bb, target.px, target.py)
    end
end

local function paintTargetNumbers(bb, host)
    local TextWidget = require("ui/widget/textwidget")
    local color, pad = Theme.color, Theme.dp(3)
    local sw, sh = Theme.screenWidth(), Theme.screenHeight()
    for number, item in ipairs(collectTargets(host)) do
        local d = item.dimen
        bb:paintBorder(d.x, d.y, d.w, d.h, 1, color.muted)
        local label = TextWidget:new{ text = tostring(number), face = Theme.face(12), fgcolor = color.ink }
        local size = label:getSize()
        local w, h = math.max(size.h, size.w + 2 * pad), size.h
        local x = math.max(0, math.floor(math.min(d.x + 1, sw - w)))
        local y = math.max(0, math.floor(math.min(d.y + 1, sh - h)))
        local radius = math.min(pad, math.floor(h / 2))
        bb:paintRoundedRect(x, y, w, h, color.focus, radius)
        bb:paintBorder(x, y, w, h, 1, color.ink_soft, radius)
        label:paintTo(bb, x + math.floor((w - size.w) / 2), y)
        label:free()
    end
end

local function requestRingDirty(host, rect, use_all)
    if not rect then
        return
    end
    -- 使用 "ui" 16 级灰度局部刷（彻底避免 1-bit "fast" 在书籍封面上刷出方块底纹）
    UIManager:setDirty((use_all or show_target_numbers) and "all" or host, "ui", rect)
end

local function cancelIdleTimer()
    if ptr.idle_fn then
        if type(UIManager.unschedule) == "function" then
            pcall(UIManager.unschedule, UIManager, ptr.idle_fn)
        end
        ptr.idle_fn = nil
    end
end

local function resetIdleTimer()
    cancelIdleTimer()
    if ptr.nav_mode == "bar" then return end
    if type(UIManager.scheduleIn) ~= "function" then
        return
    end
    local fn
    fn = function()
        if ptr.idle_fn ~= fn then
            return
        end
        ptr.idle_fn = nil
        M.clearPointer()
    end
    ptr.idle_fn = fn
    UIManager:scheduleIn(IDLE_HIDE_SEC, fn)
end

function M.clearPointer(skip_dirty, keep_nav_mode)
    cancelIdleTimer()
    local prev_host = ptr.host
    local prev_rect = ptr.ring_rect
    local prev_all = ptr.dirty_all
    ptr.host = nil
    ptr.target = nil
    ptr.ring_rect = nil
    ptr.dirty_all = false
    ptr.preferred_x = nil
    ptr.pending_refocus = nil
    if not keep_nav_mode then
        ptr.nav_mode = nil
        ptr.nav_pos = nil
    end
    if (not skip_dirty or show_target_numbers) and prev_host and prev_rect and isWidgetInStack(prev_host) then
        requestRingDirty(prev_host, prev_rect, prev_all)
    end
end

M.clearSpatialFocus = M.clearPointer

-- 计算小圆环的自然停靠点：
--   * 大横卡（左封面 + 右文字型）：停靠在左侧封面中心附近，醒目不挡书名
--   * 细长单行条目：停靠在左侧前导留白处，不挡标题
--   * 封面卡片 / 图标 / 按钮 / 导航标签：停靠在正中心
local function computeRingAnchor(d, is_wide_row)
    local cx = d.x + d.w / 2
    local cy = d.y + d.h / 2
    if is_wide_row or (d.w >= d.h * 3.0 and d.w >= Theme.dp(180)) then
        if d.h >= Theme.dp(80) then
            local px = math.min(d.x + d.w - Theme.dp(16), d.x + math.min(d.h * 0.34, Theme.dp(38)))
            return px, cy
        end
        local px = math.min(d.x + d.w - Theme.dp(14), d.x + Theme.dp(14))
        return px, cy
    end
    if d.w >= d.h * 2.1 and d.h >= Theme.dp(80) and d.w >= Theme.dp(240) then
        local px = math.min(d.x + d.w - Theme.dp(16), d.x + math.min(d.h * 0.34, Theme.dp(40)))
        return px, cy
    end
    return cx, cy
end

local function isPointOutsideHost(host, px, py)
    if type(host) ~= "table" or host.covers_fullscreen then
        return false
    end
    local hd = host.dimen
    if type(hd) ~= "table" or not (tonumber(hd.x) and tonumber(hd.y) and tonumber(hd.w) and tonumber(hd.h)) then
        return true
    end
    return px < hd.x or px > (hd.x + hd.w) or py < hd.y or py > (hd.y + hd.h)
end

ensurePaintHook = function(host)
    if type(host) ~= "table" then
        return
    end
    local cur_paint = host.paintTo
    if type(cur_paint) ~= "function" then
        return
    end
    if hooked_paint_hosts[host] == cur_paint then
        return
    end
    local orig_paint = cur_paint
    local wrapped = function(self_host, bb, x, y, ...)
        -- 防止窗口已关闭/资源已释放（如 Weink Home:onCloseWidget 释放 TextBoxWidget._bb）后仍被残留脏区重绘闪退！
        if self_host.closed or not isWidgetInStack(self_host) then
            return
        end
        orig_paint(self_host, bb, x, y, ...)
        local ok_hook, hook_err = pcall(function()
            -- 翻页/滚屏/切 Tab 后的同帧定焦：新页面刚刚画完，所有新控件都已写入真实屏幕坐标 (x, y)！
            local pr = ptr.pending_refocus
            if pr and pr.host == self_host then
                -- 若是跨窗口异步弹出新页（如统计 SUIWindow 通过 scheduleIn(0) 弹出并顺带刷新下层底栏），
                -- 严禁在下层旧窗口的 paintTo 上过早吞掉 pending_refocus，应自动转交给最新顶层窗口！
                local live_top = pr.follow_top and getTopNonToast() or self_host
                if pr.follow_top and live_top and live_top ~= self_host and isWidgetInStack(live_top) then
                    pr.host = live_top
                    ensurePaintHook(live_top)
                else
                    ptr.pending_refocus = nil
                    if enabled and isWidgetInStack(self_host) then
                        local fresh_targets = collectTargets(self_host)
                        local idx = pickInitialTargetIndex(fresh_targets, pr.prefer_last, pr.prefer_rect, {
                            top = self_host,
                            prefer_content = pr.prefer_content == true,
                            prefer_primary_nav = pr.prefer_primary_nav == true,
                            expected_nav_pos = pr.expected_nav_pos,
                            prefer_widget = pr.prefer_widget, prefer_range = pr.prefer_range,
                        })
                        if idx and fresh_targets[idx] then
                            local t = fresh_targets[idx]
                            ptr.host = self_host
                            ptr.target = t
                            ptr.ring_rect = makeTargetDirtyBox(t)
                            ptr.dirty_all = (t.from_underlay == true) or isPointOutsideHost(self_host, t.px, t.py)
                            ptr.preferred_x = t.cx
                            if pr.prefer_primary_nav then
                                ptr.nav_mode = "bar"
                                ptr.nav_pos = pr.expected_nav_pos or ptr.nav_pos
                            elseif pr.prefer_content then
                                ptr.nav_mode = "content"
                                ptr.nav_pos = nil
                            end
                            resetIdleTimer()
                        end
                    end
                end
            end
            if ptr.host == self_host and ptr.target then
                if show_target_numbers and getTopNonToast() == self_host then paintTargetNumbers(bb, self_host) end
                paintPointerVisual(bb, ptr.target)
            end
            local parked_icon = tm_parked_tab_hosts[self_host]
            if parked_icon and type(parked_icon.dimen) == "table" then
                paintTabHighlight(bb, parked_icon.dimen)
            end
        end)
        if not ok_hook and logger and type(logger.err) == "function" then
            logger.err("KRemote ui_nav paintTo hook error:", hook_err)
        end
    end
    hooked_paint_hosts[host] = wrapped
    host.paintTo = wrapped
end

local function setPointerTarget(host, target)
    if not host or not target then
        M.clearPointer()
        return
    end
    local prev_host = ptr.host
    local prev_rect = ptr.ring_rect
    local prev_all = ptr.dirty_all
    if prev_host and prev_host ~= host then
        -- 切宿主时保留调用方已设定的 nav_mode（如跨页连切 Tab 栏时的 "bar" 锁定态）
        M.clearPointer(false, true)
        prev_rect = nil
        prev_all = false
    end
    ptr.pending_refocus = nil
    ensurePaintHook(host)
    local next_rect = makeTargetDirtyBox(target)
    local next_all = target.from_underlay == true or isPointOutsideHost(host, target.px, target.py)
    ptr.host = host
    ptr.target = target
    ptr.ring_rect = next_rect
    ptr.dirty_all = next_all
    resetIdleTimer()

    if prev_rect then
        requestRingDirty(host, prev_rect, prev_all)
    end
    requestRingDirty(host, next_rect, next_all)
end

-- ---------------------------------------------------------------------------
-- 纯框架级控件/热区判定（零第三方插件特判）
-- ---------------------------------------------------------------------------
local PASSIVE_TAP_EVENT_PATTERNS = {
    "^TapClose", "^TapOutside", "^BlockNavbar", "^TapScrollText$", "^TapScroll$", "^CloseAllMenus",
}

local function isPassiveTapEventName(name)
    if type(name) ~= "string" then
        return false
    end
    for _, pat in ipairs(PASSIVE_TAP_EVENT_PATTERNS) do
        if name:find(pat) then
            return true
        end
    end
    return false
end

-- KOReader 标准隐形手势热区（四角快捷手势、顶栏扩展菜单热区、隐藏翻页热区、页脚隐形热区）：
-- 绝不是可视化按钮，严禁采入焦点列表或污染底部多图标导航栏槽位索引！
local PASSIVE_TOUCH_ZONE_PATTERNS = {
    "^tap_.*_corner$",
    "^hold_.*_corner$",
    "^double_tap_",
    "^two_finger_",
    "^filemanager_.*tap$",
    "^reader_.*tap$",
    "_menu_tap$",
    "_footer_tap$",
    "^tap_forward$",
    "^tap_backward$",
    "^tap_left_side$",
    "^tap_right_side$",
}

local function isPassiveTouchZoneId(tz_id)
    if type(tz_id) ~= "string" or tz_id == "" then
        return false
    end
    for _, pat in ipairs(PASSIVE_TOUCH_ZONE_PATTERNS) do
        if tz_id:find(pat) then
            return true
        end
    end
    return false
end

local function isNavPagerArrowZoneId(tz_id)
    return tz_id == "navbar_pos_prev" or tz_id == "navbar_pos_next"
end

local function getTouchZoneId(tz)
    if type(tz) ~= "table" then
        return nil
    end
    if type(tz.id) == "string" and tz.id ~= "" then
        return tz.id
    end
    if type(tz.def) == "table" and type(tz.def.id) == "string" and tz.def.id ~= "" then
        return tz.def.id
    end
    return nil
end

local function isWidgetHiddenOrDisabled(w)
    if w.skip_paint == true or w.invisible == true or w.hidden == true then
        return true
    end
    if w.enabled == false then
        return true
    end
    if type(w.isEnabled) == "function" then
        local ok, en = pcall(w.isEnabled, w)
        if ok and en == false then
            return true
        end
    end
    if w.text == "" and not w.icon and type(w.label_widget) == "table" and w.label_widget.text == "" then
        return true
    end
    -- 排除 KOReader 细长滚动条（VerticalScrollBar / HorizontalScrollBar）
    if type(w.scroll_callback) == "function" and type(w.dimen) == "table" then
        local dw, dh = tonumber(w.dimen.w) or 0, tonumber(w.dimen.h) or 0
        if math.min(dw, dh) <= Theme.dp(24) then
            return true
        end
    end
    return false
end

local function isScrollableContainer(node)
    return type(node) == "table" and type(node._scrollBy) == "function" and type(node.dimen) == "table"
end

-- 纯框架级判定：非滚动容器、非可拖动浮窗容器，且声明了原生 swipe 手势的局部区域（如横滑书架/轮播区）
local function hasSwipeGesture(node)
    if type(node) ~= "table" or isScrollableContainer(node) or type(node.onMovableSwipe) == "function" then
        return false
    end
    if type(node.ges_events) ~= "table" then
        return false
    end
    for ev_name, seq in pairs(node.ges_events) do
        if type(seq) == "table" and (type(ev_name) ~= "string" or not ev_name:find("^Movable")) then
            for _, gr in ipairs(seq) do
                if type(gr) == "table" and gr.ges == "swipe" then
                    return true
                end
            end
        end
    end
    return false
end

-- 框架级精准可点击判定：
--   * 自动排除 KOReader 核心 TextBoxWidget 默认挂载的被动 TapImage（无 images、不可编辑、无 callback）
--     一举杜绝全站所有插件里“书名/作者/简介 TextBoxWidget”冒出假焦点的问题！
--   * 自动排除背景关闭/防穿透事件（TapClose* / TapOutside* / BlockNavbar*）与 ScrollableContainer 自身。
-- A widget may dispatch several adjacent buttons through distinct ranges.
-- Keep each range as an independent target even when it shares its owner.
-- SimpleUI uses one hit tester for a grid of independently actionable cards.
-- Its OverlapGroups keep local geometry. Their painted frames carry screen coordinates.
local HorizontalGroup = require("ui/widget/horizontalgroup")
local FrameContainer = require("ui/widget/container/framecontainer")
local function eachStatCard(node, add)
    if getmetatable(node) == HorizontalGroup then
        local found = false
        for _, cell in ipairs(node) do
            local card = cell
            -- A keyboard-capable device may wrap the card in a focus stop.
            if cell[1] and cell[1][1] and cell.ges_events then card = cell[1] end
            for _, layer in ipairs(card) do
                if getmetatable(layer) == FrameContainer and layer.dimen then
                    add(layer.dimen, nil, cell)
                    found = true
                    break
                end
            end
        end
        return found
    end
    local found = false
    for _, child in ipairs(node) do
        if type(child) == "table" and eachStatCard(child, add) then found = true end
    end
    return found
end

local function eachWidgetTap(w, is_root, add)
    if w.ges_events and w.ges_events.TapStatCard and type(w.onTapStatCard) == "function"
            and eachStatCard(w, add) then return end
    local found = false
    for name, seq in pairs(w.ges_events or {}) do
        if type(seq) == "table" and not seq.is_inactive and not isPassiveTapEventName(name)
                and (name ~= "TapImage" or w.editable or (type(w.images) == "table" and #w.images > 0)) then
            for _, gr in ipairs(seq) do
                if type(gr) == "table" and gr.ges == "tap" then
                    local r = gr.range
                    if type(r) == "function" then
                        local ok, resolved = pcall(r)
                        r = ok and resolved
                    end
                    if type(r) == "table" and r.w and r.h and r.x and r.y then
                        if not is_root or not w.dimen or r.w < w.dimen.w or r.h < w.dimen.h then
                            add(r, gr)
                        end
                        found = true
                    elseif r == nil and gr.range == nil and not is_root then
                        add(w.dimen)
                        found = true
                    end
                end
            end
        end
    end
    if not found and not is_root and (type(w.onTapSelect) == "function" or type(w.callback) == "function") then
        add(w.dimen)
    end
end

local function hasInteractiveTap(w)
    local hit = false
    eachWidgetTap(w, false, function() hit = true end)
    return hit
end

local function getScrollOffsets(sc)
    if type(sc) ~= "table" then
        return nil, nil
    end
    if type(sc.getScrolledOffset) == "function" then
        local ok, off = pcall(sc.getScrolledOffset, sc)
        if ok and type(off) == "table" then
            return tonumber(off.x), tonumber(off.y)
        end
    end
    local ox = tonumber(sc._scroll_offset_x) or tonumber(sc._scroll_x)
    local oy = tonumber(sc._scroll_offset_y) or tonumber(sc._scroll_y) or (sc.cropped_widget and tonumber(sc.cropped_widget.scroll_y))
    return ox, oy
end

local function getScrollClipRect(sc)
    if type(sc) ~= "table" then
        return nil
    end
    if type(sc.getCropRegion) == "function" then
        local ok, r = pcall(sc.getCropRegion, sc)
        if ok and type(r) == "table" and tonumber(r.x) and tonumber(r.y) and tonumber(r.w) and tonumber(r.h) and r.w > 0 and r.h > 0 then
            if tonumber(sc._crop_h_limited) and sc._crop_h_limited < r.h then
                return Geom:new{ x = r.x, y = r.y, w = r.w, h = sc._crop_h_limited }
            end
            return r
        end
    end
    local d = sc.dimen
    if type(d) == "table" and tonumber(d.x) and tonumber(d.y) and tonumber(d.w) and tonumber(d.h) and d.w > 0 and d.h > 0 then
        return d
    end
    return nil
end

local function isVerticalScrollable(sc)
    if not isScrollableContainer(sc) then
        return false
    end
    local max_y = tonumber(sc._max_scroll_offset_y)
    return max_y == nil or max_y > 0
end

local function isHorizontalScrollable(sc)
    if not isScrollableContainer(sc) then
        return false
    end
    local max_x = tonumber(sc._max_scroll_offset_x)
    if max_x ~= nil then
        return max_x > 0
    end
    local max_y = tonumber(sc._max_scroll_offset_y)
    if max_y ~= nil and max_y > 0 then
        return false
    end
    return sc._h_scroll_bar ~= nil or sc._horizontal_only == true
end

local function isInsideClipRect(d, clip)
    if not clip then
        return true
    end
    local cx = d.x + d.w / 2
    local cy = d.y + d.h / 2
    return cx >= (clip.x - 4) and cx <= (clip.x + clip.w + 4)
        and cy >= (clip.y - 4) and cy <= (clip.y + clip.h + 4)
end

local function intersectClipRect(a, b)
    if not a then return b end
    if not b then return a end
    local x0 = math.max(a.x, b.x)
    local y0 = math.max(a.y, b.y)
    local x1 = math.min(a.x + a.w, b.x + b.w)
    local y1 = math.min(a.y + a.h, b.y + b.h)
    return Geom:new{ x = x0, y = y0, w = math.max(0, x1 - x0), h = math.max(0, y1 - y0) }
end

-- 判断顶层窗口是否属于 KOReader 模态浮窗（modal=true 或带 TapClose 点框外关闭护罩）
local function isModalDialogWindow(top)
    if type(top) ~= "table" then
        return false
    end
    if top.modal == true then
        return true
    end
    if type(top.ges_events) == "table" then
        for ev_name, _ in pairs(top.ges_events) do
            if type(ev_name) == "string" and (ev_name == "TapClose" or ev_name:find("^TapClose")) then
                return true
            end
        end
    end
    return false
end

-- These statistics sheets are independent windows even when the home tabs
-- remain visible below them. The wrapper only carries the instance in navpager
-- mode, so also check SimpleUI's list of open windows on touch-only Kindles.
local stats_tab_slots = setmetatable({}, { __mode = "k" })
local function getStatDetailSheet(top)
    if not top.ges_events or not top.ges_events.TapOutside then return end
    local windows = package.loaded["engines/sui_window"]
    for _, win in ipairs(windows and windows._open_instances or {}) do
        if win._wrapper == top and not win._closed and type(win.dismiss) == "function"
                and (win._name == "sui_win_reading_insights" or win._name == "sui_win_streak_manager") then
            return win
        end
    end
end

-- 计算非全屏顶层窗口的实际不透明视觉遮挡框（仅统计带 background 的不透明容器层，避免透明 InputContainer 外壳误判遮挡下层暴露底栏）
local function computeVisualContentBounds(top, sw, sh)
    local screen_rect = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    local screen_area = sw * sh
    local best = nil
    local function inspect(node, depth)
        if type(node) ~= "table" or depth > 4 then
            return
        end
        -- 注意：node.background 在真机上为 LuaJIT FFI Color cdata，严禁写 `node.background ~= nil`
        -- （LuaJIT 会触发 Blitbuffer Color 的 __eq(cdata, nil) 并在 nil 上索引崩溃！必须用布尔真值判断！）
        local is_opaque_box = (node.background and true or false)
            and not ((node ~= top) and (#node == 0) and hasInteractiveTap(node))
        if is_opaque_box then
            local d = node.dimen
            if type(d) == "table" and tonumber(d.x) and tonumber(d.y) and tonumber(d.w) and tonumber(d.h) then
                local area = d.w * d.h
                if area > screen_area * 0.10 and area < screen_area * 0.96 then
                    if not best or area > (best.w * best.h) then
                        best = Geom:new{ x = d.x, y = d.y, w = d.w, h = d.h }
                    end
                end
            end
        end
        for i = 1, #node do
            if type(node[i]) == "table" then
                inspect(node[i], depth + 1)
            end
        end
    end
    inspect(top, 0)
    return best
end

-- 判断一个 TouchZone 是否属于“边缘多格导航条”（例如底部或顶部并排的导航栏按钮，而非全宽隐形手势条）
local function isEdgeStripTouchZone(r, sw, sh)
    local is_bottom_edge = (r.y + r.h >= sh * 0.82) and (r.h <= sh * 0.16)
    local is_top_edge = (r.y <= sh * 0.04) and (r.y + r.h <= sh * 0.14)
    return (is_bottom_edge or is_top_edge) and (r.w < sw * 0.65)
end

-- ---------------------------------------------------------------------------
-- 统一纯框架目标采集器（严格基于 ipairs 传播树 + UIManager 可见窗口栈）
-- ---------------------------------------------------------------------------
collectTargets = function(top)
    local sw = Theme.screenWidth()
    local sh = Theme.screenHeight()
    local screen_rect = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    local screen_area = sw * sh
    local max_widget_area = screen_area * 0.68
    local max_tz_area = screen_area * 0.25

    local targets = {}
    local swipe_page, has_page_dots
    local seen_widgets = {}
    local seen_tz_rects = {}

    local function pushTarget(spec)
        local d = spec.dimen
        if type(d) ~= "table" then return end
        local x, y, w, h = tonumber(d.x), tonumber(d.y), tonumber(d.w), tonumber(d.h)
        if not (x and y and w and h) then return end
        if w <= 0 or h <= 0 then return end
        if x + w <= 2 or y + h <= 2 or x >= sw - 2 or y >= sh - 2 then return end
        if (w * h) >= (spec.is_tz and max_tz_area or max_widget_area) then return end
        local rect = Geom:new{ x = x, y = y, w = w, h = h }
        rect = intersectClipRect(rect, spec.clip_rect or screen_rect)
        if rect.w <= 0 or rect.h <= 0 then return end
        local px, py = computeRingAnchor(rect, spec.is_wide_row)
        targets[#targets + 1] = {
            widget = spec.widget,
            gesture_range = spec.gesture_range,
            tz = spec.tz,
            tz_id = spec.tz_id,
            zone_host = spec.zone_host,
            dimen = rect,
            cx = rect.x + rect.w / 2,
            cy = rect.y + rect.h / 2,
            px = px,
            py = py,
            is_edge_nav = spec.is_edge_nav == true,
            is_content = spec.is_content == true,
            from_underlay = spec.from_underlay == true,
            v_scroll = spec.v_scroll,
            h_scroll = spec.h_scroll,
            swipe_anc = spec.swipe_anc,
            priority = spec.priority or 1,
        }
    end

    local function collectTouchZonesFrom(host, edge_nav_only, from_underlay, occluded_rect, clip, v_scroll, h_scroll, swipe_anc)
        if type(host) ~= "table" or type(host._ordered_touch_zones) ~= "table" then
            return
        end
        for _, tz in ipairs(host._ordered_touch_zones) do
            if type(tz) == "table" and type(tz.gs_range) == "table" and tz.gs_range.ges == "tap" then
                local tz_id = getTouchZoneId(tz)
                if not isPassiveTouchZoneId(tz_id) then
                    local range = tz.gs_range.range
                    if type(range) == "function" then
                        local ok_r, r = pcall(range)
                        range = ok_r and r or nil
                    end
                    if type(range) == "table"
                            and tonumber(range.x) and tonumber(range.y)
                            and tonumber(range.w) and tonumber(range.h) then
                        -- 纯几何过滤整条隐形热区（宽 >= 82% 屏幕的横向热区条，如顶栏菜单区/底栏手势区/翻页热区）
                        local is_full_strip = (range.w >= sw * 0.82) or (range.h >= sh * 0.50)
                        local is_edge_nav = (host == top or from_underlay) and not is_full_strip and isEdgeStripTouchZone(range, sw, sh)
                        local cx = range.x + range.w / 2
                        local cy = range.y + range.h / 2
                        local is_occluded = occluded_rect ~= nil
                            and cx >= occluded_rect.x and cx <= (occluded_rect.x + occluded_rect.w)
                            and cy >= occluded_rect.y and cy <= (occluded_rect.y + occluded_rect.h)

                        if not is_full_strip and not is_occluded and (not edge_nav_only or is_edge_nav) then
                            local visible = intersectClipRect(range, clip or screen_rect)
                            local rkey = string.format("%d:%d:%d:%d",
                                visible.x, visible.y, visible.w, visible.h)
                            if visible.w > 0 and visible.h > 0 and not seen_tz_rects[rkey]
                                    and range.w * range.h < max_tz_area then
                                seen_tz_rects[rkey] = true
                                pushTarget({
                                    zone_host = host,
                                    clip_rect = clip,
                                    is_content = not is_edge_nav,
                                    v_scroll = v_scroll,
                                    h_scroll = h_scroll,
                                    swipe_anc = swipe_anc,
                                    tz = tz,
                                    tz_id = tz_id,
                                    dimen = range,
                                    is_tz = true,
                                    is_edge_nav = is_edge_nav,
                                    from_underlay = from_underlay,
                                    priority = is_edge_nav and 4 or 2,
                                })
                            end
                        end
                    end
                end
            end
        end
    end


    -- 2. 严格沿 KOReader 事件传播树 ipairs(node) 扫描（与 WidgetContainer:propagateEvent 100% 同源，零字段白名单！）
    local visited = {}
    local function walk(node, depth, v_scroll, h_scroll, clip_rect, swipe_anc)
        if type(node) ~= "table" or visited[node] or depth > 30 then
            return
        end
        visited[node] = true
        if isWidgetHiddenOrDisabled(node) then
            return
        end
        local next_v_scroll = v_scroll
        local next_h_scroll = h_scroll
        local next_clip = clip_rect
        local next_swipe = swipe_anc

        if top.ges_events and top.ges_events.TapOutside and node.ges_events then
            if node.ges_events.SwipePage and type(node.onSwipePage) == "function" then swipe_page = node end
            if node.ges_events.TapDot and node.ges_events.SwipeDot then has_page_dots = true end
        end
        if node ~= top and hasSwipeGesture(node) and type(node.dimen) == "table" then
            next_swipe = node
        end
        if isScrollableContainer(node) then
            next_clip = intersectClipRect(clip_rect, getScrollClipRect(node))
            if isHorizontalScrollable(node) then next_h_scroll = node end
            if isVerticalScrollable(node) then next_v_scroll = node end
        elseif node.ges_events or node.callback or node.onTapSelect then
            eachWidgetTap(node, node == top, function(rect, gesture_range, cell)
                seen_widgets[node] = true
                pushTarget({
                    widget = cell or node,
                    gesture_range = gesture_range,
                    dimen = rect,
                    is_content = true,
                    v_scroll = next_v_scroll,
                    h_scroll = next_h_scroll,
                    swipe_anc = next_swipe,
                    clip_rect = next_clip,
                    priority = 2,
                })
            end)
        end
        collectTouchZonesFrom(node, false, false, nil, next_clip, next_v_scroll, next_h_scroll, next_swipe)

        for i = 1, #node do
            local child = node[i]
            if type(child) == "table" then
                walk(child, depth + 1, next_v_scroll, next_h_scroll, next_clip, next_swipe)
            end
        end
    end
    walk(top, 0, nil, nil, screen_rect, nil)

    -- 3. 按 UIManager:_repaint 规则透采下层可见窗口暴露的边缘导航热区（零插件名特判！）
    --    仅当顶层自己真正在屏幕最底边（y1 >= 94% 屏高）放置了 >= 3 个横向铺满 (>=60% 屏宽) 的独立底栏按钮
    --    （如底部排版配置面板 ConfigDialog）时，才判定顶层已接管底边；
    --    半覆屏历史/统计弹层底部的页脚翻页条 (<< < 1/3 > >>) 绝不误屏蔽下层全局 6 图标底栏！
    local top_owns_bottom_edge = false
    do
        local bot_items = {}
        local min_x0, max_x1 = math.huge, -math.huge
        for _, t in ipairs(targets) do
            if not t.from_underlay
                    and (t.dimen.y + t.dimen.h >= sh * 0.94)
                    and (t.dimen.h <= sh * 0.14) then
                bot_items[#bot_items + 1] = t
                if t.dimen.x < min_x0 then min_x0 = t.dimen.x end
                if (t.dimen.x + t.dimen.w) > max_x1 then max_x1 = t.dimen.x + t.dimen.w end
            end
        end
        if #bot_items >= 3 and (max_x1 - min_x0) >= sw * 0.60 then
            top_owns_bottom_edge = true
        end
    end
    -- 严格排除真正模态确认框/输入框（top.modal == true，如「是否退出 KOReader？」ConfirmBox）：
    -- 仅当非全屏、非 modal 的原位统计弹层（如 SimpleUI stats_calendar SUIWindow）位于顶层时，才透采底层底栏支持连切！
    local is_inplace_native_bar_overlay = false
    if not top.covers_fullscreen and not top.modal and not top_owns_bottom_edge then
        local underlay_meta = resolveBottomBarMeta(top)
        if stats_tab_slots[top] or (underlay_meta and (underlay_meta.active_id == "stats_calendar" or underlay_meta.active_id == "stats")) then
            is_inplace_native_bar_overlay = true
        end
    end
    if not top.covers_fullscreen and not top_owns_bottom_edge
            and (stats_tab_slots[top] or not getStatDetailSheet(top))
            and (not isModalDialogWindow(top) or is_inplace_native_bar_overlay) then
        local content_bounds = computeVisualContentBounds(top, sw, sh)
        local is_centered_popup = (not is_inplace_native_bar_overlay)
            and content_bounds ~= nil
            and (content_bounds.x > sw * 0.05)
            and ((content_bounds.x + content_bounds.w) < sw * 0.95)
            and (content_bounds.h < sh * 0.65)
        if not is_centered_popup then
            local stack = UIManager._window_stack or {}
            local top_idx = nil
            for i = #stack, 1, -1 do
                if stack[i] and stack[i].widget == top then
                    top_idx = i
                    break
                end
            end
            if top_idx and top_idx > 1 then
                for i = top_idx - 1, 1, -1 do
                    local w = stack[i] and stack[i].widget
                    if w and not w.toast then
                        collectTouchZonesFrom(w, true, true, content_bounds)
                        if w.covers_fullscreen then
                            break
                        end
                    end
                end
            end
        end
    end

    -- 4. 轻量只读 layout 补充（兼容标准 FocusManager.layout 及仅提供 layout 的精简容器）
    local function collectFromLayout(container)
        if type(container) ~= "table" or type(container.layout) ~= "table" then
            return
        end
        for _, row in ipairs(container.layout) do
            if type(row) == "table" then
                for _, item in pairs(row) do
                    if type(item) == "table" and not seen_widgets[item] and not isWidgetHiddenOrDisabled(item) and item.dimen then
                        seen_widgets[item] = true
                        pushTarget({
                            widget = item,
                            dimen = item.dimen,
                            is_content = true,
                            priority = 3,
                        })
                    end
                end
            end
        end
    end
    collectFromLayout(top)
    if type(top.file_chooser) == "table" then
        collectFromLayout(top.file_chooser)
    end
    if type(top[1]) == "table" then
        collectFromLayout(top[1])
    end

    -- 5. 同位置嵌套去重（保留优先级更高或更紧凑的目标）
    local dedup = {}
    local center_tol = math.max(14, Theme.dp(14))
    for _, t in ipairs(targets) do
        local merged = false
        for i, kept in ipairs(dedup) do
            local same_center = math.abs(t.cx - kept.cx) <= center_tol and math.abs(t.cy - kept.cy) <= center_tol
            local same_box = math.abs(t.dimen.x - kept.dimen.x) <= 10
                and math.abs(t.dimen.y - kept.dimen.y) <= 10
                and math.abs(t.dimen.w - kept.dimen.w) <= 20
                and math.abs(t.dimen.h - kept.dimen.h) <= 20
            local overlap = intersectClipRect(t.dimen, kept.dimen)
            local smaller_area = math.min(t.dimen.w * t.dimen.h, kept.dimen.w * kept.dimen.h)
            if same_center and overlap.w * overlap.h >= smaller_area * 0.8
                    and (same_box or t.is_edge_nav == kept.is_edge_nav) then
                if t.priority > kept.priority
                        or (t.priority == kept.priority and (t.dimen.w * t.dimen.h) < (kept.dimen.w * kept.dimen.h)) then
                    if not t.v_scroll and kept.v_scroll then t.v_scroll = kept.v_scroll end
                    if not t.h_scroll and kept.h_scroll then t.h_scroll = kept.h_scroll end
                    if not t.swipe_anc and kept.swipe_anc then t.swipe_anc = kept.swipe_anc end
                    dedup[i] = t
                else
                    if not kept.v_scroll and t.v_scroll then kept.v_scroll = t.v_scroll end
                    if not kept.h_scroll and t.h_scroll then kept.h_scroll = t.h_scroll end
                    if not kept.swipe_anc and t.swipe_anc then kept.swipe_anc = t.swipe_anc end
                end
                merged = true
                break
            end
        end
        if not merged then
            dedup[#dedup + 1] = t
        end
    end

    -- 6. 通用父子容器壳剪枝：
    --    凡是非底栏外层控件完整包裹了 >= 2 个更小的独立可点子目标，自动剔除外层容器壳！
    local pruned = {}
    for i, a in ipairs(dedup) do
        local is_wrapper_shell = false
        if not a.is_edge_nav and not a.tz then
            local ad = a.dimen
            local a_area = ad.w * ad.h
            local contained_children = 0
            for j, b in ipairs(dedup) do
                if i ~= j then
                    local bd = b.dimen
                    local b_area = bd.w * bd.h
                    if b_area < a_area * 0.65
                            and b.cx >= ad.x - 2 and b.cx <= ad.x + ad.w + 2
                            and b.cy >= ad.y - 2 and b.cy <= ad.y + ad.h + 2 then
                        contained_children = contained_children + 1
                        if contained_children >= 2 then
                            is_wrapper_shell = true
                            break
                        end
                    end
                end
            end
        end
        if not is_wrapper_shell then
            pruned[#pruned + 1] = a
        end
    end

    table.sort(pruned, function(a, b)
        if a.cy ~= b.cy then
            return a.cy < b.cy
        end
        return a.cx < b.cx
    end)
    pruned.swipe_page = has_page_dots and swipe_page or nil
    return pruned
end

-- ---------------------------------------------------------------------------
-- 严格行带分组（纯几何相对行高区分顶栏 / 主内容行 / 页脚条 / 边缘导航栏）
-- ---------------------------------------------------------------------------
local function groupIntoRows(targets)
    local sh = Theme.screenHeight()
    local ordered = {}
    for i, t in ipairs(targets) do
        ordered[i] = t
    end
    table.sort(ordered, function(a, b)
        if a.dimen.y ~= b.dimen.y then
            return a.dimen.y < b.dimen.y
        end
        return a.cx < b.cx
    end)

    local rows = {}
    for _, t in ipairs(ordered) do
        local d = t.dimen
        local ty0, ty1 = d.y, d.y + d.h
        local best_row = nil
        local best_overlap_ratio = 0

        for _, row in ipairs(rows) do
            if row.is_edge_nav == t.is_edge_nav then
                local overlap = math.min(row.y1, ty1) - math.max(row.y0, ty0)
                if overlap > 0 then
                    local min_h = math.max(1, math.min(row.avg_h, d.h))
                    local ratio = overlap / min_h
                    local max_h = math.max(row.avg_h, d.h)
                    -- 严格要求真实垂直重叠 >= 38% 且中心纵坐标接近（彻底杜绝跨行混入）
                    if ratio >= 0.38 and math.abs(t.cy - row.cy) <= max_h * 0.55 then
                        if ratio > best_overlap_ratio then
                            best_overlap_ratio = ratio
                            best_row = row
                        end
                    end
                end
            end
        end

        if best_row then
            local n = #best_row.items
            best_row.items[n + 1] = t
            best_row.cy = (best_row.cy * n + t.cy) / (n + 1)
            best_row.avg_h = (best_row.avg_h * n + d.h) / (n + 1)
            best_row.y0 = math.min(best_row.y0, ty0)
            best_row.y1 = math.max(best_row.y1, ty1)
            if d.h > best_row.max_h then best_row.max_h = d.h end
        else
            rows[#rows + 1] = {
                items = { t },
                is_edge_nav = t.is_edge_nav == true,
                cy = t.cy,
                avg_h = d.h,
                max_h = d.h,
                y0 = ty0,
                y1 = ty1,
            }
        end
    end

    table.sort(rows, function(a, b)
        if a.cy ~= b.cy then
            return a.cy < b.cy
        end
        return a.y0 < b.y0
    end)

    -- 计算全页非导航栏行的最大行高与是否包含宽正文行（用于纯几何区分顶栏与正文，兼容网格与列表双视图！）
    local sw = Theme.screenWidth()
    local max_body_h = 0
    local has_wide_body_below_top = false
    for ri, row in ipairs(rows) do
        if not row.is_edge_nav then
            if row.max_h > max_body_h then
                max_body_h = row.max_h
            end
            if ri > 1 then
                for _, item in ipairs(row.items) do
                    if item.dimen and item.dimen.w >= sw * 0.55 then
                        has_wide_body_below_top = true
                        break
                    end
                end
            end
        end
    end

    for ri, row in ipairs(rows) do
        table.sort(row.items, function(a, b)
            if a.cx ~= b.cx then
                return a.cx < b.cx
            end
            return a.dimen.x < b.dimen.x
        end)
        local row_max_w = 0
        for _, item in ipairs(row.items) do
            if item.v_scroll then row.in_scroll = true end
            if item.dimen and item.dimen.w > row_max_w then
                row_max_w = item.dimen.w
            end
        end
        -- 顶栏特征（二选一）：
        --   1) 封面网格页：位于屏幕顶部 25% 以内，且明显矮于主内容行（< 55% 主内容高且 < 78dp）；
        --   2) 列表视图页：第 1 行位于顶部 18% 以内、高度 < 72dp、由紧凑小按钮组成（最大项宽 < 55% 屏宽），下方存在宽正文行。
        local is_grid_top = (row.y1 <= sh * 0.25)
            and (row.max_h < Theme.dp(78))
            and (max_body_h >= Theme.dp(72))
            and (row.max_h < max_body_h * 0.55)
        local is_list_top = (ri == 1)
            and (row.y1 <= sh * 0.18)
            and (row.max_h < Theme.dp(72))
            and (row_max_w < sw * 0.55)
            and has_wide_body_below_top
        row.is_top_chrome = (not row.is_edge_nav) and (is_grid_top or is_list_top)
        row.is_pager_bar = false
        for ci, item in ipairs(row.items) do
            item._row_idx = ri
            item._col_idx = ci
        end
    end

    -- 页脚条特征：完全位于所有主内容高大行下方，且自身较矮（< 55% 主内容高且 < 64dp）
    local max_tall_y1 = nil
    for _, r in ipairs(rows) do
        if not r.is_edge_nav and not r.is_top_chrome and r.max_h >= Theme.dp(72) then
            if not max_tall_y1 or r.y1 > max_tall_y1 then
                max_tall_y1 = r.y1
            end
        end
    end
    if max_tall_y1 then
        for _, row in ipairs(rows) do
            if not row.in_scroll and not row.is_edge_nav and not row.is_top_chrome
                    and row.max_h < Theme.dp(64)
                    and row.max_h < max_body_h * 0.55
                    and row.y0 >= (max_tall_y1 - 8) then
                row.is_pager_bar = true
            end
        end
    end

    -- 一级主导航栏纯几何自动识别（零插件硬编码）：
    --   形态 A（底部均布主导航栏）：位于最底行，提取同 Y 同高、左右紧贴的 3~7 个等宽按钮/热区簇
    --     （彻底免疫角落手势热区、翻页箭头或底部滚动正文行的干扰）；
    --   形态 B（顶部连续紧贴等宽分段 Tab 簇）：无底部主栏时，第 1 行位于顶部 18% 内、3~6 个紧挨等宽等高按钮。
    local has_bottom_primary = false
    if #rows > 0 then
        local bot = rows[#rows]
        if not bot.is_pager_bar and not bot.in_scroll then
            if bot.is_edge_nav then
                -- 边缘热区底栏（如全局底部多图标栏）：提取同 Y、同高、左右紧贴的连续主槽位簇，
                -- 自动排除 navpager 翻页箭头与不同高度/不同纵坐标的杂散边缘热区！
                local cand_items = {}
                for _, it in ipairs(bot.items) do
                    if not isNavPagerArrowZoneId(it.tz_id)
                            and (it.dimen.y >= sh * 0.80)
                            and (it.dimen.h <= sh * 0.16) then
                        cand_items[#cand_items + 1] = it
                    end
                end
                local best_bot_cluster = nil
                local max_gap = Theme.dp(24)
                local n_cand = #cand_items
                for s = 1, n_cand do
                    local first_it = cand_items[s]
                    local min_w, max_w = first_it.dimen.w, first_it.dimen.w
                    local min_h, max_h = first_it.dimen.h, first_it.dimen.h
                    local base_y = first_it.dimen.y
                    local e = s
                    for j = s + 1, math.min(n_cand, s + 6) do
                        local prev = cand_items[j - 1]
                        local cur_it = cand_items[j]
                        local gap = cur_it.dimen.x - (prev.dimen.x + prev.dimen.w)
                        local nw_min = math.min(min_w, cur_it.dimen.w)
                        local nw_max = math.max(max_w, cur_it.dimen.w)
                        local nh_min = math.min(min_h, cur_it.dimen.h)
                        local nh_max = math.max(max_h, cur_it.dimen.h)
                        if gap >= -6 and gap <= max_gap
                                and math.abs(cur_it.dimen.y - base_y) <= 8
                                and nh_max <= nh_min * 1.18
                                and nw_max <= nw_min * 1.85 then
                            min_w, max_w, min_h, max_h = nw_min, nw_max, nh_min, nh_max
                            e = j
                        else
                            break
                        end
                    end
                    local len = e - s + 1
                    if len >= 3 and len <= 7 then
                        local span = (cand_items[e].dimen.x + cand_items[e].dimen.w) - first_it.dimen.x
                        if span >= sw * 0.55 and min_w >= sw * 0.08 then
                            if not best_bot_cluster or len > #best_bot_cluster then
                                local seg = {}
                                for k = s, e do
                                    seg[#seg + 1] = cand_items[k]
                                end
                                best_bot_cluster = seg
                            end
                        end
                    end
                end
                if best_bot_cluster then
                    bot.is_primary_nav = true
                    bot.primary_nav_pos = "bottom"
                    bot.instant_tab_nav = false
                    bot.primary_nav_items = best_bot_cluster
                    for _, it in ipairs(best_bot_cluster) do
                        it.is_primary_nav_item = true
                    end
                    bot.is_top_chrome = false
                    bot.is_pager_bar = false
                    has_bottom_primary = true
                end
            else
                -- 页内自身渲染的固定底栏（必须不位于 ScrollableContainer 内，杜绝滚动正文底部元素误判！）
                local n_bot = #bot.items
                local all_fixed = true
                for _, it in ipairs(bot.items) do
                    if it.v_scroll ~= nil then
                        all_fixed = false
                        break
                    end
                end
                if all_fixed and n_bot >= 3 and n_bot <= 7
                        and bot.y1 >= sh * 0.92
                        and bot.max_h <= math.min(sh * 0.12, Theme.dp(76)) then
                    local min_w, max_w = math.huge, 0
                    local first_x0 = bot.items[1].dimen.x
                    local last_it = bot.items[n_bot]
                    local last_x1 = last_it.dimen.x + last_it.dimen.w
                    for _, it in ipairs(bot.items) do
                        if it.dimen.w < min_w then min_w = it.dimen.w end
                        if it.dimen.w > max_w then max_w = it.dimen.w end
                    end
                    local span = last_x1 - first_x0
                    if span >= sw * 0.60 and min_w >= sw * 0.085 and max_w <= min_w * 1.85 then
                        bot.is_primary_nav = true
                        bot.primary_nav_pos = "bottom"
                        bot.instant_tab_nav = true
                        for _, it in ipairs(bot.items) do
                            it.is_primary_nav_item = true
                        end
                        bot.is_top_chrome = false
                        bot.is_pager_bar = false
                        has_bottom_primary = true
                    end
                end
            end
        end
    end

    -- 形态 B（顶部连续紧贴等宽分段 Tab 簇）：
    -- 无底部主栏时，在第 1 行（y1 <= 18% 屏高）中扫描提取最长的连续紧贴、等宽等高子段（3~6 项）；
    -- 即便第 1 行最左侧带有独立的返回/退出按钮（如 `< App名` + 大空白 + 右侧 4 个紧贴分段胶囊），
    -- 也能精准抠出这 3~6 个分页 Tab 存为 primary_nav_items，并彻底排除左侧退出按钮绝不误触！
    if not has_bottom_primary and #rows > 0 then
        local first = rows[1]
        if not first.is_edge_nav and #first.items >= 3 and first.y1 <= sh * 0.18 then
            local max_gap = Theme.dp(18)
            local min_seg_w = Theme.dp(26)
            local max_seg_h = Theme.dp(72)
            local best_cluster = nil
            local n_first = #first.items
            for s = 1, n_first do
                local first_it = first.items[s]
                if first_it.dimen.w >= min_seg_w and first_it.dimen.h <= max_seg_h
                        and (first_it.dimen.y + first_it.dimen.h) <= sh * 0.18 then
                    local min_w, max_w = first_it.dimen.w, first_it.dimen.w
                    local min_h, max_h = first_it.dimen.h, first_it.dimen.h
                    local e = s
                    for j = s + 1, math.min(n_first, s + 5) do
                        local prev = first.items[j - 1]
                        local cur_it = first.items[j]
                        local gap = cur_it.dimen.x - (prev.dimen.x + prev.dimen.w)
                        local nw_min = math.min(min_w, cur_it.dimen.w)
                        local nw_max = math.max(max_w, cur_it.dimen.w)
                        local nh_min = math.min(min_h, cur_it.dimen.h)
                        local nh_max = math.max(max_h, cur_it.dimen.h)
                        if gap >= -6 and gap <= max_gap
                                and cur_it.dimen.w >= min_seg_w
                                and cur_it.dimen.h <= max_seg_h
                                and (cur_it.dimen.y + cur_it.dimen.h) <= sh * 0.18
                                and nw_max <= nw_min * 1.35
                                and nh_max <= nh_min * 1.25 then
                            min_w, max_w, min_h, max_h = nw_min, nw_max, nh_min, nh_max
                            e = j
                        else
                            break
                        end
                    end
                    local len = e - s + 1
                    if len >= 3 and len <= 6 and (not best_cluster or len > #best_cluster) then
                        local seg = {}
                        for k = s, e do
                            seg[#seg + 1] = first.items[k]
                        end
                        best_cluster = seg
                    end
                end
            end
            if best_cluster then
                first.is_primary_nav = true
                first.primary_nav_pos = "top"
                first.instant_tab_nav = true
                first.primary_nav_items = best_cluster
                for _, it in ipairs(best_cluster) do
                    it.is_primary_nav_item = true
                end
                first.is_top_chrome = false
                first.is_pager_bar = false
            end
        end
    end

    return rows
end

local function findPrimaryNavRow(rows, expected_pos)
    for _, row in ipairs(rows) do
        if row.is_primary_nav and (not expected_pos or row.primary_nav_pos == expected_pos) then
            return row
        end
    end
    return nil
end

-- 纯框架探测一级导航栏当前激活项（零插件硬编码）：
--   1) 顶层或其当前子页上的标准数字索引（active / active_tab / cur_tab）；
--   2) Tab 子树中唯一的激活态标志（active/selected/is_active 或唯一边框/粗体视觉高亮）；
--   3) 用户刚点击同位置导航栏时的列 X 坐标；
--   4) 兜底第 1 项。
local function getPrimaryNavItems(nav_row)
    if not nav_row then
        return {}
    end
    return nav_row.primary_nav_items or nav_row.items or {}
end

-- 从可见窗口栈读取底部全局导航栏的槽位元信息（如 _navbar_bar._tab_state / _navbar_tabs）：
-- 返回 { active_id = string|nil, by_pos = { [1]=id1, [2]=id2, ... } } 或 nil。
resolveBottomBarMeta = function(top)
    local function extractFromWidget(w)
        if type(w) ~= "table" then return nil end
        local bar = w._navbar_bar
        local st = type(bar) == "table" and bar._tab_state or nil
        local by_pos = {}
        local active_id = nil
        if type(st) == "table" then
            active_id = st.active
            if type(st.cells) == "table" then
                for _, cell in ipairs(st.cells) do
                    if type(cell) == "table" and tonumber(cell.pos) and type(cell.id) == "string" then
                        by_pos[tonumber(cell.pos)] = cell.id
                    end
                end
            end
        end
        if next(by_pos) == nil and type(w._navbar_tabs) == "table" then
            for i, id in ipairs(w._navbar_tabs) do
                if type(id) == "string" then
                    by_pos[i] = id
                end
            end
        end
        if not active_id and type(w._simpleui_plugin) == "table" and type(w._simpleui_plugin.active_action) == "string" then
            active_id = w._simpleui_plugin.active_action
        end
        if next(by_pos) ~= nil then
            return { active_id = active_id, by_pos = by_pos }
        end
        return nil
    end

    local direct = extractFromWidget(top)
    if direct then return direct end

    local stack = UIManager._window_stack or {}
    local top_idx = nil
    for i = #stack, 1, -1 do
        if stack[i] and stack[i].widget == top then
            top_idx = i
            break
        end
    end
    if top_idx and top_idx > 1 and not (type(top) == "table" and top.covers_fullscreen) then
        for i = top_idx - 1, 1, -1 do
            local w = stack[i] and stack[i].widget
            if w and not w.toast then
                local meta = extractFromWidget(w)
                if meta then return meta end
                if w.covers_fullscreen then break end
            end
        end
    end

    local FM = package.loaded["apps/filemanager/filemanager"]
    if FM and FM.instance and isWidgetInStack(FM.instance) and not (type(top) == "table" and top.covers_fullscreen) then
        local meta = extractFromWidget(FM.instance)
        if meta then return meta end
    end
    return nil
end

-- 判断底部导航栏某槽位的 action_id 是否属于“原生安全分页视图”（可直接 ←/→ 一步秒切），
-- 而所有自定义快捷方式（custom_qa_*，如微信读书）、系统弹窗/电源/开关动作需停住亮圆环按 OK 确认进入！
local NATIVE_INSTANT_BOTTOM_TABS = {
    home = true,
    homescreen = true,
    history = true,
    collections = true,
    favorites = true,
    stats = true,
    stats_calendar = true,
}

local REQUIRE_OK_BOTTOM_ACTIONS = {
    power = true,
    continue = true,
    random_document = true,
    recent = true,
    night_mode = true,
    wifi_toggle = true,
    frontlight = true,
    sui_settings = true,
    search = true,
    backup_export = true,
    sleep = true,
    reboot = true,
    exit = true,
    rotate = true,
    bluetooth = true,
    bookmark_browser = true,
}

isInstantSwitchBottomAction = function(action_id)
    if type(action_id) ~= "string" or action_id == "" then
        return false
    end
    if action_id:find("^custom_qa_") then
        return false
    end
    if REQUIRE_OK_BOTTOM_ACTIONS[action_id] then
        return false
    end
    if NATIVE_INSTANT_BOTTOM_TABS[action_id]
            or action_id:find("^browse_")
            or action_id:find("^screen_") then
        return true
    end
    -- 若宿主注册了动作查询器 QA.isInPlace，非原位动作（即标准页面导航）允许直切，其余未知原位动作一律需 OK 确认
    local QA = package.loaded["features/sui_quickactions"]
    if type(QA) == "table" and type(QA.isInPlace) == "function" then
        local ok, in_place = pcall(QA.isInPlace, action_id)
        if ok then
            return in_place == false
        end
    end
    return false
end

local function getNavSlotMeta(top, nav_row)
    if not nav_row or not nav_row.is_primary_nav then
        return nil
    end
    if nav_row.primary_nav_pos == "bottom" and nav_row.is_edge_nav then
        if nav_row._bar_meta_resolved == nil then
            nav_row._bar_meta_resolved = true
            nav_row.bar_meta = resolveBottomBarMeta(top)
            local slot = stats_tab_slots[top]
            if slot and nav_row.bar_meta then
                nav_row.bar_meta.active_id = nav_row.bar_meta.by_pos[slot]
            end
        end
        return nav_row.bar_meta
    end
    return nil
end

local function getNavItemSlotPos(item, fallback_idx)
    if type(item) == "table" and type(item.tz_id) == "string" then
        local pos_s = item.tz_id:match("^navbar_pos_(%d+)$")
        if pos_s then
            return tonumber(pos_s)
        end
    end
    return fallback_idx
end

local function isInstantSwitchSlot(top, nav_row, slot_idx)
    if not nav_row or not nav_row.is_primary_nav then
        return false
    end
    if nav_row.instant_tab_nav then
        return true
    end
    local meta = getNavSlotMeta(top, nav_row)
    if meta and meta.by_pos then
        local items = getPrimaryNavItems(nav_row)
        local pos = getNavItemSlotPos(items[slot_idx], slot_idx)
        return isInstantSwitchBottomAction(meta.by_pos[pos])
    end
    return false
end

local function detectActivePrimaryNavItem(top, nav_row)
    local items = getPrimaryNavItems(nav_row)
    if #items == 0 then
        return nil
    end
    local n = #items

    -- 0) 底部导航栏自带权威 _tab_state.active 元信息时优先精确命中当前激活槽位（按 tz_id 槽位号精确匹配，绝不错位！）
    local bar_meta = getNavSlotMeta(top, nav_row)
    if bar_meta and bar_meta.active_id and bar_meta.by_pos then
        for idx, it in ipairs(items) do
            local pos = getNavItemSlotPos(it, idx)
            if bar_meta.by_pos[pos] == bar_meta.active_id then
                return it
            end
        end
    end

    local function readIdx(tbl)
        if type(tbl) ~= "table" then return nil end
        for _, key in ipairs({ "active", "active_tab", "cur_tab", "_active_tab" }) do
            local v = tonumber(tbl[key])
            if v and v == math.floor(v) and v >= 1 and v <= n then
                return v
            end
        end
        return nil
    end

    local top_idx = readIdx(top) or (type(top) == "table" and readIdx(top._page))
    if top_idx then
        return items[top_idx]
    end

    -- 探测子树里的唯一激活态标志或唯一视觉高亮（边框 / 粗体）
    local explicit_hits, visual_hits = {}, {}
    local function scanNode(node, depth, out)
        if type(node) ~= "table" or depth > 3 then return end
        if node.active == true or node.selected == true or node.is_active == true then
            out.explicit = true
        end
        if (tonumber(node.bordersize) or 0) > 0 or node.bold == true or node.text_font_bold == true then
            out.visual = true
        end
        for i = 1, #node do
            if type(node[i]) == "table" then
                scanNode(node[i], depth + 1, out)
            end
        end
    end
    for idx, it in ipairs(items) do
        if type(it.widget) == "table" then
            local flag = {}
            scanNode(it.widget, 0, flag)
            if flag.explicit then explicit_hits[#explicit_hits + 1] = idx end
            if flag.visual then visual_hits[#visual_hits + 1] = idx end
        end
    end
    if #explicit_hits == 1 then
        return items[explicit_hits[1]]
    end
    if #visual_hits == 1 then
        return items[visual_hits[1]]
    end

    if ptr.last_nav_x and ptr.last_nav_pos and ptr.last_nav_pos == nav_row.primary_nav_pos then
        local best_it, best_dx = nil, math.huge
        for _, it in ipairs(items) do
            local dist = math.abs(it.cx - ptr.last_nav_x)
            if dist < best_dx then
                best_dx = dist
                best_it = it
            end
        end
        if best_it then
            return best_it
        end
    end

    return items[1]
end

local function pickBestInRow(row, cur_item, anchor_x)
    if not row or #row.items == 0 then
        return nil
    end
    if #row.items == 1 then
        return row.items[1]
    end
    local ax = anchor_x or (cur_item and cur_item.cx) or 0
    local cx0 = cur_item and cur_item.dimen.x or ax
    local cx1 = cur_item and (cur_item.dimen.x + cur_item.dimen.w) or ax
    local best_item, best_score = nil, math.huge

    for _, cand in ipairs(row.items) do
        local nx0, nx1 = cand.dimen.x, cand.dimen.x + cand.dimen.w
        local anchor_gap = 0
        if ax < nx0 then
            anchor_gap = nx0 - ax
        elseif ax > nx1 then
            anchor_gap = ax - nx1
        end
        local box_gap = math.max(0, cx0 - nx1, nx0 - cx1)
        local center_dist = math.abs(cand.cx - ax)
        local score = anchor_gap * 3.0 + box_gap * 1.2 + center_dist * 0.45
        if score < best_score then
            best_score = score
            best_item = cand
        end
    end
    return best_item
end

-- Search the visible content in the requested horizontal direction. Toolbar,
-- pager and Tab rows retain their own navigation, as do separate scroll rails.
local function horizontalNeighbor(targets, rows, cur, dx)
    local row = rows[cur._row_idx]
    local adjacent = row.items[cur._col_idx + dx]
    if row.is_primary_nav or row.is_edge_nav or row.is_pager_bar then return adjacent end
    local best, best_rank, best_score
    local d = cur.dimen
    for _, t in ipairs(targets) do
        local other = rows[t._row_idx]
        local forward = dx * (t.cx - cur.cx)
        if forward > 0 and (other == row or (not other.is_primary_nav and not other.is_edge_nav
                and not other.is_pager_bar and other.is_top_chrome == row.is_top_chrome
                and cur.h_scroll == t.h_scroll and cur.v_scroll == t.v_scroll)) then
            local r = t.dimen
            local cross = math.abs(t.cy - cur.cy)
            local gap = math.max(d.y - r.y - r.h, r.y - d.y - d.h)
            local aligned = gap < 0
            if aligned or (cross <= forward and gap <= math.max(Theme.dp(24), math.min(d.h, r.h))) then
                local rank = aligned and 1 or 2
                local score = forward + 2 * cross
                if not best or rank < best_rank or (rank == best_rank and score < best_score) then
                    best, best_rank, best_score = t, rank, score
                end
            end
        end
    end
    return best or adjacent
end

pickInitialTargetIndex = function(targets, prefer_last, prefer_rect, opts)
    if #targets == 0 then
        return nil
    end
    opts = opts or {}
    if opts.prefer_widget then
        for i, t in ipairs(targets) do
            if t.widget == opts.prefer_widget and t.gesture_range == opts.prefer_range then return i end
        end
    end
    local rows = groupIntoRows(targets)
    local function indexOf(item)
        for i, t in ipairs(targets) do
            if t == item then return i end
        end
        return nil
    end

    -- 1) 显式指定返回一级导航栏，或页面初次唤醒且存在一级主导航栏（非翻页/非局部模块重定焦）：
    --    默认焦点直达一级主导航栏当前激活 Tab（如底部多图标主菜单 / 顶部紧密等宽分段主菜单）
    if opts.prefer_primary_nav or (not opts.prefer_content and not prefer_rect) then
        local nav_row = findPrimaryNavRow(rows, opts.expected_nav_pos)
        if nav_row then
            local active_item = detectActivePrimaryNavItem(opts.top, nav_row)
            if active_item then
                return indexOf(active_item) or 1
            end
        elseif opts.prefer_primary_nav then
            return nil
        end
    end

    if type(prefer_rect) == "table" and tonumber(prefer_rect.x) and tonumber(prefer_rect.y)
            and tonumber(prefer_rect.w) and tonumber(prefer_rect.h) then
        local rx0, ry0 = prefer_rect.x - 4, prefer_rect.y - 4
        local rx1, ry1 = prefer_rect.x + prefer_rect.w + 4, prefer_rect.y + prefer_rect.h + 4
        if prefer_last then
            for ri = #rows, 1, -1 do
                local items = rows[ri].items
                for ci = #items, 1, -1 do
                    local t = items[ci]
                    if t.is_content and not t.is_edge_nav and t.cx >= rx0 and t.cx <= rx1 and t.cy >= ry0 and t.cy <= ry1 then
                        return indexOf(t)
                    end
                end
            end
        else
            for ri = 1, #rows do
                for _, t in ipairs(rows[ri].items) do
                    if t.is_content and not t.is_edge_nav and t.cx >= rx0 and t.cx <= rx1 and t.cy >= ry0 and t.cy <= ry1 then
                        return indexOf(t)
                    end
                end
            end
        end
    end

    -- 2) 正文优先：自动跳过一级导航栏、次级顶栏、页脚条与边缘导航栏，直接落到主内容第 1 行第 1 项（翻页后绝不跳回顶栏或底栏！）
    local content_rows = {}
    for _, row in ipairs(rows) do
        if not row.is_primary_nav and not row.is_edge_nav and not row.is_top_chrome and not row.is_pager_bar then
            content_rows[#content_rows + 1] = row
        end
    end
    if #content_rows > 0 then
        local chosen_row = prefer_last and content_rows[#content_rows] or content_rows[1]
        local chosen = prefer_last and chosen_row.items[#chosen_row.items] or chosen_row.items[1]
        return indexOf(chosen) or 1
    end

    if prefer_last then
        local last_row = rows[#rows]
        return indexOf(last_row.items[#last_row.items]) or #targets
    end
    return indexOf(rows[1].items[1]) or 1
end

-- ---------------------------------------------------------------------------
-- 纯原生全手势交互（Tap / Hold+HoldRelease / 边缘 Swipe / ScrollableContainer）
-- ---------------------------------------------------------------------------
local function dispatchGestureToHost(top, ev_data)
    local ev = Event:new("Gesture", ev_data)
    if type(top.handleEvent) == "function" then
        local ok, handled = pcall(top.handleEvent, top, ev)
        if ok and handled then
            return true
        end
    end
    if type(top.active_widgets) == "table" then
        for _, aw in ipairs(top.active_widgets) do
            if type(aw) == "table" and type(aw.handleEvent) == "function" then
                local ok, handled = pcall(aw.handleEvent, aw, ev)
                if ok and handled then
                    return true
                end
            end
        end
    end
    return false
end

local function targetsFingerprint(list)
    local parts = {}
    for i, t in ipairs(list) do
        parts[i] = tostring(t.widget or t.tz_id or "") .. "@" .. math.floor(t.cx) .. "," .. math.floor(t.cy)
    end
    return table.concat(parts, ";")
end

-- 翻页/滚屏/切 Tab 后挂载单次 post-paint 定焦（真机在 paintTo 完成后同帧精确落焦；
-- 另附 0.18s 兜底，兼容异步弹层窗口切换与未重绘/无界面单测环境）
local function schedulePostPaintRefocus(top, prefer_last, prefer_rect, opts)
    opts = opts or {}
    ensurePaintHook(top)
    local token = {
        host = top,
        prefer_last = prefer_last == true,
        prefer_rect = prefer_rect,
        prefer_content = opts.prefer_content == true,
        prefer_primary_nav = opts.prefer_primary_nav == true,
        expected_nav_pos = opts.expected_nav_pos,
        follow_top = opts.follow_top == true,
        prefer_widget = opts.prefer_widget, prefer_range = opts.prefer_range,
    }
    ptr.pending_refocus = token
    local function fallback()
        if ptr.pending_refocus ~= token then
            return
        end
        local active_host = token.follow_top and getTopNonToast() or top
        local allow_modal_bar = token.prefer_primary_nav and token.expected_nav_pos == "bottom"
            and active_host and not active_host.covers_fullscreen
        if not enabled or not active_host or not isWidgetInStack(active_host)
                or not M.shouldIntercept(active_host)
                or extractTouchMenu(active_host)
                or (isModalDialogWindow(active_host) and not allow_modal_bar) then
            ptr.pending_refocus = nil
            return
        end
        local next_targets = collectTargets(active_host)
        local idx = pickInitialTargetIndex(next_targets, token.prefer_last, token.prefer_rect, {
            top = active_host,
            prefer_content = token.prefer_content,
            prefer_primary_nav = token.prefer_primary_nav,
            expected_nav_pos = token.expected_nav_pos,
            prefer_widget = token.prefer_widget, prefer_range = token.prefer_range,
        })
        -- 若新页构建/绘制耗时较长（如 400ms+），fallback 醒来时若尚未采到目标，先保留 token 继续等待真正 paintTo 同帧定焦！
        if idx and next_targets[idx] then
            ptr.pending_refocus = nil
            ptr.preferred_x = next_targets[idx].cx
            setPointerTarget(active_host, next_targets[idx])
            if token.prefer_primary_nav then
                ptr.nav_mode = "bar"
                ptr.nav_pos = token.expected_nav_pos or ptr.nav_pos
            elseif token.prefer_content then
                ptr.nav_mode = "content"
                ptr.nav_pos = nil
            end
        elseif active_host ~= token.host then
            token.host = active_host
            ensurePaintHook(active_host)
        end
    end
    -- 真机优先等 UIManager:_repaint() 触发 post-paint 同帧定焦；仅当本次帧未重绘时由 0.18s 兜底定焦
    if type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(0.18, fallback)
    elseif type(UIManager.nextTick) == "function" then
        UIManager:nextTick(fallback)
    else
        fallback()
    end
end

local function getStandardPagerState(pager)
    if type(pager) ~= "table" then
        return nil, nil
    end
    local cur = tonumber(pager.page) or tonumber(pager._current_page)
    local total = tonumber(pager.page_num) or tonumber(pager._total_pages)
    return cur, total
end

local function findStandardPager(top)
    if type(top) ~= "table" then
        return nil
    end
    for _, cand in ipairs({ top, top.file_chooser, top[1] }) do
        if type(cand) == "table" and type(cand.onNextPage) == "function" and type(cand.onPrevPage) == "function" then
            return cand
        end
    end
    return nil
end

local function tryStandardPageTurn(top, dir)
    local pager = findStandardPager(top)
    if not pager then
        return false
    end
    local cur_page, total_pages = getStandardPagerState(pager)
    if total_pages ~= nil then
        if total_pages <= 1 then
            return false
        end
        if (dir > 0 and cur_page ~= nil and cur_page >= total_pages)
                or (dir < 0 and cur_page ~= nil and cur_page <= 1) then
            return false
        end
        M.clearPointer(true)
        pcall(dir > 0 and pager.onNextPage or pager.onPrevPage, pager)
        UIManager:setDirty(top, "ui")
        schedulePostPaintRefocus(top, false, nil, { prefer_content = true })
        return true
    end
    -- 若分页器未暴露 page_num（如半覆屏弹层页），通过调用前后指纹变化探测翻页是否生效
    local before_fp = targetsFingerprint(collectTargets(top))
    pcall(dir > 0 and pager.onNextPage or pager.onPrevPage, pager)
    local after_fp = targetsFingerprint(collectTargets(top))
    if after_fp ~= before_fp then
        M.clearPointer(true)
        UIManager:setDirty(top, "ui")
        schedulePostPaintRefocus(top, false, nil, { prefer_content = true })
        return true
    end
    return false
end

-- 通用原生 Swipe 翻页/横滑/滚屏（不依赖任何插件私有方法，优先局部 swipe 祖先再整页派发！）
-- local_only=true 时（当页面已存在独立一级主导航栏时，避免在正文区按 → 误触整屏横滑切走一级 Tab）只驱动局部 swipe 祖先。
local function tryNativeSwipe(top, cur, dx, dy, local_only)
    local dir_name
    if dx > 0 then dir_name = "west"
    elseif dx < 0 then dir_name = "east"
    elseif dy > 0 then dir_name = "north"
    elseif dy < 0 then dir_name = "south"
    else return false end

    local pt = cur
        and Geom:new{ x = math.floor(cur.cx), y = math.floor(cur.cy), w = 0, h = 0 }
        or Geom:new{ x = math.floor(Theme.screenWidth() / 2), y = math.floor(Theme.screenHeight() / 2), w = 0, h = 0 }

    local swipe_ev = {
        ges = "swipe",
        direction = dir_name,
        pos = pt,
        distance = Theme.dp(140),
        time = getNow(),
    }

    local before_fp = targetsFingerprint(collectTargets(top))
    local local_anc = cur and cur.swipe_anc
    local prefer_rect = nil

    if local_only and not (local_anc and local_anc ~= top) then
        return false
    end

    -- 1) 非 local_only 时先按标准 KOReader 事件传播派发给顶层窗口；local_only 时仅通知局部可滑祖先
    local handled = false
    local after_fp = before_fp
    if not local_only then
        handled = dispatchGestureToHost(top, swipe_ev)
        after_fp = handled and targetsFingerprint(collectTargets(top)) or before_fp
    end

    -- 2) 若当前控件位于局部可滑祖先内（如独立横滑书架/轮播模块）且尚未生效，直接通知该局部祖先
    if after_fp == before_fp and local_anc and local_anc ~= top then
        local local_ok = false
        if type(local_anc.handleEvent) == "function" then
            local ok, res = pcall(local_anc.handleEvent, local_anc, Event:new("Gesture", swipe_ev))
            if ok and res then local_ok = true end
        end
        if not local_ok and type(local_anc.onSwipe) == "function" then
            local ok, res = pcall(local_anc.onSwipe, local_anc, nil, swipe_ev)
            if ok and res then local_ok = true end
        end
        if local_ok then
            handled = true
            after_fp = targetsFingerprint(collectTargets(top))
        end
    end

    if not handled or after_fp == before_fp then
        return false
    end

    if local_anc and local_anc ~= top and type(local_anc.dimen) == "table" then
        prefer_rect = local_anc.dimen
    end

    M.clearPointer(true)
    UIManager:setDirty(top, "ui")
    schedulePostPaintRefocus(top, (dy > 0), prefer_rect, { prefer_content = true })
    return true
end

-- 单层鸭子类型兜底：仅在 top 自身属性中匹配真正覆盖当前焦点的 ScrollableContainer（零字段名硬编码）
local function findDirectScrollableForTarget(top, cur, axis)
    if type(top) ~= "table" then
        return nil
    end
    for _, v in pairs(top) do
        if type(v) == "table" and isScrollableContainer(v) then
            local axis_ok = (axis == "h" and isHorizontalScrollable(v)) or (axis == "v" and isVerticalScrollable(v))
            if axis_ok then
                local clip = getScrollClipRect(v)
                if not cur or not clip or isInsideClipRect(cur.dimen, clip) then
                    return v
                end
            end
        end
    end
    return nil
end

local function tryHorizontalScroll(top, cur, dx)
    local sc = (cur and cur.h_scroll) or findDirectScrollableForTarget(top, cur, "h")
    if not isHorizontalScrollable(sc) or not sc.dimen or not sc.dimen.w then
        return false
    end
    local before_x = select(1, getScrollOffsets(sc))
    local max_x = tonumber(sc._max_scroll_offset_x)
    if before_x ~= nil and max_x ~= nil then
        if (dx > 0 and before_x >= max_x - 2) or (dx < 0 and before_x <= 2) then
            return false
        end
    end
    local step = math.max(Theme.dp(120), math.floor(sc.dimen.w * 0.65))
    local clip = getScrollClipRect(sc)
    local ok = pcall(sc._scrollBy, sc, dx * step, 0)
    if not ok then
        return false
    end
    local after_x = select(1, getScrollOffsets(sc))
    if before_x ~= nil and after_x ~= nil and before_x == after_x then
        return false
    end
    M.clearPointer(true)
    UIManager:setDirty(top, "ui", clip)
    schedulePostPaintRefocus(top, dx > 0, clip, { prefer_content = true })
    return true
end

local function tryVerticalScroll(top, cur, dy)
    local sc = (cur and cur.v_scroll) or findDirectScrollableForTarget(top, cur, "v")
    if not isVerticalScrollable(sc) or not sc.dimen or not sc.dimen.h then
        return false
    end
    local _, before_y = getScrollOffsets(sc)
    local max_y = tonumber(sc._max_scroll_offset_y)
    if before_y ~= nil and max_y ~= nil then
        if (dy > 0 and before_y >= max_y - 2) or (dy < 0 and before_y <= 2) then
            return false
        end
    end
    local step = math.max(Theme.dp(120), math.floor(sc.dimen.h * 0.65))
    local clip = getScrollClipRect(sc)
    local page = dy > 0 and sc.onScrollPageDown or sc.onScrollPageUp
    local ok, handled
    if type(page) == "function" then ok, handled = pcall(page, sc) end
    local _, after_y = getScrollOffsets(sc)
    if not ok or (before_y ~= nil and after_y == before_y) or (before_y == nil and not handled) then
        -- A step grid can snap back to the same offset inside a tall section.
        if not pcall(sc._scrollBy, sc, 0, dy * step, false) then return false end
        _, after_y = getScrollOffsets(sc)
        if before_y ~= nil and after_y == before_y then return false end
    end
    M.clearPointer(true)
    UIManager:setDirty(top, "ui", clip)
    schedulePostPaintRefocus(top, dy < 0, clip, { prefer_content = true,
        prefer_widget = cur and cur.widget, prefer_range = cur and cur.gesture_range })
    return true
end

local function activateTarget(top, target, gesture, nav_pos, close_overlay_first)
    local d = target.dimen
    -- 长按大横卡（左封面 + 右文字型）：落点在左侧圆环停靠处，兼容封面长按区域判定
    local tap_x = (gesture == "long" and d.w >= d.h * 2.1 and d.h >= Theme.dp(80))
        and math.floor(target.px)
        or math.floor(d.x + d.w / 2)
    local tap_y = math.floor(d.y + d.h / 2)
    local pt = Geom:new{ x = tap_x, y = tap_y, w = 0, h = 0 }
    local ges_name = (gesture == "long") and "hold" or "tap"
    local top_before = getTopNonToast()

    if nav_pos and ges_name == "tap" then
        ptr.last_nav_x = target.cx
        ptr.last_nav_pos = nav_pos
    end

    local stats_slot
    if nav_pos == "bottom" and ges_name == "tap" then
        local slot = getNavItemSlotPos(target)
        local meta = resolveBottomBarMeta(top)
        local action = meta and meta.by_pos[slot]
        if action == "stats_calendar" or action == "stats" then stats_slot = slot end
    end

    local prev_host, prev_rect, prev_all = ptr.host, ptr.ring_rect, ptr.dirty_all
    -- 在一级主导航栏切换 Tab 时保持 nav_mode = "bar" 锁定态，绝不因新旧窗口交替导致后续 ←/→ 掉进正文上屏！
    if nav_pos and ges_name == "tap" then
        ptr.nav_mode = "bar"
        ptr.nav_pos = nav_pos
        M.clearPointer(true, true)
    else
        M.clearPointer(true, false)
    end

    -- 从半覆屏弹层（如统计/历史窗口）直切到另一个底层原生底栏分页时，先干净关闭旧弹层防止新旧弹层互相遮挡
    if close_overlay_first and ges_name == "tap" and top
            and not top.covers_fullscreen and not isMainHostWidget(top) and isWidgetInStack(top) then
        pcall(UIManager.close, UIManager, top)
    end

    local function finishActivation()
        local new_top = getTopNonToast()
        if stats_slot then
            -- SimpleUI schedules this tab's action for the next UI tick.
            -- Associate only the sheet opened by this activation with the bar.
            local function focusStatsTab()
                local sheet = getTopNonToast()
                if not enabled or not sheet or sheet == top_before or not getStatDetailSheet(sheet) then return false end
                stats_tab_slots[sheet] = stats_slot
                local row = findPrimaryNavRow(groupIntoRows(collectTargets(sheet)), "bottom")
                if not row then return false end
                for i, item in ipairs(getPrimaryNavItems(row)) do
                    if getNavItemSlotPos(item, i) == stats_slot then
                        ptr.nav_mode, ptr.nav_pos = "bar", "bottom"
                        if prev_host and prev_rect and isWidgetInStack(prev_host) then
                            requestRingDirty(prev_host, prev_rect, true)
                        end
                        setPointerTarget(sheet, item)
                        return true
                    end
                end
            end
            if focusStatsTab() then return true end
            if UIManager.nextTick then UIManager:nextTick(focusStatsTab) end
        end
        if nav_pos and ges_name == "tap" and new_top
                and M.shouldIntercept(new_top)
                and not extractTouchMenu(new_top)
                and (not isModalDialogWindow(new_top) or (nav_pos == "bottom" and not new_top.covers_fullscreen)) then
            -- 切 Tab 重建页面或异步弹出新页（如统计/历史）时挂同帧 post-paint + follow_top 定焦：
            -- 画完新页后若仍存在同位置一级主导航栏，自动将圆环保持在新页激活 Tab 上；否则保持干净隐藏。
            schedulePostPaintRefocus(new_top, false, nil, {
                prefer_primary_nav = true,
                expected_nav_pos = nav_pos,
                follow_top = true,
            })
            return true
        end
        if prev_host and prev_rect and isWidgetInStack(prev_host)
                and (new_top == top_before or (new_top and not new_top.covers_fullscreen)) then
            requestRingDirty(prev_host, prev_rect, prev_all or new_top ~= top_before)
        end
        return true
    end

    if ges_name == "tap" and target.tz and type(target.tz.handler) == "function"
            and (target.from_underlay or target.zone_host == top or type(top.handleEvent) ~= "function") then
        local ok, res = pcall(target.tz.handler, { ges = "tap", pos = pt, time = getNow() })
        if ok and res ~= false then
            return finishActivation()
        end
    end

    local handled = dispatchGestureToHost(top, { ges = ges_name, pos = pt, time = getNow() })
    if ges_name == "hold" and getTopNonToast() == top_before then
        local rel_handled = dispatchGestureToHost(top, { ges = "hold_release", pos = pt, time = getNow() })
        handled = handled or rel_handled
    end

    if handled or getTopNonToast() ~= top_before then
        return finishActivation()
    end

    if type(top.handleEvent) ~= "function" then
        pcall(UIManager.sendEvent, UIManager, Event:new("Gesture", { ges = ges_name, pos = pt, time = getNow() }))
        return finishActivation()
    end
    local w = target.widget
    if ges_name == "tap" and type(w) == "table" then
        if type(w.onTapSelect) == "function" then
            pcall(w.onTapSelect, w)
        elseif type(w.callback) == "function" then
            pcall(w.callback, w)
        end
    elseif ges_name == "hold" and type(w) == "table" and type(w.hold_callback) == "function" then
        pcall(w.hold_callback, w)
    end
    return finishActivation()
end

-- ---------------------------------------------------------------------------
-- 查找当前指针在最新 targets 列表中的索引
-- ---------------------------------------------------------------------------
local function locateCurrentIndex(top, targets)
    if ptr.host ~= top or not ptr.target then
        return nil
    end
    local prev = ptr.target
    for i, t in ipairs(targets) do
        if prev.widget and t.widget == prev.widget and t.gesture_range == prev.gesture_range then
            return i
        end
        if prev.tz and (t.tz == prev.tz or (prev.tz_id and t.tz_id == prev.tz_id and t.zone_host == prev.zone_host)) then
            return i
        end
    end
    local best_i, best_d = nil, Theme.dp(24)
    for i, t in ipairs(targets) do
        local dist = math.abs(t.cx - prev.cx) + math.abs(t.cy - prev.cy)
        if dist < best_d then
            best_d = dist
            best_i = i
        end
    end
    return best_i
end

-- ---------------------------------------------------------------------------
-- 统一入口：由 EventServer 在非书籍阅读正文顶层窗口调用
-- ---------------------------------------------------------------------------
function M.handleRemoteKey(top, btn, gesture)
    if not M.shouldIntercept(top) then
        if ptr.host then
            M.clearPointer()
        end
        return false
    end

    if btn ~= "up" and btn ~= "down" and btn ~= "left" and btn ~= "right" and btn ~= "ok" and btn ~= "back" then
        return false
    end

    -- 模式 A：KOReader 核心顶部菜单（TouchMenu）走原生 FocusManager.FORCED_FOCUS
    local tm = extractTouchMenu(top)
    if tm then
        return handleTouchMenuKey(top, tm, btn, gesture)
    end

    if ptr.host and ptr.host ~= top then
        -- 若正处于 Tab 栏连切锁定态（nav_mode == "bar"），跨窗口切页时保留导航栏锁，绝不自动上屏！
        local keep_bar = (ptr.nav_mode == "bar")
        M.clearPointer(false, keep_bar)
    end

    if btn == "back" then
        local sheet = getStatDetailSheet(top)
        if sheet then
            M.clearPointer()
            sheet:dismiss()
            return true
        end
    end
    if btn == "back" and top.name == "homescreen" and top.covers_fullscreen then
        M.clearPointer(true)
        return false
    end
    local targets = collectTargets(top)
    local cur_idx = locateCurrentIndex(top, targets)
    local rows = groupIntoRows(targets)
    local cur = cur_idx and targets[cur_idx] or nil
    local ri, ci = cur and cur._row_idx or nil, cur and cur._col_idx or nil
    local cur_row = ri and rows[ri] or nil

    -- 严格守护“Tab 栏锁定态”：只要用户横向切完 Tab 后尚未按 ↑ / ↓ 显式上屏，
    -- 若当前页仍带有匹配的一级主导航栏，就自动把逻辑落点稳稳锚定在导航栏当前激活 Tab，绝不意外漂移到正文！
    local primary_nav_row = findPrimaryNavRow(rows, ptr.nav_mode == "bar" and ptr.nav_pos or nil)
        or findPrimaryNavRow(rows)
    if ptr.nav_mode == "bar" then
        if not primary_nav_row then
            -- 已进入无主导航栏的子页面（如排行榜/书籍详情/弹窗），自动解除导航栏锁
            ptr.nav_mode = nil
            ptr.nav_pos = nil
        elseif cur_row and not cur_row.is_primary_nav then
            -- 严禁在 bar 模式下因为旧坐标偏移而误算在正文行上！
            local anchor_tab = detectActivePrimaryNavItem(top, primary_nav_row)
            if anchor_tab then
                cur = anchor_tab
                cur_row = primary_nav_row
                ri, ci = cur._row_idx, cur._col_idx
                for i, t in ipairs(targets) do
                    if t == cur then cur_idx = i; break end
                end
            end
        end
    end

    -- A touch-only paginated sheet consumes one horizontal press per swipe,
    -- including the first press and the two ends of the page range.
    local page_area = targets.swipe_page
    if page_area and (not stats_tab_slots[top] or ptr.nav_mode == "content") and (btn == "left" or btn == "right")
            and not (cur_row and cur_row.is_primary_nav)
            and not (cur and cur.swipe_anc == page_area and #cur_row.items > 1) then
        local d = page_area.dimen
        local swipe = { ges = "swipe", direction = btn == "right" and "west" or "east",
            pos = Geom:new{ x = d.x + math.floor(d.w / 2), y = d.y + math.floor(d.h / 2) },
            time = getNow(), distance = math.floor(d.w / 2) }
        local ok = pcall(page_area.onSwipePage, page_area, nil, swipe)
        if ok then
            M.clearPointer()
            if stats_tab_slots[top] then ptr.nav_mode = "content" end
            return true
        end
    end

    -- 逐级返回（Hierarchical Back）：
    --   1) 自身声明了 onBack / key_events.Back 的多层级页面（如排行榜/分类子栈）：放行交由窗口自身逐层退栈；
    --   2) 带有一级主导航栏的页面（底部多图标主菜单 / 顶部紧密等宽分段主菜单）：
    --      * 圆环在正文/顶栏（nav_mode ~= "bar"），或非主宿主插件当前无焦点时 -> 先退回一级导航栏锁定态（绝不直接踢出插件！）；
    --      * 已在一级导航栏锁定态再按 Back -> 主宿主收起圆环；非主宿主插件放行关闭本层返回上一级；
    --   3) 普通二级单层子页/弹窗（无一级主导航栏） -> 收起圆环放行，仅关闭这唯一一层返回上一页。
    if btn == "back" then
        local has_own_back = (type(top.onBack) == "function")
            or (type(top.key_events) == "table" and top.key_events.Back ~= nil)
        if has_own_back then
            M.clearPointer(true)
            return false
        end
        if primary_nav_row then
            local on_primary_nav = (ptr.nav_mode == "bar") or (cur_row ~= nil and cur_row.is_primary_nav == true)
            if not on_primary_nav and (cur_idx ~= nil or not isMainHostWidget(top)) then
                local nav_item = detectActivePrimaryNavItem(top, primary_nav_row)
                if nav_item then
                    ptr.nav_mode = "bar"
                    ptr.nav_pos = primary_nav_row.primary_nav_pos
                    ptr.preferred_x = nav_item.cx
                    setPointerTarget(top, nav_item)
                    return true
                end
            end
            if on_primary_nav and isMainHostWidget(top) then
                M.clearPointer()
                return true
            end
        end
        -- 即将放行 Back 给窗口自身/EventServer 关闭顶层窗口：务必传 skip_dirty=true，
        -- 绝不给即将销毁释放资源的窗口（如 Weink Home:onCloseWidget）发 setDirty 导致同帧重绘空 _bb 闪退！
        M.clearPointer(true)
        return false
    end

    -- 显式上屏辅助函数：由用户主动按 ↑ / ↓（或在已激活 Tab 按 OK）触发，正式解除 Tab 栏锁进入正文浏览
    local function enterContentArea(from_bottom_up)
        local content_idx = pickInitialTargetIndex(targets, from_bottom_up == true, nil, { top = top, prefer_content = true })
        if content_idx and targets[content_idx] then
            ptr.nav_mode = "content"
            ptr.nav_pos = nil
            ptr.preferred_x = targets[content_idx].cx
            setPointerTarget(top, targets[content_idx])
            return true
        end
        return false
    end

    -- OK 键
    if btn == "ok" then
        if gesture == "long" then
            if cur then
                return activateTarget(top, cur, "long", nil)
            end
            return false
        end
        if cur then
            -- 若当前停在可直切分页栏的“已激活原生分页”上，按 OK 显式上屏落到当前页正文第 1 项；
            -- 若停在自定义快捷方式/动作图标（如微信读书/电源）上，则正常点击触发打开，且不强行把旧底栏锁带入新打开的插件/弹窗！
            local keep_nav_pos = nil
            if cur_row and cur_row.is_primary_nav then
                local nav_items = getPrimaryNavItems(cur_row)
                local nav_ci = nil
                for k, it in ipairs(nav_items) do
                    if it == cur then nav_ci = k; break end
                end
                if nav_ci and isInstantSwitchSlot(top, cur_row, nav_ci) then
                    local active_it = detectActivePrimaryNavItem(top, cur_row)
                    if active_it == cur and enterContentArea(false) then
                        return true
                    end
                    keep_nav_pos = cur_row.primary_nav_pos
                elseif not (cur_row.primary_nav_pos == "bottom" and getNavSlotMeta(top, cur_row) ~= nil) then
                    keep_nav_pos = cur_row.primary_nav_pos
                end
            end
            return activateTarget(top, cur, "click", keep_nav_pos)
        end
        local init_idx = pickInitialTargetIndex(targets, false, nil, { top = top })
        if init_idx and targets[init_idx] then
            ptr.preferred_x = targets[init_idx].cx
            setPointerTarget(top, targets[init_idx])
            return true
        end
        return false
    end

    -- 方向键（↑ / ↓ / ← / →）
    if #targets == 0 then
        if btn == "right" or btn == "down" then
            return tryStandardPageTurn(top, 1) or tryNativeSwipe(top, nil, 1, 0)
        elseif btn == "left" or btn == "up" then
            return tryStandardPageTurn(top, -1) or tryNativeSwipe(top, nil, -1, 0)
        end
        return false
    end

    -- 统一执行一级导航栏的“原生分页直切 / 自定义快捷方式停驻待 OK”切换（始终保持 nav_mode = "bar" 绝不自动上屏！）
    local function stepPrimaryNav(nav_row, from_ci, step_dx)
        local nav_items = getPrimaryNavItems(nav_row)
        if #nav_items <= 1 then
            return false
        end
        local next_ci = ((from_ci - 1 + step_dx + #nav_items) % #nav_items) + 1
        local next_tab = nav_items[next_ci]
        if not next_tab then
            return false
        end
        local next_slot_pos = getNavItemSlotPos(next_tab, next_ci)
        local bar_meta = getNavSlotMeta(top, nav_row)
        local is_inplace_overlay = (nav_row.primary_nav_pos == "bottom")
            and (bar_meta ~= nil)
            and (not top.covers_fullscreen)
            and (not isMainHostWidget(top))
            and (top._navbar_bar == nil)
        ptr.nav_mode = "bar"
        ptr.nav_pos = nav_row.primary_nav_pos

        local function parkOnRevealedHost(slot_pos, fallback_idx)
            local revealed = getTopNonToast()
            if not revealed or not M.shouldIntercept(revealed) then
                return false
            end
            local rev_targets = collectTargets(revealed)
            local rev_rows = groupIntoRows(rev_targets)
            local rev_nav = findPrimaryNavRow(rev_rows, "bottom")
            if rev_nav then
                local rev_items = getPrimaryNavItems(rev_nav)
                local picked = nil
                for idx, it in ipairs(rev_items) do
                    if getNavItemSlotPos(it, idx) == slot_pos then
                        picked = it
                        break
                    end
                end
                picked = picked or rev_items[fallback_idx] or rev_items[1]
                if picked then
                    ptr.nav_mode = "bar"
                    ptr.nav_pos = "bottom"
                    ptr.preferred_x = picked.cx
                    setPointerTarget(revealed, picked)
                    return true
                end
            end
            return false
        end

        if isInstantSwitchSlot(top, nav_row, next_ci) then
            local target_id = bar_meta and bar_meta.by_pos and bar_meta.by_pos[next_slot_pos] or nil
            -- 若刚好退回当前已激活的原生分页（例如从微信读书图标按 ← 退回当前主页），只把圆环移回去，免去多余重刷！
            if target_id and bar_meta and bar_meta.active_id == target_id then
                ptr.preferred_x = next_tab.cx
                setPointerTarget(top, next_tab)
                return true
            end
            -- 若当前处于统计等原位非全屏弹层：先关掉弹层；若露出的下层页面恰好就是目标原生分页（如统计按 ← 回历史），
            -- 直接停驻其底栏图标免去多余重建；否则再点击切换目标分页！
            if is_inplace_overlay and isWidgetInStack(top) then
                M.clearPointer(true, true)
                pcall(UIManager.close, UIManager, top)
                local revealed = getTopNonToast()
                local rev_meta = revealed and resolveBottomBarMeta(revealed) or nil
                if target_id and rev_meta and rev_meta.active_id == target_id then
                    if parkOnRevealedHost(next_slot_pos, next_ci) then
                        return true
                    end
                end
                return activateTarget(revealed or top, next_tab, "click", nav_row.primary_nav_pos, false)
            end
            local close_overlay = (nav_row.primary_nav_pos == "bottom") and (bar_meta ~= nil)
            return activateTarget(top, next_tab, "click", nav_row.primary_nav_pos, close_overlay)
        end
        -- 自定义快捷方式 / 系统动作（如微信读书、电源）：仅将圆环停驻在该图标上等待按 OK 进入，绝不路过误触发！
        ptr.preferred_x = next_tab.cx
        setPointerTarget(top, next_tab)
        return true
    end

    -- 首次按方向键（或处于 Tab 栏锁定态但新页刚切完尚未拿到 cur_idx）：
    --   * 带智能主导航栏的页面：
    --     - ← / →：永远锁在 Tab 栏内连续切换（原生分页直切，自定义快捷方式/电源停驻待 OK），绝不自动上屏！
    --     - ↓：显式上屏进入当前页正文第 1 行第 1 项；
    --     - ↑：若底栏在底部，显式上屏进入底栏上方最末一行正文；若顶栏在顶部，定位于当前激活顶栏 Tab。
    --   * 无元信息的未知底栏：首次唤醒落在底栏并进入 bar 态，安全选图标后 OK 进入；
    --   * 无一级主导航栏的子页/弹窗：直落正文第 1 项（content 态）。
    if not cur_idx then
        local has_smart_switch = primary_nav_row
            and (primary_nav_row.instant_tab_nav or getNavSlotMeta(top, primary_nav_row) ~= nil)
        if has_smart_switch then
            if btn == "left" or btn == "right" then
                local items = getPrimaryNavItems(primary_nav_row)
                if #items > 1 then
                    local active_it = detectActivePrimaryNavItem(top, primary_nav_row)
                    local active_ci = 1
                    for k, it in ipairs(items) do
                        if it == active_it then
                            active_ci = k
                            break
                        end
                    end
                    return stepPrimaryNav(primary_nav_row, active_ci, (btn == "right") and 1 or -1)
                end
            elseif btn == "down" then
                if enterContentArea(false) then
                    return true
                end
            elseif btn == "up" and primary_nav_row.primary_nav_pos == "bottom" then
                if enterContentArea(true) then
                    return true
                end
            end
        end

        local init_idx = pickInitialTargetIndex(targets, btn == "up", nil, { top = top })
        if init_idx and targets[init_idx] then
            local init_row = targets[init_idx]._row_idx and rows[targets[init_idx]._row_idx] or nil
            if init_row and init_row.is_primary_nav then
                ptr.nav_mode = "bar"
                ptr.nav_pos = init_row.primary_nav_pos
            else
                ptr.nav_mode = "content"
                ptr.nav_pos = nil
            end
            ptr.preferred_x = targets[init_idx].cx
            setPointerTarget(top, targets[init_idx])
            return true
        end
        return false
    end

    local dx, dy = 0, 0
    if btn == "up" then dy = -1
    elseif btn == "down" then dy = 1
    elseif btn == "left" then dx = -1
    elseif btn == "right" then dx = 1
    end

    if cur_row then
        local is_content_row = (not cur_row.is_primary_nav) and (not cur_row.is_edge_nav)
            and (not cur_row.is_top_chrome) and (not cur_row.is_pager_bar)
        if dx ~= 0 then
            -- 一级主导航栏（页内即时分页 Tab 栏 / 带元信息的底部混合导航栏）：
            -- 只要还在一级导航栏，按 ← / → 永远在这一排 Tab 内连续切换，绝不自动上屏！
            if cur_row.instant_tab_nav or getNavSlotMeta(top, cur_row) ~= nil then
                local nav_items = getPrimaryNavItems(cur_row)
                if #nav_items > 1 then
                    local nav_ci = nil
                    for k, it in ipairs(nav_items) do
                        if it == cur then
                            nav_ci = k
                            break
                        end
                    end
                    if nav_ci then
                        return stepPrimaryNav(cur_row, nav_ci, dx)
                    end
                end
            end

            local next_item = horizontalNeighbor(targets, rows, cur, dx)
            if next_item then
                ptr.preferred_x = next_item.cx
                setPointerTarget(top, next_item)
                return true
            end
            -- In a dialog, exhaust the visible controls before paging or wrapping.
            -- Right from a row end continues at the first control on the next row.
            if isModalDialogWindow(top) and not primary_nav_row and not cur.h_scroll then
                local next_row = rows[ri + dx]
                if next_row then
                    local items = next_row.items
                    local item = items[dx > 0 and 1 or #items]
                    ptr.preferred_x = item.cx
                    setPointerTarget(top, item)
                    return true
                end
            end
            -- 到达本行左右边缘：正文内容行依次尝试横向滚动 -> 标准分页器 -> 原生横向 Swipe；
            -- 注意：若页面已存在独立一级主导航栏（如顶部/底部主 Tab 栏），正文区横向边缘仅允许局部模块滑屏，
            -- 绝不向整个顶层窗口盲发整屏 Swipe 越层切走一级 Tab！
            if is_content_row then
                if cur.h_scroll and tryHorizontalScroll(top, cur, dx) then
                    return true
                end
                if tryStandardPageTurn(top, dx) then
                    return true
                end
                local has_primary_nav = primary_nav_row ~= nil
                if tryNativeSwipe(top, cur, dx, 0, has_primary_nav) then
                    return true
                end
            end
            if #cur_row.items > 1 then
                local wrap_item = (dx > 0) and cur_row.items[1] or cur_row.items[#cur_row.items]
                ptr.preferred_x = wrap_item.cx
                setPointerTarget(top, wrap_item)
                return true
            end
            return true
        else
            -- 规则铁律：「横向切换 Tab 之后，上下键显式上屏！」
            --   * 一级主导航栏按 ↓ -> 显式上屏直达正文主内容第 1 行第 1 项；
            --   * 底部一级主导航栏按 ↑ -> 显式上屏进入正文最后一行内容（自动跳过页脚翻页条）；
            --   * 顶部一级主导航栏按 ↑ -> 稳停顶栏（已在最顶）。
            if cur_row.is_primary_nav then
                if dy > 0 then
                    if enterContentArea(false) then
                        return true
                    end
                elseif dy < 0 then
                    if cur_row.primary_nav_pos == "top" then
                        return true
                    elseif cur_row.primary_nav_pos == "bottom" then
                        if enterContentArea(true) then
                            return true
                        end
                    end
                end
            end

            -- 上下键：严格只切到紧邻上一行 / 下一行，并在滚动容器边界优先滚屏露出更多内容
            local target_row = rows[ri + dy]
            if cur.v_scroll then
                local next_in_same_scroll = false
                if target_row then
                    for _, it in ipairs(target_row.items) do
                        if it.v_scroll == cur.v_scroll then
                            next_in_same_scroll = true
                            break
                        end
                    end
                end
                if not next_in_same_scroll and tryVerticalScroll(top, cur, dy) then
                    return true
                end
            end
            if target_row then
                local next_item
                if target_row.instant_tab_nav or (target_row.is_primary_nav and getNavSlotMeta(top, target_row) ~= nil) then
                    next_item = detectActivePrimaryNavItem(top, target_row)
                end
                if not next_item then
                    local anchor_x = ptr.preferred_x or cur.cx
                    next_item = pickBestInRow(target_row, cur, anchor_x)
                end
                if next_item then
                    if target_row.is_primary_nav then
                        ptr.nav_mode = "bar"
                        ptr.nav_pos = target_row.primary_nav_pos
                    else
                        ptr.nav_mode = "content"
                        ptr.nav_pos = nil
                    end
                    if #target_row.items > 1 then
                        ptr.preferred_x = next_item.cx
                    elseif ptr.preferred_x == nil then
                        ptr.preferred_x = cur.cx
                    end
                    setPointerTarget(top, next_item)
                    return true
                end
            end
            if is_content_row then
                if tryVerticalScroll(top, cur, dy) then
                    return true
                end
                if tryStandardPageTurn(top, dy) then
                    return true
                end
                if tryNativeSwipe(top, cur, 0, dy) then
                    return true
                end
            end
            return true
        end
    end

    return true
end

-- 暴露给单元测试使用
M._collectTargets = collectTargets
M._groupIntoRows = groupIntoRows
M._getPointerState = function() return ptr end
M._getSpatialState = function() return ptr end

return M
