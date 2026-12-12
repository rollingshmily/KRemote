-- Weink 风格圆角轻弹窗（支持分页、触控点击、遥控器方向键焦点高亮）

local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FocusManager = require("ui/widget/focusmanager")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Refresh = require("kremote_lib/ui_refresh")
local Theme = require("kremote_lib/ui_theme")
local Widgets = require("kremote_lib/ui_widgets")

local M = {}

local PER_PAGE = 7

function M.topWindow()
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local widget = stack[i].widget
        if widget and not widget.toast then return widget end
    end
end

-- KOReader inserts a normal window below every modal, even if shown later.
-- Stay on the parent's layer. Keep normal flows normal so native children
-- (e.g. TextViewer's Find dialog) can open above them as well.
function M.showWindow(widget)
    local parent = M.topWindow()
    if parent and parent.modal then widget.modal = true end
    UIManager:show(widget)
end

-- A remote shortcut can start over an existing modal. TextViewer's own
-- search input is always non-modal. Adapt only these instances, keeping
-- KOReader's matching, scrolling and next-match handling.
local function findInModal(viewer)
    local editor
    local function search(next_match)
        viewer._find_next = next_match
        viewer:findCallback(editor)
    end
    editor = require("ui/widget/inputdialog"):new{
        title = "查找文字", input = viewer.search_value or "", modal = true,
        buttons = {{
            { text = "取消", id = "close", callback = function() UIManager:close(editor) end },
            { text = "从头查找", callback = function() search(false) end },
            { text = "查找下一个", is_enter_default = true, callback = function() search(true) end },
        }},
    }
    if viewer.is_txt then
        editor:addWidget(require("ui/widget/checkbutton"):new{
            text = "区分大小写", parent = editor, checked = viewer.case_sensitive,
            callback = function() viewer.case_sensitive = not viewer.case_sensitive end,
        })
    end
    UIManager:show(editor)
    editor:onShowKeyboard(true)
end

function M.showText(options)
    local viewer = require("ui/widget/textviewer"):new(options)
    M.showWindow(viewer)
    if viewer.modal and viewer.findCallback then viewer.findDialog = findInModal end
end

local function rectOutside(pos, rect)
    if not pos or not rect or not rect.x or not rect.y or not rect.w or not rect.h or rect.w <= 0 or rect.h <= 0 then
        return false
    end
    return pos.x < rect.x or pos.x > (rect.x + rect.w) or pos.y < rect.y or pos.y > (rect.y + rect.h)
end

local function unionRect(a, b, fallback)
    if a and a.w and a.w > 0 and b and b.w and b.w > 0 then
        local x0 = math.min(a.x or 0, b.x or 0)
        local y0 = math.min(a.y or 0, b.y or 0)
        local x1 = math.max((a.x or 0) + a.w, (b.x or 0) + b.w)
        local y1 = math.max((a.y or 0) + a.h, (b.y or 0) + b.h)
        return Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
    end
    if a and a.w and a.w > 0 then return a end
    if b and b.w and b.w > 0 then return b end
    return fallback
end

local function wrappedText(value, size, bold, color, width)
    if TextBoxWidget then
        return TextBoxWidget:new{
            text = value or "",
            face = Theme.face(size),
            bold = bold == true,
            width = width,
            alignment = "left",
            fgcolor = color or Theme.color.ink,
            bgcolor = Theme.color.paper,
        }
    end
    return Widgets.label(value, size, bold, color, width)
end

local function rowButton(width, label_text, active, focused, callback)
    local height = Theme.dp(42)
    local border = (focused or active) and math.max(2, Theme.dp(1.5)) or math.max(1, Theme.dp(1))
    local fill = focused and Theme.color.ink or (active and Theme.color.tint or Theme.color.paper)
    local fg = focused and Theme.color.paper or Theme.color.ink
    local border_col = (focused or active) and Theme.color.ink or Theme.color.hair
    local prefix = active and "◉  " or (focused and "▸  " or "○  ")
    local lbl = Widgets.label(prefix .. tostring(label_text or ""), 14, (active or focused) == true, fg,
        math.max(24, width - Theme.dp(24)))

    local inner_row = HorizontalGroup:new{
        align = "center",
        Widgets.hspace(12),
        lbl,
        HorizontalSpan:new{ width = math.max(0, width - 2 * border - Theme.dp(12) - lbl:getSize().w) },
    }

    local frame_opts = {
        padding = 0,
        margin = 0,
        bordersize = border,
        color = border_col,
        radius = Theme.dp(Theme.RADIUS.control),
        background = fill,
        CenterContainer:new{
            dimen = Geom:new{
                w = math.max(1, width - 2 * border),
                h = math.max(1, height - 2 * border),
            },
            inner_row,
        },
    }
    local frame = (focused or active) and FrameContainer:new(frame_opts) or Widgets.eink_hair_frame(frame_opts)

    local cell = Widgets.tap_cell(width, height, callback, "dialog_opt")
    cell[1] = frame
    function cell:onFocus()
        frame.background = Theme.color.focus
        UIManager:setDirty(self, "ui")
        return true
    end
    function cell:onUnfocus()
        frame.background = fill
        UIManager:setDirty(self, "ui")
        return true
    end
    return cell
end

local ChoiceDialog = FocusManager:extend{
    modal = true,
    page = 1,
}

function ChoiceDialog:init()
    self.closed = false
    self.page = self.page or 1
    local options = self.options or {}
    if not self.cursor_idx then
        self.cursor_idx = 1
        for i, opt in ipairs(options) do
            if opt.active == true then
                self.cursor_idx = i
                break
            end
        end
    end
    local per_page = self:effectivePerPage()
    if #options > 0 and self.cursor_idx >= 1 and self.cursor_idx <= #options then
        self.page = math.floor((self.cursor_idx - 1) / per_page) + 1
    end
    self.key_events = {
        DismissChoice = { { "Back" }, { "Esc" } },
    }
    if not Device.isTouchDevice or Device:isTouchDevice() then
        local full_range = Geom:new{ x = 0, y = 0, w = Theme.screenWidth(), h = Theme.screenHeight() }
        self.ges_events = {
            Swipe = {
                GestureRange:new{
                    ges = "swipe",
                    range = full_range,
                },
            },
            TapClose = {
                GestureRange:new{
                    ges = "tap",
                    range = full_range,
                },
            },
        }
    end
    self:rebuild()
end

function ChoiceDialog:effectivePerPage()
    local per_page = self.per_page or PER_PAGE
    if Theme.screenHeight() < Theme.dp(720) then
        per_page = math.min(per_page, 4)
    end
    return per_page
end

function ChoiceDialog:rebuild()
    local sw = Theme.screenWidth()
    local sh = Theme.screenHeight()
    local margin = Theme.dp(24)
    local width = math.min(sw - 2 * margin, Theme.dp(420))
    local pad = Theme.dp(20)
    local inner = math.max(120, width - 2 * pad)

    local options = self.options or {}
    local total = #options
    local per_page = self:effectivePerPage()
    local total_pages = math.max(1, math.ceil(total / per_page))
    if self.page > total_pages then self.page = total_pages end
    if self.page < 1 then self.page = 1 end
    if total > 0 then
        if not self.cursor_idx or self.cursor_idx < 1 or self.cursor_idx > total then
            self.cursor_idx = (self.page - 1) * per_page + 1
        end
    end

    local body = VerticalGroup:new{ align = "left" }
    body[#body + 1] = HorizontalSpan:new{ width = inner }

    if self.title then
        if total_pages > 1 then
            local pager = HorizontalGroup:new{
                align = "center",
                Widgets.pill_button{
                    id = "dlg_prev",
                    text = "<",
                    size = 12,
                    width = Theme.dp(28),
                    height = Theme.dp(28),
                    callback = function() self:turnPage(-1) end,
                },
                Widgets.hspace(4),
                Widgets.label(string.format("%d/%d", self.page, total_pages), 12, true, Theme.color.ink),
                Widgets.hspace(4),
                Widgets.pill_button{
                    id = "dlg_next",
                    text = ">",
                    size = 12,
                    width = Theme.dp(28),
                    height = Theme.dp(28),
                    callback = function() self:turnPage(1) end,
                },
            }
            local title_w = math.max(80, inner - pager:getSize().w - Theme.dp(8))
            body[#body + 1] = Widgets.row_pair(inner, Widgets.label(self.title, 17, true, Theme.color.ink, title_w), pager, "center")
        else
            body[#body + 1] = wrappedText(self.title, 17, true, Theme.color.ink, inner)
        end
    end

    if self.subtitle and self.subtitle ~= "" then
        body[#body + 1] = VerticalSpan:new{ width = Theme.dp(5) }
        body[#body + 1] = wrappedText(self.subtitle, 12, false, Theme.color.muted, inner)
    end

    local focus = {}
    if total > 0 then
        body[#body + 1] = VerticalSpan:new{ width = Theme.dp(10) }
        local start_i = (self.page - 1) * per_page + 1
        local end_i = math.min(total, start_i + per_page - 1)
        for idx = start_i, end_i do
            if idx > start_i then
                body[#body + 1] = VerticalSpan:new{ width = Theme.dp(6) }
            end
            local opt = options[idx]
            local is_focused = (self.cursor_idx == idx)
            local cell = rowButton(inner, opt.text, opt.active == true, is_focused, function()
                self:activateOption(idx)
            end)
            body[#body + 1] = cell
            focus[#focus + 1] = { cell }
        end
    end

    body[#body + 1] = VerticalSpan:new{ width = Theme.dp(12) }
    local cancel_btn = Widgets.pill_button{
        id = "dlg_cancel",
        text = self.cancel_text or "取消",
        style = "default",
        size = 13,
        width = inner,
        height = Theme.dp(40),
        callback = function()
            self:onDismissChoice()
        end,
    }
    body[#body + 1] = cancel_btn
    focus[#focus + 1] = { cancel_btn }

    self.layout = focus
    local border = math.max(1, Theme.dp(1.5))
    local card = FrameContainer:new{
        padding = math.max(0, pad - border),
        margin = 0,
        bordersize = border,
        color = Theme.color.ink,
        radius = Theme.dp(Theme.RADIUS.modal),
        background = Theme.color.paper,
        body,
    }
    self._card = card
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }
    self[1] = CenterContainer:new{
        dimen = self.dimen,
        card,
    }
end

function ChoiceDialog:repaintCard(prev_card_dimen, page_changed)
    if page_changed then
        -- Repaint underlying parent panel + new card over the union of old & new card rects
        -- so shrinking from a full page to a 1-item page never leaves the previous card etched behind!
        UIManager:setDirty("all", function()
            local cur = self._card and self._card.dimen
            return "ui", unionRect(prev_card_dimen, cur, self.dimen)
        end)
    else
        UIManager:setDirty(self, function()
            local cur = self._card and self._card.dimen
            return "ui", (cur and cur.w and cur.w > 0) and cur or self.dimen
        end)
    end
end

function ChoiceDialog:turnPage(delta)
    local total = #(self.options or {})
    local per_page = self:effectivePerPage()
    local total_pages = math.max(1, math.ceil(total / per_page))
    local next_p = self.page + delta
    if next_p < 1 or next_p > total_pages then
        return false
    end
    local prev_dim = self._card and self._card.dimen and Geom:new{
        x = self._card.dimen.x, y = self._card.dimen.y,
        w = self._card.dimen.w, h = self._card.dimen.h,
    } or nil
    self.page = next_p
    if total > 0 then
        self.cursor_idx = math.min(total, (self.page - 1) * per_page + 1)
    end
    self:rebuild()
    self:repaintCard(prev_dim, true)
    return true
end

function ChoiceDialog:moveCursor(delta)
    local options = self.options or {}
    local total = #options
    if total == 0 then
        return false
    end
    local next_idx = (self.cursor_idx or 1) + delta
    if next_idx < 1 then
        next_idx = total
    elseif next_idx > total then
        next_idx = 1
    end
    local prev_page = self.page
    local prev_dim = self._card and self._card.dimen and Geom:new{
        x = self._card.dimen.x, y = self._card.dimen.y,
        w = self._card.dimen.w, h = self._card.dimen.h,
    } or nil
    self.cursor_idx = next_idx
    local per_page = self:effectivePerPage()
    self.page = math.floor((next_idx - 1) / per_page) + 1
    self:rebuild()
    self:repaintCard(prev_dim, self.page ~= prev_page)
    return true
end

function ChoiceDialog:activateOption(idx)
    local opt = self.options[idx]
    self.cursor_idx = idx
    if not (opt and opt.keep_open) then self:close() end
    if opt and opt.callback then
        opt.callback()
    end
    return true
end

function ChoiceDialog:onRemoteKey(btn, gesture)
    if self.closed or gesture == "double" then
        return false
    end
    if btn == "up" then
        return self:moveCursor(-1)
    elseif btn == "down" then
        return self:moveCursor(1)
    elseif btn == "left" then
        if not self:turnPage(-1) then
            return self:moveCursor(-1)
        end
        return true
    elseif btn == "right" then
        if not self:turnPage(1) then
            return self:moveCursor(1)
        end
        return true
    elseif btn == "ok" and gesture == "click" then
        return self:activateOption(self.cursor_idx or 1)
    elseif btn == "back" then
        self:onDismissChoice()
        return true
    end
    return false
end

function ChoiceDialog:onSwipe(_, ges)
    if self.closed or not ges then
        return false
    end
    if ges.direction == "west" then
        return self:turnPage(1)
    elseif ges.direction == "east" then
        return self:turnPage(-1)
    end
    return false
end

function ChoiceDialog:onTapClose(_, ges)
    if self.closed or not ges or not ges.pos then
        return false
    end
    if rectOutside(ges.pos, self._card and self._card.dimen) then
        self:onDismissChoice()
    end
    return true
end

function ChoiceDialog:onShow()
    UIManager:setDirty(self, function()
        local area = self._card and self._card.dimen
        return "ui", (area and area.w and area.w > 0) and area or self.dimen
    end)
    return true
end

function ChoiceDialog:onCloseWidget()
    self.closed = true
    Refresh.on_close_floating(self._card and self._card.dimen, self.dimen)
end

function ChoiceDialog:onDismissChoice()
    if self.closed then return true end
    self:close()
    if self.on_cancel then self.on_cancel() end
    return true
end

function ChoiceDialog:close()
    if self.closed then
        return
    end
    self.closed = true
    UIManager:close(self)
    if self.on_close then
        self.on_close()
    end
end

local CategoryGrid = ChoiceDialog:extend{}

function CategoryGrid:rebuild()
    local width = math.min(Theme.screenWidth() - Theme.dp(32), Theme.dp(474))
    local pad = Theme.dp(16)
    local border = math.max(1, Theme.dp(1))
    local inner = width - 2 * (pad + border)
    local gap = Theme.dp(8)
    local tile_width = math.floor((inner - gap) / 2)
    local compact = Theme.screenHeight() < Theme.dp(600)
    local body = VerticalGroup:new{
        align = "left",
        Widgets.label(self.title, 20, true, Theme.color.ink, inner),
        Widgets.vspace(4),
        Widgets.label(self.subtitle, 13, false, Theme.color.ink_soft, inner),
        Widgets.vspace(compact and 6 or 13),
        Widgets.hairline(inner),
    }
    local layout = {}
    local function tile(index)
        local opt = self.options[index]
        local focused = index == self.cursor_idx
        local fg = focused and Theme.color.paper or Theme.color.ink
        local text_width = tile_width - 2 * (Theme.dp(10) + border)
        local content = VerticalGroup:new{
            align = "left",
            Widgets.label(opt.text, 16, true, fg, text_width),
            Widgets.vspace(4),
            Widgets.label(opt.hint, 11, false, focused and fg or Theme.color.ink_soft, text_width),
        }
        local card = Widgets.card(tile_width, content, {
            pad_h = Theme.dp(10), pad_v = Theme.dp(compact and 5 or 11),
            solid_border = true, border_color = (focused or opt.active) and Theme.color.ink or Theme.color.hair,
            background = focused and Theme.color.ink or Theme.color.paper,
        })
        local cell = Widgets.tap_cell(tile_width, card:getSize().h, function()
            self:activateOption(index)
        end, "map_category:" .. index)
        cell[1] = card
        return cell
    end
    for i = 1, #self.options, 2 do
        local left, right = tile(i), tile(i + 1)
        body[#body + 1] = Widgets.vspace(7)
        body[#body + 1] = HorizontalGroup:new{ left, Widgets.hspace(8), right }
        layout[#layout + 1] = { left, right }
    end
    local last = #self.options
    local function footer(index, text, id)
        return Widgets.pill_button{
            text = text, id = id, size = 12, height = Theme.dp(32),
            style = self.cursor_idx == index and "solid" or "default",
            callback = function() self:activateOption(index) end,
        }
    end
    local buttons = {}
    if self.on_unbind then buttons[1] = footer(last + 1, "解除绑定", "map_unbind") end
    local cancel = footer(last + #buttons + 1, "取消", "dlg_cancel")
    buttons[#buttons + 1] = cancel
    body[#body + 1] = Widgets.vspace(11)
    local left = self.on_unbind and buttons[1] or HorizontalSpan:new{ width = 0 }
    body[#body + 1] = Widgets.row_pair(inner, left, cancel, "center")
    layout[#layout + 1] = buttons
    self.layout = layout
    self._card = Widgets.card(width, body, {
        pad_h = pad, pad_v = Theme.dp(compact and 8 or 18), radius = Theme.dp(12),
        solid_border = true, border_color = Theme.color.ink,
    })
    self.dimen = Geom:new{ x = 0, y = 0, w = Theme.screenWidth(), h = Theme.screenHeight() }
    self[1] = CenterContainer:new{ dimen = self.dimen, self._card }
end

function CategoryGrid:activateOption(index)
    if index <= #self.options then
        return ChoiceDialog.activateOption(self, index)
    end
    self:close()
    if self.on_unbind and index == #self.options + 1 then self.on_unbind() end
    return true
end

function CategoryGrid:onRemoteKey(btn, gesture)
    if self.closed or gesture == "double" then return false end
    local idx = self.cursor_idx
    local last = #self.options + (self.on_unbind and 2 or 1)
    local dest = idx
    if btn == "up" then
        if idx > 2 then
            dest = idx - 2
            if idx == last and not self.on_unbind then dest = self.footer_origin or #self.options end
        end
    elseif btn == "down" then
        if idx <= #self.options then
            dest = math.min(last, idx + 2)
            if dest > #self.options then self.footer_origin = idx end
        end
    elseif btn == "left" then
        if idx % 2 == 0 then dest = idx - 1 end
    elseif btn == "right" then
        if idx % 2 == 1 and idx < last then dest = idx + 1 end
    else
        return ChoiceDialog.onRemoteKey(self, btn, gesture)
    end
    if dest ~= idx then
        self.cursor_idx = dest
        self:rebuild()
        self:repaintCard(nil, false)
    end
    return true
end

-- All categories are visible together, including on landscape screens.
function CategoryGrid:onSwipe() return true end

function M.showCategories(options)
    local grid = CategoryGrid:new(options)
    UIManager:show(grid)
    return grid
end

function M.show(options)
    local dlg = ChoiceDialog:new{
        title = options.title,
        subtitle = options.subtitle,
        options = options.options or {},
        cancel_text = options.cancel_text,
        per_page = options.per_page,
        cursor_idx = options.cursor_idx,
        on_close = options.on_close,
        on_cancel = options.on_cancel,
    }
    UIManager:show(dlg)
    return dlg
end

return M
