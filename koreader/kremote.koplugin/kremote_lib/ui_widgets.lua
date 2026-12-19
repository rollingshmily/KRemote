-- KRemote 墨水屏基础 UI 组件库（借鉴 Weink 1-bit 半色调细线 + 精准 tap_cell）
--
-- 所有可点击组件均基于 tap_cell 构建并在 paintTo() 内实时更新绝对坐标，
-- 确保嵌套于任意容器布局中触摸热区 100% 准确。

local CenterContainer = require("ui/widget/container/centercontainer")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local TextWidget = require("ui/widget/textwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local ok_bidi, BD = pcall(require, "ui/bidi")
local ok_bit, bit = pcall(require, "bit")

local Theme = require("kremote_lib/ui_theme")

local band, bor, lshift, rshift
if ok_bit and type(bit) == "table" and bit.band then
    band = bit.band
    bor = bit.bor
    lshift = bit.lshift
    rshift = bit.rshift
else
    -- Pure Lua 5.1 fallback for non-LuaJIT environments
    band = function(a, b)
        local res, p = 0, 1
        a, b = math.floor(a), math.floor(b)
        while a > 0 and b > 0 do
            local ra, rb = a % 2, b % 2
            if ra == 1 and rb == 1 then
                res = res + p
            end
            a = math.floor(a / 2)
            b = math.floor(b / 2)
            p = p * 2
        end
        return res
    end
    bor = function(a, b)
        local res, p = 0, 1
        a, b = math.floor(a), math.floor(b)
        while a > 0 or b > 0 do
            local ra, rb = a % 2, b % 2
            if ra == 1 or rb == 1 then
                res = res + p
            end
            a = math.floor(a / 2)
            b = math.floor(b / 2)
            p = p * 2
        end
        return res
    end
    lshift = function(a, n)
        return math.floor(a) * (2 ^ n)
    end
    rshift = function(a, n)
        return math.floor(math.floor(a) / (2 ^ n))
    end
end

local Widgets = {}

function Widgets.label(text, sp, bold, color, max_width, style)
    return TextWidget:new{
        text = text or "",
        face = Theme.face(sp or 14, style),
        bold = (bold == true),
        fgcolor = color or Theme.color.ink,
        max_width = max_width,
    }
end

function Widgets.hspace(dp_val)
    return HorizontalSpan:new{ width = Theme.dp(dp_val) }
end

function Widgets.vspace(dp_val)
    return VerticalSpan:new{ width = Theme.dp(dp_val) }
end

function Widgets.battery_badge(level)
    local pct = math.max(0, math.min(100, math.floor(tonumber(level) or 0)))
    -- Use a consistent bold numeral face and a fixed silhouette at every level.
    local digits = TextWidget:new{
        text = tostring(pct),
        face = Font:getFace("tfont", pct == 100 and 10 or 11),
        fgcolor = Theme.color.paper,
    }
    local w, h = Theme.dp(22.5), Theme.dp(12)
    local radius = Theme.dp(3.5)
    local gap, cap_w, cap_h = Theme.dp(1), Theme.dp(1.75), Theme.dp(4)
    local fill = math.floor(w * pct / 100 + 0.5)
    local badge = CenterContainer:new{
        dimen = Geom:new{ w = w + gap + cap_w, h = h },
        digits,
    }
    function badge:paintTo(bb, x, y)
        bb:paintRoundedRect(x, y, w, h, Theme.color.ink, radius)
        -- Tint only the empty portion before painting the white digits.
        if fill < w and bb.lightenRect then
            bb:lightenRect(x + fill, y, w - fill, h, 0.32)
        end
        local cx, cy = x + w + gap, y + math.floor((h - cap_h) / 2)
        bb:paintRoundedRect(cx, cy, cap_w, cap_h, Theme.color.muted, math.floor(cap_w / 2))
        bb:paintRect(cx, cy, math.ceil(cap_w / 2), cap_h, Theme.color.muted)
        local size = digits:getSize()
        digits:paintTo(bb, x + math.floor((w - size.w) / 2), y + math.floor((h - size.h) / 2))
    end
    return badge
end

-- Guard Color cdata comparisons: in LuaJIT `cdata == nil` invokes __eq and crashes.
local function colors_equal(a, b)
    if not a or not b then
        return false
    end
    local ta, tb = type(a), type(b)
    if ta ~= tb then
        return false
    end
    if ta == "cdata" then
        local ok_a, c8a = pcall(function() return a:getColor8().a end)
        local ok_b, c8b = pcall(function() return b:getColor8().a end)
        if ok_a and ok_b then
            return c8a == c8b
        end
    end
    return a == b
end

local function can_paint_mono_hair(bb)
    return (bb and true or false)
        and type(bb.paintRect) == "function"
        and type(bb.setPixelClamped) == "function"
end

-- Screen-anchored 4x4 Latin-square halftone (25% charcoal dots on white)
-- avoids E-Ink gray-level overshoot flashes on partial updates.
local function paint_mono_dots_rect(bb, x, y, w, h, ink)
    if w <= 0 or h <= 0 then
        return
    end
    local xi0 = math.floor(x)
    local yi0 = math.floor(y)
    local wi = math.ceil(x + w) - xi0
    local hi = math.ceil(y + h) - yi0
    if wi <= 0 or hi <= 0 then
        return
    end
    local x_end = xi0 + wi - 1
    local y_end = yi0 + hi - 1
    for py = yi0, y_end do
        local row_phase = bor(lshift(band(py, 1), 1), band(rshift(py, 1), 1))
        local start_x = xi0 + ((row_phase - (xi0 % 4)) % 4)
        for px = start_x, x_end, 4 do
            bb:setPixelClamped(px, py, ink)
        end
    end
end

local function paint_mono_rect(bb, x, y, w, h)
    if w <= 0 or h <= 0 then
        return
    end
    bb:paintRect(math.floor(x), math.floor(y), math.ceil(w), math.ceil(h), Theme.color.paper)
    paint_mono_dots_rect(bb, x, y, w, h, Theme.color.ink)
end

local function paint_mono_border(bb, x, y, w, h, bw, r, ink)
    local xi = math.ceil(x)
    local yi = math.ceil(y)
    local wi = math.ceil(w)
    local hi = math.ceil(h)
    local bwi = math.max(1, math.floor(bw))
    if wi <= 0 or hi <= 0 then
        return
    end

    if not r or r <= 0 then
        paint_mono_dots_rect(bb, xi, yi, wi, bwi, ink)
        paint_mono_dots_rect(bb, xi, yi + hi - bwi, wi, bwi, ink)
        paint_mono_dots_rect(bb, xi, yi + bwi, bwi, math.max(0, hi - 2 * bwi), ink)
        paint_mono_dots_rect(bb, xi + wi - bwi, yi + bwi, bwi, math.max(0, hi - 2 * bwi), ink)
        return
    end

    if hi < 2 * r then
        r = math.floor(hi / 2)
    end
    if wi < 2 * r then
        r = math.floor(wi / 2)
    end
    if bwi > r then
        bwi = r
    end
    if r <= 0 then
        paint_mono_border(bb, xi, yi, wi, hi, bwi, 0, ink)
        return
    end

    paint_mono_dots_rect(bb, xi + r, yi, wi - 2 * r, bwi, ink)
    paint_mono_dots_rect(bb, xi + r, yi + hi - bwi, wi - 2 * r, bwi, ink)
    paint_mono_dots_rect(bb, xi, yi + r, bwi, hi - 2 * r, ink)
    paint_mono_dots_rect(bb, xi + wi - bwi, yi + r, bwi, hi - 2 * r, ink)

    local r_out2 = r * r
    local r_in = math.max(0, r - bwi)
    local r_in2 = r_in * r_in
    local corners = {
        { xi + r, yi + r, xi, yi },
        { xi + wi - r, yi + r, xi + wi - r, yi },
        { xi + r, yi + hi - r, xi, yi + hi - r },
        { xi + wi - r, yi + hi - r, xi + wi - r, yi + hi - r },
    }
    for _, corner in ipairs(corners) do
        local cx, cy, bx0, by0 = corner[1], corner[2], corner[3], corner[4]
        for py = by0, by0 + r - 1 do
            local dy = (py + 0.5) - cy
            local dy2 = dy * dy
            local row_phase = bor(lshift(band(py, 1), 1), band(rshift(py, 1), 1))
            local start_x = bx0 + ((row_phase - (bx0 % 4)) % 4)
            for px = start_x, bx0 + r - 1, 4 do
                local dx = (px + 0.5) - cx
                local d2 = dx * dx + dy2
                if d2 <= r_out2 and d2 >= r_in2 then
                    bb:setPixelClamped(px, py, ink)
                end
            end
        end
    end
end

function Widgets.eink_hair_frame(opts)
    local frame = FrameContainer:new(opts)
    local base_paint = frame.paintTo
    function frame:paintTo(bb, x, y)
        local bg_ok = (not self.background) or colors_equal(self.background, Theme.color.paper)
        local use_mono = can_paint_mono_hair(bb)
            and colors_equal(self.color, Theme.color.hair)
            and bg_ok
            and (self.bordersize or 0) > 0
            and (self.inner_bordersize or 0) == 0
            and not self.invert
            and not self.dim
            and not self.stripe_width
        if not use_mono then
            if type(base_paint) == "function" then
                return base_paint(self, bb, x, y)
            end
            return
        end

        local my_size = self:getSize()
        if not self.dimen then
            self.dimen = Geom:new{ x = x, y = y, w = my_size.w, h = my_size.h }
        else
            self.dimen.x = x
            self.dimen.y = y
        end
        local container_width = self.width or my_size.w
        local container_height = self.height or my_size.h
        local mirrored = ok_bidi and type(BD) == "table"
            and type(BD.mirroredUILayout) == "function" and BD.mirroredUILayout()
        local shift_x = (mirrored and self.allow_mirroring ~= false) and (container_width - my_size.w) or 0

        if self.background then
            if type(bb.paintRoundedRect) == "function" and self.radius and self.radius > 0 then
                bb:paintRoundedRect(math.ceil(x), math.ceil(y),
                    math.ceil(container_width), math.ceil(container_height),
                    self.background, self.radius)
            else
                bb:paintRect(math.ceil(x), math.ceil(y),
                    math.ceil(container_width), math.ceil(container_height),
                    self.background)
            end
        end

        local margin = self.margin or 0
        paint_mono_border(bb,
            x + margin, y + margin,
            container_width - margin * 2,
            container_height - margin * 2,
            self.bordersize, self.radius, Theme.color.ink)

        if self[1] then
            local pad_left = self._padding_left or self.padding_left or self.padding or 0
            local pad_top = self._padding_top or self.padding_top or self.padding or 0
            self[1]:paintTo(bb,
                x + margin + self.bordersize + pad_left + shift_x,
                y + margin + self.bordersize + pad_top)
        end
    end
    return frame
end

function Widgets.hairline(width, color)
    local line = LineWidget:new{
        dimen = Geom:new{
            w = width or Theme.screenWidth(),
            h = math.max(1, Theme.dp(Theme.METRICS.hairline)),
        },
        background = color or Theme.color.hair,
    }
    local base_paint = line.paintTo
    function line:paintTo(bb, x, y)
        if colors_equal(self.background, Theme.color.hair) and self.dimen and can_paint_mono_hair(bb) then
            paint_mono_rect(bb, math.floor(x), math.floor(y), self.dimen.w or 0, self.dimen.h or 0)
            return
        end
        if type(base_paint) == "function" then
            return base_paint(self, bb, x, y)
        end
    end
    return line
end

function Widgets.tap_cell(width, height, callback, id_tag, hold_callback)
    local cell = InputContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = math.max(1, width), h = math.max(1, height) },
        _kremote_id = id_tag,
        _kremote_tap_cb = callback,
        _kremote_hold_cb = hold_callback,
    }
    function cell:paintTo(bb, x, y)
        self.dimen.x = x
        self.dimen.y = y
        self._painted = true
        if self[1] then
            self[1]:paintTo(bb, x, y)
        end
    end
    cell.ges_events = {
        TapKRemoteCell = {
            GestureRange:new{
                ges = "tap",
                range = cell.dimen,
            },
        },
    }
    if hold_callback then
        cell.ges_events.HoldKRemoteCell = {
            GestureRange:new{
                ges = "hold",
                range = cell.dimen,
            },
        }
        cell.onHoldKRemoteCell = function()
            hold_callback()
            return true
        end
    end
    cell.onTapKRemoteCell = function()
        if callback then
            callback()
        end
        return true
    end
    return cell
