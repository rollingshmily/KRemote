local Geom = require("ui/geometry")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local Widgets = require("kremote_lib/ui_widgets")
local Theme = require("kremote_lib/ui_theme")

local unpack = table.unpack or unpack

local asset_dir = debug.getinfo(1, "S").source:match("^@(.*/)") or "plugins/kremote.koplugin/kremote_lib/"

-- G9N9N face coordinates in g9n9n.svg, ordered by callout on each side.
-- Last value is the visible radius. Small bottom keys keep a full-size tap area.
local columns = {
    {
        { "up", "上键", 50, 21, 10 }, { "left", "左键", 20, 51, 10 },
        { "ok", "确定键", 50, 51, 16.5 }, { "down", "下键", 50, 81, 10 },
        { "back", "返回键", 26, 118, 16.5 }, { "home", "主页键", 26, 159, 16.5 },
        { "youtube", "YouTube", 26, 200, 16.5 }, { "power", "电源键", 26, 240, 10 },
    },
    {
        { "right", "右键", 80, 51, 10 }, { "volume_up", "音量 +", 101, 70.5, 2 },
        { "volume_down", "音量 −", 101, 97.5, 2 }, { "voice", "语音键", 74, 118, 16.5 },
        { "mute", "静音键", 74, 159, 16.5 }, { "netflix", "Netflix", 74, 200, 16.5 },
        { "input", "信源 / 星号", 74, 240, 10 },
    },
}

-- White-ring bounding boxes for the four directional chevrons in g9n9n.svg.
local direction_masks = {
    up    = { 44, 17, 12, 8 },
    down  = { 44, 77, 12, 8 },
    left  = { 16, 45, 8, 12 },
    right = { 76, 45, 8, 12 },
}

local function round(n) return math.floor(n + 0.5) end

-- Draw the diagonal in horizontal runs, one per scanline.
local function leader(bb, x1, y1, x2, y2, color, weight)
    if y2 < y1 then x1, y1, x2, y2 = x2, y2, x1, y1 end
    local prev = x1
    for y = y1, y2 do
        local x = y2 == y1 and x2 or round(x1 + (x2-x1)*(y-y1)/(y2-y1))
        bb:paintRect(math.min(prev,x), y, math.abs(x-prev)+weight, weight, color)
        prev = x
    end
end

local function newMap(width, height, selected, binding)
    local map = InputContainer:new{ dimen = Geom:new{ w = width, h = height } }
    local ink = Theme.color.ink
    local scale = math.min(height * 0.9 / 318, width * 0.225 / 100)
    local left = round((width - scale * 100) / 2)
    local top = round((height - scale * 318) / 2)
    local function px(n) return round(n * scale) end
    local face = ImageWidget:new{
        file = asset_dir .. "g9n9n.svg", is_icon = true,
        width = px(104), height = px(318),
    }
    local label_w = math.min(round(width * 0.315), Theme.dp(220))
    local gap = Theme.dp(4)
    local keys, selectable = {}, {}
    local hidden_dir, hidden_masks = {}, {}
    local function addCell(w, h, callback, id)
        local cell = Widgets.tap_cell(w, h, callback, id)
        map[#map+1] = cell
        return cell
    end
    for side, column in ipairs(columns) do
        local visible = {}
        for _, key in ipairs(column) do
            local id, name, kx, ky, radius = unpack(key)
            local action, callback, gesture = binding(id)
            if action then
                visible[#visible+1] = {
                    id = id, name = name, kx = kx, ky = ky, radius = radius,
                    action = action, callback = callback, gesture = gesture,
                }
            else
                hidden_dir[id] = true
                if direction_masks[id] then
                    hidden_masks[#hidden_masks+1] = direction_masks[id]
                end
            end
        end
        local slot = (height - 2*gap) / math.max(1, #visible)
        for row, entry in ipairs(visible) do
            local id, name, kx, ky, radius = entry.id, entry.name, entry.kx, entry.ky, entry.radius
            local action, callback, gesture = entry.action, entry.callback, entry.gesture
            local volume = id == "volume_up" or id == "volume_down"
            local direction = id == "up" or id == "down" or id == "left" or id == "right"
            local cell_h = math.min(math.floor(slot)-gap, Theme.dp(54))
            local item = {
                id = id, kx = left + px(kx), ky = top + px(ky), r = px(radius),
                lx = side == 1 and 0 or width-label_w,
                ly = round(gap + (row-0.5)*slot - cell_h/2),
                side = side, h = cell_h, volume = volume,
                title = Widgets.label(name, 14, true, ink, label_w-2*gap),
                action = Widgets.label(action, 11, false, Theme.color.ink_soft, label_w-2*gap),
            }
            if callback then
                selectable[#selectable+1] = id
                item.label = addCell(label_w, cell_h, callback, "map_key:"..id..":"..gesture)
                local size = 2 * px((volume or direction) and 12 or 16)
                item.key = addCell(size, size, callback, "remote_key:"..id)
            end
            keys[#keys+1] = item
        end
    end
    function map:nextKey(id, step)
        local pos = step > 0 and 0 or 1
        for i, key in ipairs(selectable) do
            if key == id then pos = i break end
        end
        return selectable[(pos - 1 + step) % #selectable + 1]
    end
    function map:paintTo(bb, x, y)
        x, y = round(x), round(y)
        self.dimen.x, self.dimen.y = x, y
        local stroke = math.max(1, px(1.3))
        face:paintTo(bb, x+left, y+top)
        for _, m in ipairs(hidden_masks) do
            local mx1, my1 = left + px(m[1]), top + px(m[2])
            local mx2, my2 = left + px(m[1] + m[3]), top + px(m[2] + m[4])
            bb:paintRect(x + mx1, y + my1, mx2 - mx1, my2 - my1, Theme.color.paper)
        end
        for _, k in ipairs(keys) do
            local lx, ly, cx, cy = x+k.lx, y+k.ly, x+k.kx, y+k.ky
            local sign = k.side == 1 and -1 or 1
            local start = k.side == 1 and lx+label_w or lx
            local sy = ly + math.floor(k.h/2)
            local ax, ay = cx + sign*(k.r + px(1)), cy
            -- Approach OK from below the left chevron when the left chevron is shown.
            if k.id == "ok" and not hidden_dir.left then ax, ay = cx-px(14), cy+px(11) end
            local active = selected == k.id
            leader(bb, start, sy, ax, ay, active and ink or Theme.color.faint, active and stroke or 1)
            if active then
                bb:paintRoundedRect(lx, ly, label_w, k.h, Theme.color.tint, gap)
                bb:paintBorder(lx, ly, label_w, k.h, stroke, ink, gap)
            end
            local tx = lx+gap
            local title_h = k.title:getSize().h
            local ty = ly + math.floor((k.h-title_h-k.action:getSize().h)/2)
            k.title:paintTo(bb, tx, ty)
            k.action:paintTo(bb, tx, ty+title_h)
            if not active then bb:paintRect(lx, ly+k.h-1, label_w, 1, Theme.color.hair) end
            if k.label then k.label:paintTo(bb,lx,ly) end
            if active then
                if k.volume then
                    bb:paintRoundedRect(cx-px(3), cy-px(12), px(6), px(24), ink, px(3))
                else
                    bb:paintCircle(cx, cy, k.r+px(1.5), ink, 2*stroke)
                end
            end
            if k.key then
                local half = k.key.dimen.w / 2
                -- Extend the side rocker outward, clear of the D-pad and voice key.
                local offset = k.volume and px(5) or 0
                k.key:paintTo(bb, cx-half+offset, cy-half)
            end
        end
    end
    return map
end

return newMap
