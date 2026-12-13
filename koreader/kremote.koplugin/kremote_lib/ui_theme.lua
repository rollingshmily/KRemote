-- KRemote 墨水屏高对比视觉规范与度量令牌（借鉴 Weink & KProxy 设计语言）
--
-- 所有像素尺寸通过 Theme.dp(v) -> Screen:scaleBySize(v) 缩放；
-- 字体字号直接传入 Font:getFace(..., sp)（Font:getFace 内部已处理 DPI，切勿二次缩放）。

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")

local Screen = Device.screen

local Theme = { AI_MIN_SIZE = 16, AI_MAX_SIZE = 30 }

Theme.METRICS = {
    margin = 18,
    card_pad_h = 16,
    card_pad_v = 14,
    gutter = 10,
    row_h = 52,
    ctrl_h = 36,
    btn_h = 34,
    hero_btn_w = 122,
    hero_btn_h = 44,
    hairline = 1,
}

Theme.RADIUS = {
    card = 8,
    modal = 12,
    control = 6,
    pill = 17,
}

Theme.color = {
    paper = Blitbuffer.COLOR_WHITE,
    ink = (Blitbuffer.Color8 and Blitbuffer.Color8(0x33)) or Blitbuffer.COLOR_DARK_GRAY,
    ink_soft = (Blitbuffer.Color8 and Blitbuffer.Color8(0x52)) or Blitbuffer.COLOR_DARK_GRAY,
    muted = Blitbuffer.COLOR_DARK_GRAY,
    faint = Blitbuffer.COLOR_GRAY,
    hair = Blitbuffer.COLOR_LIGHT_GRAY,
    tint = (Blitbuffer.Color8 and Blitbuffer.Color8(0xEC)) or Blitbuffer.COLOR_LIGHT_GRAY,
    pressed = (Blitbuffer.Color8 and Blitbuffer.Color8(0xC2)) or Blitbuffer.COLOR_LIGHT_GRAY,
    focus = (Blitbuffer.Color8 and Blitbuffer.Color8(0xE0)) or Blitbuffer.COLOR_LIGHT_GRAY,
}

-- Keep the same light fill and dark lettering on native and custom buttons.
function Theme.buttonColors(selected)
    local c = Theme.color
    if selected then return c.ink, c.focus, c.ink_soft end
    return c.ink_soft, c.paper, c.muted
end

function Theme.styleScrollBar(widget)
    local bar = widget and widget.v_scroll_bar
    if bar then
        bar.bordercolor, bar.rectcolor = Theme.color.muted, Theme.color.ink_soft
    end
end

function Theme.dp(v)
    return Screen:scaleBySize(v)
end

function Theme.screenWidth()
    return Screen:getWidth()
end

function Theme.screenHeight()
    return Screen:getHeight()
end

-- A plugin-local face. Never mutate KOReader's shared fontmap or fallbacks.
-- Older KOReader builds prepend ./fonts/ even to an absolute path.
local function uiFontPath(path)
    local list = package.loaded.fontlist
    if path and list and list.fontdir == "./fonts" then
        local lfs = package.loaded["libs/libkoreader-lfs"]
        local cwd = lfs and lfs.currentdir and lfs.currentdir()
        if cwd then
            local prefix = cwd .. "/fonts/"
            if path:sub(1,#prefix) == prefix then return path:sub(#prefix+1) end
        end
    end
    return path
end

function Theme.fileFace(path, sp)
    if path then
        local ok, face = pcall(Font.getFace, Font, uiFontPath(path), sp)
        if ok then return face end
    end
end

function Theme.setInterfaceFont(path)
    Theme.interface_font = Theme.fileFace(path, 14) and uiFontPath(path) or nil
end

function Theme.face(sp, style)
    local custom = Theme.fileFace(Theme.interface_font, sp)
    if custom then return custom end
    if style == "editorial" then
        local ok, face = pcall(Font.getFace, Font, "NotoSerif-Regular.ttf", sp)
        if ok and face then
            return face
        end
    end
    return Font:getFace("cfont", sp)
end

return Theme