end

-- 胶囊按钮: style = "solid" | "outline_strong" | "default"
function Widgets.pill_button(opts)
    opts = opts or {}
    local style = opts.style or "default"
    local height = opts.height or Theme.dp(Theme.METRICS.btn_h)
    local sp = opts.size or 13
    local pad_h = opts.pad_h or Theme.dp(12)

    local fg = opts.color
    local bg = opts.background
    local border_col = opts.border_color
    local border_w = opts.bordersize
    local is_bold = opts.bold

    if style == "solid" then
        local text, fill, stroke = Theme.buttonColors(true)
        fg = fg or text
        bg = bg or fill
        border_col = border_col or stroke
        border_w = border_w or math.max(1, Theme.dp(1))
        if is_bold == nil then is_bold = true end
    elseif style == "outline_strong" then
        fg = fg or Theme.color.ink
        bg = bg or Theme.color.paper
        border_col = border_col or Theme.color.ink_soft
        border_w = border_w or math.max(2, Theme.dp(1.5))
        if is_bold == nil then is_bold = true end
    else
        fg = fg or Theme.color.ink
        bg = bg or Theme.color.paper
        border_col = border_col or Theme.color.hair
        border_w = border_w or math.max(1, Theme.dp(1))
        if is_bold == nil then is_bold = false end
    end

    local max_text_w = opts.width and math.max(8, opts.width - 2 * border_w - Theme.dp(8)) or opts.max_width
    local lbl = Widgets.label(opts.text or "", sp, is_bold, fg, max_text_w)
    local btn_w = opts.width or math.max(height, lbl:getSize().w + 2 * pad_h)
    local radius = opts.radius or math.floor(height / 2)

    local frame_opts = {
        bordersize = border_w,
        radius = radius,
        color = border_col,
        background = bg,
        padding = 0,
        margin = 0,
        CenterContainer:new{
            dimen = Geom:new{
                w = math.max(1, btn_w - 2 * border_w),
                h = math.max(1, height - 2 * border_w),
            },
            lbl,
        },
    }
    local frame = (style == "default" and not opts.solid_border)
        and Widgets.eink_hair_frame(frame_opts)
        or FrameContainer:new(frame_opts)

    local cell = Widgets.tap_cell(btn_w, height, opts.callback, opts.id, opts.hold_callback)
    cell[1] = frame
    return cell
end

-- 分段胶囊选择器（浅灰底强调当前项，外圈使用点阵细框）
function Widgets.capsule_selector(opts)
    opts = opts or {}
    local items = opts.items or {}
    local active_key = opts.active
    local total_w = opts.width or Theme.dp(320)
    local h = opts.height or Theme.dp(Theme.METRICS.ctrl_h)
    local sp = opts.size or 13
    local on_select = opts.on_select

    local count = math.max(1, #items)
    local track_b = math.max(1, Theme.dp(1))
    local track_pad = math.max(1, Theme.dp(2))
    local inner_w = math.max(count, total_w - 2 * track_b - 2 * track_pad)
    local inner_h = math.max(1, h - 2 * track_b - 2 * track_pad)
    local seg_w = math.floor(inner_w / count)

    local row = HorizontalGroup:new{ align = "center" }
    for idx, item in ipairs(items) do
        local is_active = (item.key == active_key)
        local cur_w = (idx == count) and math.max(1, inner_w - seg_w * (count - 1)) or seg_w
        local lbl = Widgets.label(
            item.label,
            sp,
            is_active,
            is_active and Theme.color.ink or Theme.color.ink_soft,
            math.max(8, cur_w - Theme.dp(6))
        )

        local body
        if is_active then
            body = FrameContainer:new{
                bordersize = 0,
                radius = math.max(2, math.floor(inner_h / 2)),
                background = Theme.color.focus,
                padding = 0,
                margin = 0,
                CenterContainer:new{
                    dimen = Geom:new{ w = cur_w, h = inner_h },
                    lbl,
                },
            }
        else
            body = CenterContainer:new{
                dimen = Geom:new{ w = cur_w, h = inner_h },
                lbl,
            }
        end

        local cell = Widgets.tap_cell(cur_w, inner_h, function()
            if on_select and not is_active then
                on_select(item.key)
            end
        end, opts.id_prefix and (opts.id_prefix .. ":" .. tostring(item.key)) or nil)
        cell[1] = body
        row[#row + 1] = cell
    end

    return Widgets.eink_hair_frame{
        bordersize = track_b,
        color = Theme.color.hair,
        radius = math.floor(h / 2),
        background = Theme.color.paper,
        padding = track_pad,
        margin = 0,
        row,
    }
end

-- 偏好开关胶囊（✓ 激活浅底黑框 vs ○ 未激活点阵细框）
function Widgets.toggle_pill(id, text, active, width, height, cb)
    if active then
        return Widgets.pill_button{
            id = id,
            text = "✓ " .. text,
            style = "outline_strong",
            background = Theme.color.tint,
            bordersize = math.max(2, Theme.dp(1.5)),
            size = 12,
            width = width,
            height = height,
            callback = cb,
        }
    end
    return Widgets.pill_button{
        id = id,
        text = "○ " .. text,
        style = "default",
        color = Theme.color.muted,
        size = 12,
        width = width,
        height = height,
        callback = cb,
    }
end

-- 卡片容器：首项放 HorizontalSpan(inner_w) 撑满精确卡片宽度
function Widgets.card(width, inner_widget, opts)
    opts = opts or {}
    local is_hero = (opts.hero == true)
    local border = opts.bordersize or (is_hero and math.max(2, Theme.dp(1.5)) or math.max(1, Theme.dp(1)))
    local pad_h = opts.pad_h or Theme.dp(Theme.METRICS.card_pad_h)
    local pad_v = opts.pad_v or Theme.dp(Theme.METRICS.card_pad_v)
    local inner_w = math.max(1, width - 2 * border - 2 * pad_h)
    local body = VerticalGroup:new{
        align = "left",
        HorizontalSpan:new{ width = inner_w },
        inner_widget,
    }
    local frame_opts = {
        width = width,
        bordersize = border,
        radius = opts.radius or Theme.dp(Theme.RADIUS.card),
        color = opts.border_color or (is_hero and Theme.color.ink_soft or Theme.color.hair),
        background = opts.background or Theme.color.paper,
        padding_top = pad_v,
        padding_bottom = pad_v,
        padding_left = pad_h,
        padding_right = pad_h,
        margin = 0,
        body,
    }
    if is_hero or opts.solid_border then
        return FrameContainer:new(frame_opts)
    end
    return Widgets.eink_hair_frame(frame_opts)
end

function Widgets.row_pair(total_w, left_widget, right_widget, align)
    local left_w = left_widget:getSize().w
    local right_w = right_widget:getSize().w
    local spacer = math.max(Theme.dp(6), total_w - left_w - right_w)
    return HorizontalGroup:new{
        align = align or "center",
        left_widget,
        HorizontalSpan:new{ width = spacer },
        right_widget,
    }
end

return Widgets
