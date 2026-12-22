_G.__scheduled = {}
local function run_scheduled()
    local q = _G.__scheduled
    _G.__scheduled = {}
    for _, fn in ipairs(q) do fn() end
    return #q
end
-- KRemote KOReader 插件与 Weink UI 自动化测试套件（兼容 LuaJIT 与标准 Lua 5.1）

local ROOT_DIR = assert(io.popen("pwd"):read("*l"))
local PLUGIN_DIR = ROOT_DIR .. "/koreader/kremote.koplugin"

package.path = PLUGIN_DIR .. "/?.lua;" .. PLUGIN_DIR .. "/?/init.lua;" .. package.path

local passed = 0
local function check(cond, msg)
    if not cond then
        error("ASSERTION FAILED: " .. tostring(msg), 2)
    end
    passed = passed + 1
end

local function check_eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("ASSERTION FAILED (%s): expected %s, got %s",
            tostring(msg), tostring(expected), tostring(actual)), 2)
    end
    passed = passed + 1
end

-- ---------------------------------------------------------------------------
-- KOReader 无头 Mock 环境
-- ---------------------------------------------------------------------------
local mock_screen_w, mock_screen_h = 1264, 1680
local mock_clipboard = ""
local mock_settings_store = {}
local shown_widgets = {}
local closed_widgets = {}
local dirty_calls = {}
local sent_events = {}
local pixel_count = 0

local function clone_cls(defaults)
    local cls = {}
    for k, v in pairs(defaults or {}) do
        cls[k] = v
    end
    cls.__index = cls
    function cls:extend(sub)
        sub = sub or {}
        for k, v in pairs(self) do
            if sub[k] == nil and k ~= "__index" then
                sub[k] = v
            end
        end
        sub.__index = sub
        return sub
    end
    function cls:new(o)
        o = o or {}
        setmetatable(o, self)
        if o.init then
            o:init()
        end
        return o
    end
    return cls
end

local Geom = clone_cls{ x = 0, y = 0, w = 0, h = 0 }

local BaseWidget = clone_cls{
    getSize = function(self)
        if self.dimen then
            return { w = self.dimen.w or 0, h = self.dimen.h or 0 }
        end
        if self[1] and self[1].getSize then
            return self[1]:getSize()
        end
        return { w = 0, h = 0 }
    end,
    paintTo = function(self, bb, x, y)
        if self.dimen then
            self.dimen.x = x
            self.dimen.y = y
        end
        if self[1] and self[1].paintTo then
            self[1]:paintTo(bb, x, y)
        end
    end,
}

local WidgetContainer = BaseWidget:extend()
local InputContainer = BaseWidget:extend()
local FocusManager = InputContainer:extend()

local FrameContainer = BaseWidget:extend{
    getSize = function(self)
        local b = self.bordersize or 0
        local pt = self.padding_top or self.padding or 0
        local pb = self.padding_bottom or self.padding or 0
        local pl = self.padding_left or self.padding or 0
        local pr = self.padding_right or self.padding or 0
        local csz = self[1] and self[1].getSize and self[1]:getSize() or { w = 0, h = 0 }
        return { w = csz.w + 2 * b + pl + pr, h = csz.h + 2 * b + pt + pb }
    end,
    paintTo = function(self, bb, x, y)
        local sz = self:getSize()
        self.dimen = self.dimen or Geom:new{}
        self.dimen.x, self.dimen.y, self.dimen.w, self.dimen.h = x, y, sz.w, sz.h
        local b = self.bordersize or 0
        local pl = self.padding_left or self.padding or 0
        local pt = self.padding_top or self.padding or 0
        if self[1] and self[1].paintTo then
            self[1]:paintTo(bb, x + b + pl, y + b + pt)
        end
    end,
}

local CenterContainer = BaseWidget:extend{
    getSize = function(self) return { w = self.dimen.w or 0, h = self.dimen.h or 0 } end,
    paintTo = function(self, bb, x, y)
        self.dimen.x, self.dimen.y = x, y
        if self[1] and self[1].paintTo then
            local csz = self[1]:getSize()
            self[1]:paintTo(bb, x + math.floor((self.dimen.w - csz.w) / 2), y + math.floor((self.dimen.h - csz.h) / 2))
        end
    end,
}

local TopContainer = CenterContainer:extend()

local HorizontalGroup = BaseWidget:extend{
    getSize = function(self)
        local w, h = 0, 0
        for _, c in ipairs(self) do
            if c.getSize then
                local sz = c:getSize()
                w = w + (sz.w or 0)
                if (sz.h or 0) > h then h = sz.h or 0 end
            end
        end
        return { w = w, h = h }
    end,
    paintTo = function(self, bb, x, y)
        local gsz = self:getSize()
        local cx = x
        for _, c in ipairs(self) do
            if c.paintTo and c.getSize then
                local sz = c:getSize()
                c:paintTo(bb, cx, y + math.floor((gsz.h - sz.h) / 2))
                cx = cx + sz.w
            end
        end
    end,
}

local VerticalGroup = BaseWidget:extend{
    getSize = function(self)
        local w, h = 0, 0
        for _, c in ipairs(self) do
            if c.getSize then
                local sz = c:getSize()
                if (sz.w or 0) > w then w = sz.w or 0 end
                h = h + (sz.h or 0)
            end
        end
        return { w = w, h = h }
    end,
    paintTo = function(self, bb, x, y)
        local gsz = self:getSize()
        local cy = y
        for _, c in ipairs(self) do
            if c.paintTo and c.getSize then
                local sz = c:getSize()
                local dx = (self.align == "center") and math.floor((gsz.w - sz.w) / 2) or 0
                c:paintTo(bb, x + dx, cy)
                cy = cy + sz.h
            end
        end
    end,
}

local HorizontalSpan = BaseWidget:extend{
    getSize = function(self) return { w = self.width or 0, h = 0 } end,
    paintTo = function() end,
}
local VerticalSpan = BaseWidget:extend{
    getSize = function(self) return { w = 0, h = self.width or 0 } end,
    paintTo = function() end,
}
local LineWidget = BaseWidget:extend()

local TextWidget = BaseWidget:extend{
    free = function() end,
    getSize = function(self)
        local sz = (self.face and self.face.size) or 14
        local chars = math.max(1, math.floor(#(self.text or "") * 0.65))
        local w = math.floor(chars * sz * 1.1)
        if self.max_width and w > self.max_width then
            w = self.max_width
        end
        return { w = w, h = math.ceil(sz * 1.9) }
    end,
}

local TextBoxWidget = BaseWidget:extend{
    getSize = function(self)
        local sz = (self.face and self.face.size) or 14
        local w = self.width or 200
        local lines = math.max(1, math.ceil((#(self.text or "") * sz * 0.7) / math.max(20, w)))
        return { w = w, h = math.ceil(lines * sz * 1.8) }
    end,
}

local UIManager_obj
UIManager_obj = {
    _window_stack = {},
    show = function(_, w)
        table.insert(shown_widgets, w)
        -- Ordinary windows cannot cover a modal. Toasts stay above both.
        local stack = UIManager_obj._window_stack
        local function layer(widget) return widget.toast and 3 or widget.modal and 2 or 1 end
        local index = #stack + 1
        while index > 1 and layer(stack[index - 1].widget) > layer(w) do index = index - 1 end
        table.insert(stack, index, { widget = w })
        if w.onShow then w:onShow() end
    end,
    close = function(_, w)
        table.insert(closed_widgets, w)
        for i = #UIManager_obj._window_stack, 1, -1 do
            if UIManager_obj._window_stack[i].widget == w then
                table.remove(UIManager_obj._window_stack, i)
            end
        end
        if w.onCloseWidget then w:onCloseWidget() end
    end,
    setDirty = function(_, w, mode_or_fn, region)
        table.insert(dirty_calls, { w = w, m = mode_or_fn, r = region })
    end,
    forceRePaint = function() end,
    -- Short delays run inline (legacy runAsyncAction); periodic pollers (>=0.3s) are queued so they
    -- never recurse, and tests can drain them explicitly via run_scheduled().
    scheduleIn = function(_, delay, fn)
        if not fn then return end
        if (tonumber(delay) or 0) >= 0.3 then
            table.insert(_G.__scheduled, fn)
        else
            fn()
        end
    end,
    unschedule = function(_, fn)
        for i = #_G.__scheduled, 1, -1 do
            if _G.__scheduled[i] == fn then table.remove(_G.__scheduled, i) end
        end
    end,
    nextTick = function(_, fn) if fn then fn() end end,
    sendEvent = function(_, ev) table.insert(sent_events, ev) end,
    insertZMQ = function() end,
    removeZMQ = function() end,
    getNthTopWidget = function(_, n)
        local idx = #UIManager_obj._window_stack - n + 1
        return idx >= 1 and UIManager_obj._window_stack[idx].widget or nil
    end,
}

local mock_bb = {
    paintBorder = function() end,
    paintCircle = function() end,
    paintRect = function() end,
    paintRoundedRect = function() end,
    setPixelClamped = function() pixel_count = pixel_count + 1 end,
}

local mock_scale = 2.0
package.preload["ffi/blitbuffer"] = function()
    return {
        COLOR_WHITE = 0xFF,
        COLOR_BLACK = 0x00,
        COLOR_DARK_GRAY = 0x55,
        COLOR_GRAY = 0x88,
        COLOR_LIGHT_GRAY = 0xCC,
        Color8 = function(v) return v end,
    }
end
package.preload["device"] = function()
    return {
        isTouchDevice = function() return true end,
        screen = {
            getWidth = function() return mock_screen_w end,
            getHeight = function() return mock_screen_h end,
            scaleBySize = function(_, v) return math.floor(v * mock_scale + 0.5) end,
        },
        input = {
            setClipboardText = function(t) mock_clipboard = t end,
        },
    }
end
package.preload["ui/font"] = function()
    return {
        getFace = function(_, _, sp) return { size = math.floor((sp or 14) * mock_scale) } end,
    }
end
package.preload["ui/geometry"] = function() return Geom end
package.preload["ui/gesturerange"] = function() return clone_cls{} end
package.preload["ui/uimanager"] = function() return UIManager_obj end
package.preload["ui/widget/container/widgetcontainer"] = function() return WidgetContainer end
package.preload["ui/widget/container/inputcontainer"] = function() return InputContainer end
package.preload["ui/widget/container/framecontainer"] = function() return FrameContainer end
package.preload["ui/widget/container/centercontainer"] = function() return CenterContainer end
package.preload["ui/widget/container/topcontainer"] = function() return TopContainer end
package.preload["ui/widget/focusmanager"] = function() return FocusManager end
package.preload["ui/widget/horizontalgroup"] = function() return HorizontalGroup end
package.preload["ui/widget/verticalgroup"] = function() return VerticalGroup end
package.preload["ui/widget/horizontalspan"] = function() return HorizontalSpan end
package.preload["ui/widget/verticalspan"] = function() return VerticalSpan end
package.preload["ui/widget/linewidget"] = function() return LineWidget end
package.preload["ui/widget/textwidget"] = function() return TextWidget end
package.preload["ui/widget/imagewidget"] = function()
    return BaseWidget:extend{
        paintTo = function(self, bb, x, y)
            bb.last_image = { file = self.file, x = x, y = y, w = self.width, h = self.height }
        end,
    }
end
local html_renders = {}
package.preload["ui/widget/scrollhtmlwidget"] = function()
    return BaseWidget:extend{
        init = function(self)
            local pages = math.max(1, math.ceil(#tostring(self.html_body or "") / 360))
            self.htmlbox_widget = {
                page_number = 1,
                page_count = pages,
                setPageNumber = function(hb, p) hb.page_number = p end,
            }
            table.insert(html_renders, {
                font_size = self.default_font_size,
                css = self.css,
                html = self.html_body,
                pages = pages,
            })
        end,
        getSize = function(self) return { w = self.width or 300, h = self.height or 300 } end,
        _updateScrollBar = function() end,
        scrollText = function(self, dir)
            local hb = self.htmlbox_widget
            hb.page_number = math.max(1, math.min(hb.page_count, hb.page_number + (dir > 0 and 1 or -1)))
            if self.scroll_callback then self.scroll_callback() end
        end,
    }
end
package.preload["ui/widget/textboxwidget"] = function() return TextBoxWidget end
package.preload["ui/widget/notification"] = function() return BaseWidget:extend() end
package.preload["ui/widget/infomessage"] = function() return BaseWidget:extend{modal=true} end
package.preload["ui/widget/confirmbox"] = function() return BaseWidget:extend{modal=true} end
package.preload["ui/widget/textviewer"] = function()
    return BaseWidget:extend{
        findCallback = function(self, editor)
            self.search_value = editor:getInputText()
            UIManager_obj:close(editor)
        end,
    }
end
package.preload["ui/widget/inputtext"] = function()
    return {onSwipeTextBox=function() return "original swipe" end}
end
package.preload["ui/widget/inputdialog"] = function()
    return BaseWidget:extend{
        init = function(self)
            self._input_widget = {
                parent = self,
                addChars = function(_, s)
                    self.input = (self.input or "") .. tostring(s or "")
                end,
            }
        end,
        getInputText = function(self) return self.input or "" end,
        onShowKeyboard = function() end,
        onCloseKeyboard = function() end,
    }
end
package.preload["ui/widget/multiinputdialog"] = function()
    return require("ui/widget/inputdialog"):extend{
        init = function(self)
            self[1] = {dimen={h=mock_screen_h - 650}}
            self.dialog_frame = BaseWidget:new{dimen={h=850}}
        end,
    }
end
package.preload["ui/event"] = function()
    return { new = function(_, name, ...) return { name = name, args = { ... } } end }
end
local tcp_servers = {}
package.preload["ui/message/simpletcpserver"] = function()
    return clone_cls{
        start = function(self)
            table.insert(tcp_servers, self)
            return true
        end,
        stop = function() end,
        send = function() end,
    }
end
package.preload["ui/network/manager"] = function()
    return { isConnected = function() return true end }
end
package.preload["datastorage"] = function() return { getSettingsDir = function() return "/tmp" end } end
package.preload["luasettings"] = function()
    return {
        open = function()
            return {
                readSetting = function(_, k) return mock_settings_store[k] end,
                saveSetting = function(_, k, v) mock_settings_store[k] = v end,
                flush = function() end,
            }
        end,
    }
end
package.preload["dispatcher"] = function() return { registerAction = function() end, getDisplayList = function(t) return {{ key = next(t) }} end } end
package.preload["logger"] = function() return { dbg = function() end, info = function() end, warn = function() end, err = function() end } end
package.preload["util"] = function() return { urlDecode = function(s) return s end } end
package.preload["socket.http"] = function() return { request = function() return nil, "mock" end, TIMEOUT = 2 } end
package.preload["ltn12"] = function() return { source = { string = function() end }, sink = { table = function() end } } end
local mock_json_null = newproxy and newproxy(false) or {}
local mock_next_json_val = nil
package.preload["rapidjson"] = function()
    return {
        null = mock_json_null,
        decode = function()
            if mock_next_json_val ~= nil then
                return mock_next_json_val
            end
            return nil
        end,
        encode = function() return "{}" end,
    }
end

local function collectTapCells(w, out)
    out = out or {}
    if type(w) ~= "table" then return out end
    if w._kremote_id then
        out[w._kremote_id] = w
    end
    for _, child in ipairs(w) do
        collectTapCells(child, out)
    end
    return out
end

-- ---------------------------------------------------------------------------
-- 1. 多屏幕尺寸与 3 Tab 布局防溢出 + Weink 1-bit 半色调渲染验证
-- ---------------------------------------------------------------------------
local PanelDialog = require("kremote_lib/panel_dialog")
local ChoiceDialog = require("kremote_lib/ui_dialog")
local VoiceInject = require("kremote_lib/voice_inject")
local KRemote = require("main")

local mock_backend = {
    isDaemonRunningFast = function() return true, "1234" end,
    getStatus = function()
        return {
            connected = true,
            device_name = "Chromecast",
            device_address = "F0:11:22:33:44:55",
            battery_level = 92,
            voice_ready = true,
            last_asr_ms = 680,
            last_transcript = "第三章核心论点整理",
        }
    end,
    getConfig = function()
        return {
            devices = {
                { address = "F0:11:22:33:44:55", addr_type = 0, name = "Chromecast" },
            },
            voice_mode = "smart_toggle",
            voice_gain_db = 6,
            asr = {
                preset = "siliconflow",
                endpoint = "https://api.siliconflow.cn/v1/audio/transcriptions",
                api_key = "sk-test-1234567890",
                model = "FunAudioLLM/SenseVoiceSmall",
                language = "zh",
                proxy_url = "",
            },
            key_map = {
                ["down:click"] = "GotoViewRel/1",
                ["up:click"] = "GotoViewRel/-1",
                ["ok:click"] = "ShowMenu",
            },
        }
    end,
    saveConfig = function(_, cfg) return { ok = true, config = cfg }, nil end,
    startDaemon = function() return true, "started pid=1234" end,
    stopDaemon = function() return true, "stopped" end,
}

local plugin = KRemote:new{ backend = mock_backend }
plugin:init()

local screens = {
    { name = "PW6 Portrait",  w = 1264, h = 1680, scale = 2.0 },
    { name = "PW6 Landscape", w = 1680, h = 1264, scale = 2.0 },
    { name = "Small E-Ink",   w = 758,  h = 1024, scale = 1.3 },
}

for _, sc in ipairs(screens) do
    mock_screen_w, mock_screen_h, mock_scale = sc.w, sc.h, sc.scale
    for _, tab in ipairs({ "devices", "voice", "ai", "keys" }) do
        local panel = PanelDialog:new{
            plugin = plugin,
            backend = mock_backend,
            active_tab = tab,
        }
        panel:paintTo(mock_bb, 0, 0)
        local m = panel._layout_metrics
        check(m.content_h <= sc.h, string.format("%s [%s] vertical overflow: %d > %d", sc.name, tab, m.content_h, sc.h))
        check(m.main_card_w <= m.card_w, string.format("%s [%s] main card horizontal overflow: %d > %d", sc.name, tab, m.main_card_w, m.card_w))
        check(m.hero_card_w <= m.card_w, string.format("%s [%s] hero card horizontal overflow: %d > %d", sc.name, tab, m.hero_card_w, m.card_w))
        check(pixel_count > 0, "expected 1-bit Weink halftone pixels painted")

        local cells = collectTapCells(panel)
        check(cells.appearance and cells.appearance._painted, "appearance accessible on " .. tab)
        if tab == "keys" then
            check(cells["remote_key:power"]._painted, "remote diagram reaches bottom power button")
            local face = mock_bb.last_image
            check_eq(face.file, PLUGIN_DIR .. "/kremote_lib/g9n9n.svg", "remote artwork path")
            local svg = assert(io.open(face.file, "r"))
            check(svg:read("*l"):find('viewBox="0 0 104 318"', 1, true), "remote coordinate space")
            svg:close()
            local targets = {}
            for id, cell in pairs(cells) do
                if id:match("^remote_key:") then
                    local d = cell.dimen
                    for other, rect in pairs(targets) do
                        check(d.x+d.w <= rect.x or rect.x+rect.w <= d.x or
                              d.y+d.h <= rect.y or rect.y+rect.h <= d.y, id .. " overlaps " .. other)
                    end
                    targets[id] = d
                end
            end
            for id, cx in pairs({power = 26, input = 74}) do
                local d = targets["remote_key:" .. id]
                check_eq(d.w, targets["remote_key:back"].w, "small key retains full tap area")
                check(math.abs(d.x+d.w/2 - (face.x+face.w*cx/104)) <= 1 and
                      math.abs(d.y+d.h/2 - (face.y+face.h*240/318)) <= 1, id .. " aligned to artwork")
            end
        else
            check(cells["toggle_service"] ~= nil and cells["toggle_service"]._painted, "toggle_service tap_cell painted")
        end
        check(cells["tab:voice"] ~= nil and cells["tab:voice"]._painted, "tab:voice tap_cell painted")
        check(cells["tab:ai"] ~= nil and cells["tab:ai"]._painted, "tab:ai tap_cell painted")
        local selected = cells["tab:" .. tab][1]
        check(selected.background == 0xE0 and selected[1][1].fgcolor == 0x33,
            "active tab uses a light fill and dark text")
    end
end

-- ---------------------------------------------------------------------------
-- 2. 交互验证：Tab 切换、Kproxy 一键联动、圆角弹窗分页、胶囊浮层、生命周期
-- ---------------------------------------------------------------------------
mock_screen_w, mock_screen_h, mock_scale = 1264, 1680, 2.0
do
    local Widgets = require("kremote_lib/ui_widgets")
    local full = Widgets.battery_badge(100):getSize()
    check(full.h <= 12 * mock_scale, "battery stays below the 14sp device title size")
    local empty_w, body_w
    local bb = setmetatable({
        paintRoundedRect = function(_, x, _, w) if x == 0 then body_w = w end end,
        lightenRect = function(_, _, _, w) empty_w = w end,
    }, { __index = mock_bb })
    for _, level in ipairs({ 0, 7, 50, 96, 100 }) do
        local badge = Widgets.battery_badge(level)
        local size = badge:getSize()
        check(size.w == full.w and size.h == full.h and size.w > size.h * 1.8,
            "battery keeps its horizontal silhouette at " .. level)
        check(badge[1].text == tostring(level) and badge[1].fgcolor == 0xFF,
            "battery uses white digits without a percent sign")
        empty_w = 0
        badge:paintTo(bb, 0, 0)
        check(math.abs(empty_w - body_w * (100 - level) / 100) <= 0.5,
            "battery shade reflects the remaining charge")
    end

    local st = mock_backend.getStatus()
    local dev = { address = st.device_address, name = st.device_name, connected = true, paired = true }
    local target
    local dialog = { running = true, status = st, onConnectDevice = function(_, addr) target = addr end }
    local function visibleText(widget)
        local text = widget.text or ""
        for _, child in ipairs(widget) do text = text .. visibleText(child) end
        return text
    end
    local function deviceRow(status, battery)
        local row = PanelDialog.buildDeviceRow(dialog, dev, 960, 104)
        local text = visibleText(row)
        check(not text:find(dev.address, 1, true) and text:find(status, 1, true),
            "device row hides the MAC and preserves " .. status)
        check((text:find("92", 1, true) ~= nil) == battery, "only show known charge on the connected remote")
        return collectTapCells(row)
    end
    deviceRow("已连接 ·", true)
    st.battery_level = -1
    deviceRow("已连接 ·", false)
    dev.connected, st.battery_level = false, 92
    deviceRow("已配对 ·", false)["dev_conn:" .. dev.address]:onTapKRemoteCell()
    check_eq(target, dev.address, "connection still targets the hidden address")
    dev.paired, dev.rssi = false, -65
    deviceRow("未配对 · 信号 -65 dBm", false)
end
do
    local tabs = plugin:openPanel()
    local function expectRefresh(action, expected, message)
        local before = #dirty_calls
        action()
        check_eq(#dirty_calls - before, 1, message .. " queues one repaint")
        local mode = dirty_calls[#dirty_calls].m
        if type(mode) == "function" then mode = mode() end
        check_eq(mode, expected, message)
    end
    -- Cross several of the old six-point flash thresholds.
    for cycle = 1, 10 do
        for _, name in ipairs({ "voice", "ai", "keys", "devices" }) do
            local cell = collectTapCells(tabs)["tab:" .. name]
            expectRefresh(function() cell:onTapKRemoteCell() end, "ui",
                "non-flashing tab switch " .. cycle .. " to " .. name)
            check_eq(tabs.active_tab, name, "tab selection changed")
        end
    end
    expectRefresh(function() tabs:onClose() end, "flashui", "clean up ghosting on panel exit")
    local manual = plugin:openPanel()
    expectRefresh(function() collectTapCells(manual).bot_full_refresh:onTapKRemoteCell() end,
        "full", "manual full refresh still works")
    manual:onClose()
end
local panel = plugin:openPanel()
panel:paintTo(mock_bb, 0, 0)
do
    local cell=collectTapCells(panel).pref_lan_input
    check(cell~=nil, "device tab has remote input settings")
    cell:onTapKRemoteCell()
    local settings=UIManager_obj:getNthTopWidget(1)
    check(settings.title=="远程输入" and #settings.options==4,"remote input settings has 4 switches")
    for i,key in ipairs({"lan_input_icon","lan_input_swipe"}) do
        check(plugin:getPref(key)==true and settings.options[i].active,"entry enabled by default")
        settings:activateOption(i)
        check(not plugin:getPref(key) and not settings.options[i].active,"entry switch off")
        settings:activateOption(i)
        check(plugin:getPref(key) and settings.options[i].active,"entry switch back on")
    end
    for idx,key in ipairs({"lan_input_pin","lan_input_confirm"}) do
        local i = idx + 2
        check(plugin:getPref(key)==false and not settings.options[i].active,"direct input by default")
        settings:activateOption(i)
        check(plugin:getPref(key) and settings.options[i].active, "independent preference switch")
        settings:activateOption(i)
        check(not plugin:getPref(key) and not settings.options[i].active,"switch off")
    end
    settings:onDismissChoice()
end
do
    local saved
    local form_panel = setmetatable({
        saveConfigField = function(_, mutate)
            saved = {}
            mutate(saved)
        end,
    }, { __index = PanelDialog })
    form_panel:openAIProfileForm({ api_key = "private-test-value" })
    local form = UIManager_obj:getNthTopWidget(1)
    check(form.options[4].text:find("private-test-value", 1, true) == nil, "profile summary masks key")
    form:activateOption(2)
    local editor = UIManager_obj:getNthTopWidget(1)
    check(editor.title == "接口地址" and editor.fields == nil, "keyboard edits one profile field at a time")
    check(form.closed and UIManager_obj:getNthTopWidget(2) == panel, "field editor replaces modal overview")
    editor.input = "https://example.test/v1"
    editor.buttons[1][2].callback()
    form = UIManager_obj:getNthTopWidget(1)
    check(form.cursor_idx == 2 and form.options[2].text:find(editor.input, 1, true) and not saved,
        "confirm restores the highlighted field with updated draft only")
    form:activateOption(3)
    editor = UIManager_obj:getNthTopWidget(1)
    editor.input = "discard"
    editor.buttons[1][1].callback()
    form = UIManager_obj:getNthTopWidget(1)
    check(form.cursor_idx == 3 and not form.options[3].text:find("discard", 1, true),
        "cancel returns to the highlighted model with its previous value")
    form:activateOption(6)
    check(saved.ai.endpoint == "https://example.test/v1" and saved.ai.model == "Qwen/Qwen2.5-7B-Instruct"
        and saved.ai.api_key == "private-test-value", "final save uses confirmed fields and original cancelled field")
end
local cells = collectTapCells(panel)
cells["tab:voice"]:onTapKRemoteCell()
check_eq(panel.active_tab, "voice", "switch to voice tab")
do
    local speech = require("kremote_lib/asr_profiles")
    local cfg = mock_backend:getConfig()
    cfg.ai = { api_key="reading-secret", proxy_url="reading-proxy" }
    check_eq(speech.find(nil).key,"siliconflow","service order does not change default")
    for _, pre in ipairs(speech.presets) do
        speech.select(cfg, pre.key)
        if pre.key ~= "siliconflow" then
            check_eq(cfg.asr.api_key, "", "new service starts without a key")
            check_eq(cfg.asr.proxy_url, "", "new service starts without a proxy")
        end
        cfg.asr.api_key = "private-" .. pre.key
        cfg.asr.proxy_url = "proxy-" .. pre.key
    end
    for _, pre in ipairs(speech.presets) do
        speech.select(cfg, pre.key)
        check_eq(cfg.asr.api_key, "private-" .. pre.key, "speech key restored")
        check_eq(cfg.asr.proxy_url, "proxy-" .. pre.key, "speech proxy restored")
        check(cfg.asr.profiles[pre.key] == nil, "active key not duplicated")
        for _,saved in pairs(cfg.asr.profiles) do check(not saved.profiles, "no recursive profiles") end
        check(cfg.ai.api_key=="reading-secret" and cfg.ai.proxy_url=="reading-proxy", "AI untouched by service switch")
    end
    local ali = {asr={preset="siliconflow", profiles={paraformer={preset="paraformer",api_key="speech"},
        qwen={preset="qwen",api_key=""}}}}
    speech.select(ali,"qwen")
    check(ali.asr.preset=="paraformer" and ali.asr.api_key=="speech","recover existing Bailian account")
    speech.setBailianModel(ali.asr,"qwen")
    check(ali.asr.endpoint:match("^https:") and ali.asr.model=="qwen-audio-3.1-asr-flash" and ali.asr.api_key=="speech","Bailian file model")
    speech.setBailianModel(ali.asr,"qwen_live")
    speech.select(ali,"doubao")
    speech.select(ali,"qwen")
    check(ali.asr.preset=="qwen_live" and ali.asr.endpoint:match("/inference$") and ali.asr.model=="qwen-audio-3.1-asr-flash-streaming" and ali.asr.api_key=="speech","restore selected Bailian live model")
    ali.asr.endpoint="wss://private.example/realtime"
    speech.setBailianModel(ali.asr,"paraformer")
    check_eq(ali.asr.api_key,"","never forward third-party credentials")
    local previousAli = {asr={preset="qwen_live",model="qwen3-asr-flash-realtime",api_key="active",
        endpoint="wss://dashscope.aliyuncs.com/api-ws/v1/realtime"}}
    speech.migrate(previousAli)
    check(previousAli.asr.model=="qwen-audio-3.1-asr-flash-streaming" and previousAli.asr.endpoint==speech.find("qwen_live").endpoint
        and previousAli.asr.api_key=="active", "upgrade live model when daemon is offline")
    local savedAli = {asr={preset="xfyun",profiles={qwen={preset="qwen",model="qwen3-asr-flash",api_key="saved",
        endpoint="https://ws-demo.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/chat/completions"}}}}
    speech.select(savedAli,"qwen")
    check_eq(savedAli.asr.endpoint,"https://ws-demo.cn-beijing.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation","file upgrade keeps workspace")
    speech.setBailianModel(savedAli.asr,"qwen_live")
    check(savedAli.asr.endpoint=="wss://ws-demo.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference" and savedAli.asr.api_key=="saved","keep same workspace for streaming")
    for _, id in ipairs({"qwen3", "qwen3_live"}) do
        speech.setBailianModel(savedAli.asr,id)
        speech.migrate(savedAli)
        speech.select(savedAli,"doubao")
        speech.migrate(savedAli)
        speech.select(savedAli,"qwen")
        local route = speech.find(id)
        check(savedAli.asr.preset==id and savedAli.asr.model==route.model and savedAli.asr.api_key=="saved"
            and savedAli.asr.endpoint==route.endpoint:gsub("dashscope%.aliyuncs%.com","ws-demo.cn-beijing.maas.aliyuncs.com"),
            "explicit Qwen 3 selection survives migration and switching services")
    end
    local oldAli = {asr={preset="qwen_live",api_key="active",profiles={
        paraformer={preset="paraformer",api_key="other"},qwen={preset="qwen",api_key="older"}}}}
    speech.migrate(oldAli)
    check(oldAli.asr.api_key=="active" and oldAli.asr.profiles.qwen_legacy.api_key=="older","preserve separate old accounts")
    oldAli.asr.api_key = ""
    speech.select(oldAli,"xfyun")
    speech.select(oldAli,"qwen")
    check(oldAli.asr.preset=="qwen_live" and oldAli.asr.api_key=="","cleared Bailian key stays cleared")
    local legacy = { asr={ preset="tencent", api_key="key", secret_id="id",
        profiles={ tencent_flash={preset="tencent_flash", secret_id="id", api_key="key", app_id="42"} }} }
    speech.migrate(legacy)
    check_eq(legacy.asr.app_id,"42","AppID from matching credentials")
    legacy.asr.app_id, legacy.asr.secret_id = "", "other"
    speech.migrate(legacy)
    check_eq(legacy.asr.app_id,"","do not combine two Tencent accounts")
    local saved = {asr={preset="siliconflow", profiles={tencent_flash={preset="tencent_flash", api_key="secret",app_id="8"}}}}
    speech.select(saved,"tencent")
    check(saved.asr.preset=="tencent" and saved.asr.api_key=="secret" and saved.asr.app_id=="8"
        and saved.asr.endpoint==speech.find("tencent").endpoint,"Flash upgrade restores credentials but uses automatic routing")
    speech.setTencentLive(saved.asr,true)
    speech.select(saved,"custom")
    speech.select(saved,"tencent")
    check(saved.asr.preset=="tencent_live" and saved.asr.api_key=="secret" and saved.asr.endpoint:match("^wss:"),"live opt-in survives switching profiles")
    speech.setTencentLive(saved.asr,false)
    check(saved.asr.preset=="tencent" and saved.asr.endpoint==speech.find("tencent").endpoint and saved.asr.api_key=="secret","return to automatic without re-entering keys")
    local custom = { endpoint="https://old.example/v1", api_key="private" }
    speech.setEndpoint(custom, "https://old.example/whisper")
    check_eq(custom.api_key, "private", "same host retains custom key")
    speech.setEndpoint(custom, "https://new.example/v1")
    check_eq(custom.api_key, "", "new host never receives the previous custom key")
    local customFields = speech.parameters("custom")
    check(customFields[1][1]=="model" and customFields[2][1]=="endpoint" and customFields[3][1]=="api_key"
        and customFields[3][4] and customFields[5][1]=="prompt", "custom exposes model URL secret language and prompt")
    do
        local urls = {
            doubao="https://console.volcengine.com/speech/app",
            tencent="https://console.cloud.tencent.com/asr",
            xfyun="https://console.xfyun.cn/",
            qwen="https://bailian.console.aliyun.com/cn-beijing/costing-balance/free-quota",
            siliconflow="https://cloud.siliconflow.cn/",
        }
        for _, service in ipairs(speech.presets) do
            local q=speech.quota{preset=service.key, api_key="private",endpoint=service.endpoint}
            check(q.url==urls[service.key] and q.text and not q.text:find("private"),"quota uses public URLs only")
        end
        for _, id in ipairs({"qwen","qwen_live","qwen3","qwen3_live","paraformer","siliconflow","custom"}) do
            local q=speech.quota{preset=id,endpoint="https://gateway.invalid/?token=private"}
            check(not q.url and not q.text:find("private"),"no QR or URL disclosure on custom gateway")
        end
        local q=speech.quota{preset="qwen3_live",endpoint="wss://ws-private.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime"}
        check(q.url==urls.qwen and q.detail=="qwen3-asr-flash-realtime","workspace only gets public QR")
        check(not speech.quota{preset="siliconflow",model="paid"}.text:find("SenseVoiceSmall"),"no free claim for a different model")
        check(speech.quota{preset="tencent"}.text:find("5,000") and not speech.quota{preset="tencent_live"}.text:find("5,000"),"separate Tencent allowances")
        collectTapCells(panel).asr_quota:onTapKRemoteCell()
        local notice=UIManager_obj:getNthTopWidget(1)
        check(notice.text:find("SenseVoiceSmall") and notice.ok_text=="控制台二维码","current quota in settings")
        local prev=package.loaded["ui/widget/qrmessage"]
        package.loaded["ui/widget/qrmessage"]=BaseWidget:extend{modal=true}
        notice:accept()
        local qr=UIManager_obj:getNthTopWidget(1)
        check(qr.text==urls.siliconflow and qr.width==qr.height and qr.width>0,"QR contains only public console address")
        UIManager_obj:close(qr)
        package.loaded["ui/widget/qrmessage"]={new=function() error("unavailable") end}
        collectTapCells(panel).asr_quota:onTapKRemoteCell()
        UIManager_obj:getNthTopWidget(1):accept()
        local fallback=UIManager_obj:getNthTopWidget(1)
        check_eq(fallback.text,urls.siliconflow,"plain address if QR support is missing")
        fallback:accept()
        package.loaded["ui/widget/qrmessage"]=prev
    end
    collectTapCells(panel).choose_asr_service:onTapKRemoteCell()
    local picker = UIManager_obj:getNthTopWidget(1)
    local names = {"豆包","阿里云百炼","腾讯云","科大讯飞","硅基流动","自定义"}
    check(#picker.options == #names and picker.options[5].active, "six speech services keep selected profile")
    for i, name in ipairs(names) do check_eq(picker.options[i].text, name, "service order") end
    picker:activateOption(3)
    check(panel.cfg.asr.preset=="tencent" and panel.cfg.asr.api_key=="", "switch to Tencent without copying old secret")
    collectTapCells(panel).edit_api_key:onTapKRemoteCell()
    local creds = UIManager_obj:getNthTopWidget(1)
    check(#creds.options==3 and creds.options[3].text:find("SecretKey"), "Tencent has one set of credentials")
    creds:activateOption(3)
    local secure = UIManager_obj:getNthTopWidget(1)
    check(secure.text_type=="password", "Tencent secret is private")
    secure.buttons[1][1].callback()
    collectTapCells(panel).edit_asr_params:onTapKRemoteCell()
    local tencent_form = UIManager_obj:getNthTopWidget(1)
    check(#tencent_form.options == 3 and tencent_form.options[3].text:find("边录边传",1,true), "live opt-in is in Tencent parameters")
    local old_get = mock_backend.getConfig
    mock_backend.getConfig = function() return panel.cfg end
    tencent_form:activateOption(3)
    check_eq(panel.cfg.asr.preset,"tencent_live","manual Tencent live opt-in")
    collectTapCells(panel).edit_asr_params:onTapKRemoteCell()
    UIManager_obj:getNthTopWidget(1):activateOption(3)
    check_eq(panel.cfg.asr.preset,"tencent","switch back to automatic")
    collectTapCells(panel).choose_asr_service:onTapKRemoteCell()
    UIManager_obj:getNthTopWidget(1):activateOption(2)
    check_eq(panel.cfg.asr.preset,"qwen","default Bailian file model")
    panel.cfg.asr.api_key = "speech"
    for i, model in ipairs(speech.bailianModels) do
        collectTapCells(panel).edit_asr_params:onTapKRemoteCell()
        local fields = UIManager_obj:getNthTopWidget(1)
        check(fields.options[1].text:find("识别模型") and fields.options[2].text:find("接口 URL"),"model picker before endpoint")
        fields:activateOption(1)
        local models = UIManager_obj:getNthTopWidget(1)
        check(#models.options == 5 and models.options[math.max(1,i-1)].active, "five models under one service")
        models:activateOption(i)
        collectTapCells(panel).asr_quota:onTapKRemoteCell()
        local quota=UIManager_obj:getNthTopWidget(1)
        local rule = i<=2 and "100 万 Token" or (i<=4 and "10 小时，90 天" or "每月 10 小时")
        check(quota.detail==speech.find(model.key).model and quota.text:find(rule,1,true),"quota matches selected model")
        quota:onDismissChoice()
        check(panel.cfg.asr.preset==model.key and panel.cfg.asr.api_key=="speech"
            and panel.cfg.asr.endpoint==speech.find(model.key).endpoint,"Bailian picker changes route with one key")
    end
    collectTapCells(panel).choose_asr_service:onTapKRemoteCell()
    check(UIManager_obj:getNthTopWidget(1).options[2].active,"Bailian highlighted for Paraformer")
    UIManager_obj:getNthTopWidget(1):activateOption(2)
    check_eq(panel.cfg.asr.preset,"paraformer","reselecting Bailian keeps live model")
    collectTapCells(panel).choose_asr_service:onTapKRemoteCell()
    UIManager_obj:getNthTopWidget(1):activateOption(4)
    collectTapCells(panel).edit_api_key:onTapKRemoteCell()
    for i, label in ipairs({"APPID","APISecret","APIKey"}) do
        local form = UIManager_obj:getNthTopWidget(1)
        check(form.options[i].text:find(label,1,true)==1, "XFYun fields follow the WebSocket console")
        form:activateOption(i)
        local editor = UIManager_obj:getNthTopWidget(1)
        if i > 1 then check_eq(editor.text_type,"password","XFYun credentials masked") end
        editor.input = "test-" .. label
        editor.buttons[1][2].callback()
    end
    UIManager_obj:close(UIManager_obj:getNthTopWidget(1))
    check(panel.cfg.asr.app_id=="test-APPID" and panel.cfg.asr.api_key=="test-APISecret"
        and panel.cfg.asr.secret_id=="test-APIKey","XFYun form preserves signing field mapping")
    mock_backend.getConfig = old_get
    panel.cfg = mock_backend:getConfig()
    panel:rebuildLayout()
    local function editASR()
        for page=1,panel._voice_total_pages do
            panel.voice_page = page
            panel:rebuildLayout()
            local edit = collectTapCells(panel).edit_asr_params
            if edit then
                edit:onTapKRemoteCell()
                return UIManager_obj:getNthTopWidget(1)
            end
        end
    end
    collectTapCells(panel).edit_api_key:onTapKRemoteCell()
    local key = UIManager_obj:getNthTopWidget(1)
    check(key.text_type == "password" and key.text_height, "speech key is hidden and leaves room for the visibility toggle")
    key.buttons[1][1].callback()
    local form = editASR()
    check(form and #form.fields == 3, "all ASR fields fit above the keyboard")
    form.buttons[1][1].callback()
    mock_screen_w, mock_screen_h = mock_screen_h, mock_screen_w
    panel:rebuildLayout()
    form = editASR()
    check(form and #form.options == 3, "short screen offers one ASR field at a time")
    form:activateOption(2)
    local field = UIManager_obj:getNthTopWidget(1)
    check_eq(field.title, "输入 ASR 接口 URL", "compact ASR editor opens above settings")
    field.buttons[1][1].callback()
    mock_screen_w, mock_screen_h = mock_screen_h, mock_screen_w
    panel:rebuildLayout()
end

-- 默认未安装 kproxy 插件时，语音页与 AI 预设菜单不展示任何网络代理入口
panel:paintTo(mock_bb, 0, 0)
cells = collectTapCells(panel)
check(cells["toggle_kproxy"] == nil and cells["edit_proxy"] == nil, "proxy controls hidden when kproxy plugin is not installed")
panel:openAIPresetTemplates()
do
    local ai_preset_dlg = UIManager_obj:getNthTopWidget(1)
    local has_ai_proxy_opt = false
    for _, opt in ipairs(ai_preset_dlg.options or {}) do
        if tostring(opt.text or ""):find("代理", 1, true) then has_ai_proxy_opt = true end
    end
    check(not has_ai_proxy_opt, "AI preset dialog hides proxy entry when kproxy is not installed")
    ai_preset_dlg:close()
end

-- 安装了 kproxy 插件时，语音页与 AI 预设菜单正常展示代理入口并可一键切换
package.loaded.pluginloader = { enabled_plugins = { { name = "kproxy" } } }
panel:rebuildLayout()
panel:paintTo(mock_bb, 0, 0)
cells = collectTapCells(panel)
check(cells["toggle_kproxy"] ~= nil and cells["edit_proxy"] ~= nil, "toggle_kproxy & edit_proxy present when kproxy is installed")
cells["toggle_kproxy"]:onTapKRemoteCell()
check_eq(panel.cfg.asr.proxy_url, "http://127.0.0.1:7890", "Kproxy proxy toggled on")
panel:openAIPresetTemplates()
do
    local ai_preset_dlg = UIManager_obj:getNthTopWidget(1)
    local has_ai_proxy_opt = false
    for _, opt in ipairs(ai_preset_dlg.options or {}) do
        if tostring(opt.text or ""):find("阅读 AI 网络代理", 1, true) then has_ai_proxy_opt = true end
    end
    check(has_ai_proxy_opt, "AI preset dialog shows proxy entry when kproxy is installed")
    ai_preset_dlg:close()
end
package.loaded.pluginloader = nil
panel:rebuildLayout()

cells["tab:ai"]:onTapKRemoteCell()
check_eq(panel.active_tab, "ai", "switch to standalone AI tab")
panel:paintTo(mock_bb, 0, 0)
cells = collectTapCells(panel)
check(cells["ai_add_channel"] ~= nil, "ai_add_channel button present on AI tab")


cells["tab:keys"]:onTapKRemoteCell()
check_eq(panel.active_tab, "keys", "switch to keys tab")
panel:paintTo(mock_bb, 0, 0)
cells = collectTapCells(panel)
do
    local function countBindings(c, gesture)
        local count = 0
        for id in pairs(c) do
            if id:match("^map_key:.-:" .. gesture .. "$") then count = count + 1 end
        end
        return count
    end
    check(countBindings(cells, "click") == 14, "all fourteen editable physical keys present")
    check(panel:onRemoteKey("down") and panel.selected_key == "up", "D-pad starts on upper ring")
    check(panel:onRemoteKey("up") and panel.selected_key == "input", "D-pad wraps to source key")
    panel:onRemoteKey("ok")
    local gesture_picker = UIManager_obj:getNthTopWidget(1)
    check(#gesture_picker.options == 2, "remote OK offers both supported source key gestures")
    gesture_picker:activateOption(2)
    local picker = UIManager_obj:getNthTopWidget(1)
    check(picker.title:find("信源/星号键 · 长按", 1, true), "remote gesture selection targets source long press")
    picker:close()
    panel:paintTo(mock_bb, 0, 0)
    cells = collectTapCells(panel)
    check(countBindings(cells, "long") == 10, "all ten long-press bindings present")
end
cells["map_gesture:long"]:onTapKRemoteCell()
local painted_texts_long = {}
local orig_text_paint = TextWidget.paintTo
TextWidget.paintTo = function(self, bb, x, y)
    painted_texts_long[#painted_texts_long + 1] = tostring(self.text or "")
    return orig_text_paint(self, bb, x, y)
end
panel:paintTo(mock_bb, 0, 0)
TextWidget.paintTo = orig_text_paint
cells = collectTapCells(panel)
check(cells["map_key:ok:long"] and not cells["map_key:down:long"], "only editable long presses expose bindings")
check(cells["keys_view"] == nil and cells["keys_next"] == nil and cells["keys_target_numbers"] == nil,
    "list view and target-number debug button removed from keys header")
do
    local joined = table.concat(painted_texts_long, " | ")
    check(not joined:find("上键", 1, true) and not joined:find("下键", 1, true)
        and not joined:find("左键", 1, true) and not joined:find("右键", 1, true)
        and not joined:find("仅可配置单击", 1, true),
        "long-press diagram hides D-pad labels and disabled placeholders")
end
cells["remote_key:ok"]:onTapKRemoteCell()
check_eq(panel.selected_key, "ok", "selected_key highlights active key while picker is open")
local long_picker = UIManager_obj:getNthTopWidget(1)
check(long_picker.title:find("OK 键 · 长按", 1, true), "physical target opens correct long press")
long_picker:onDismissChoice()
check_eq(panel.selected_key, nil, "cancelling key action picker clears selected_key highlight")

-- D-pad highlight also clears on blank tap or tab switch
check(panel:onRemoteKey("down") and panel.selected_key == "ok", "D-pad selects first available key in long mode")
panel:onTapBlank()
check_eq(panel.selected_key, nil, "tapping blank area clears selected_key highlight")
check(panel:onRemoteKey("down") and panel.selected_key == "ok", "D-pad selects key again")
panel:onSwitchTab("devices")
panel:onSwitchTab("keys")
check_eq(panel.selected_key, nil, "switching tabs and returning clears selected_key highlight")
collectTapCells(panel)["map_gesture:click"]:onTapKRemoteCell()
panel:paintTo(mock_bb, 0, 0)
cells = collectTapCells(panel)
check(cells["map_key:down:click"] ~= nil, "map_key button present")
cells["map_key:down:click"]:onTapKRemoteCell()

-- Verify Categorized ChoiceDialog opened (1-page root) -> enter Reading Nav category -> paginate & tap-outside close
local top_dlg = UIManager_obj:getNthTopWidget(1)
check(top_dlg ~= nil and top_dlg._card ~= nil, "Categorized ChoiceDialog opened")
local expected_categories = { "翻页与跳转", "书签与批注", "AI 阅读", "搜索与翻译",
    "屏幕与排版", "书架与书籍", "菜单与设备", "扩展动作" }
check_eq(#top_dlg.options, #expected_categories, "one two-column grid shows all eight sections")
for i, title in ipairs(expected_categories) do
    check_eq(top_dlg.options[i].text, title, "category at grid position " .. i)
end
check_eq(top_dlg.cursor_idx, 1, "current page-turn binding focuses navigation")
top_dlg:onRemoteKey("right", "click")
top_dlg:onRemoteKey("down", "click")
check_eq(top_dlg.cursor_idx, 4, "grid moves spatially to search")
top_dlg:onRemoteKey("ok", "click")
local search_dlg = UIManager_obj:getNthTopWidget(1)
check_eq(search_dlg.title, "搜索与翻译", "OK opens focused category")
search_dlg:onRemoteKey("back", "click")
top_dlg = UIManager_obj:getNthTopWidget(1)
check_eq(top_dlg.cursor_idx, 4, "Back restores the category just visited")
top_dlg:activateOption(1)
local cat_dlg = UIManager_obj:getNthTopWidget(1)
check_eq(#cat_dlg.options, 5, "navigation shortcuts contain only frequent actions")
check(cat_dlg.options[cat_dlg.cursor_idx].text == "下一页", "current action focused inside category")
cat_dlg:onRemoteKey("back", "click")
UIManager_obj:getNthTopWidget(1):activateOption(5)
cat_dlg = UIManager_obj:getNthTopWidget(1)
cat_dlg._card.dimen = { x = 100, y = 100, w = 400, h = 600 }
local last_dirty_target = nil
local orig_set_dirty = UIManager_obj.setDirty
UIManager_obj.setDirty = function(self_ui, widget_target, ...)
    last_dirty_target = widget_target
    return orig_set_dirty(self_ui, widget_target, ...)
end
check(cat_dlg:turnPage(1) == true, "Category ChoiceDialog paginated next page")
check_eq(last_dirty_target, "all", "ChoiceDialog page turn marks 'all' dirty to prevent underlying card ghosting")
UIManager_obj.setDirty = orig_set_dirty
cat_dlg._card.dimen = { x = 100, y = 200, w = 400, h = 300 }
cat_dlg:onTapClose(nil, { pos = { x = 20, y = 20 } })
check_eq(cat_dlg.closed, true, "Tapping outside ChoiceDialog card closes it cleanly")
UIManager_obj:getNthTopWidget(1):onRemoteKey("back", "click")
check(UIManager_obj:getNthTopWidget(1) == panel, "second Back returns to the remote drawing")

do
    local cfg = { key_map = { ["mute:click"] = "Back" } }
    local form = setmetatable({
        saveConfigField = function(_, mutate) mutate(cfg) end,
    }, { __index = PanelDialog })
    local function micOption(status, key)
        form.status = status
        form:openKeyActionPicker({ key = key, name = "电源键" }, cfg.key_map[key])
        UIManager_obj:getNthTopWidget(1):activateOption(7)
        local choices = UIManager_obj:getNthTopWidget(1)
        for i, item in ipairs(choices.options) do
            if item.text == "单点录音（再按结束）" then return choices, i end
        end
        return choices
    end
    local options, index = micOption({ connected = true, hid_version = "0x0110", voice_ready = true }, "power:click")
    check(index ~= nil, "genuine 0110 physical click offers a direct mic toggle")
    options:activateOption(index)
    check_eq(cfg.key_map["power:click"], "KRemoteToggleMicrophone", "mic binding is a daemon command")
    check_eq(cfg.key_map["mute:click"], "Back", "mic binding changes only selected key")
    options, index = micOption({}, "power:click")
    check(options.options[index].active and options.subtitle:find("0x0110", 1, true), "offline mic binding is readable and scoped to genuine 0x0110")
    options:close()
    options, index = micOption({ connected = true, hid_version = "0x011B", voice_ready = true }, "power:click")
    check(index == nil, "compatible 0x011B clone has no single-tap mic shortcut")
    options:close()
    options, index = micOption({ connected = true, hid_version = "0x0110", voice_ready = true }, "power:long")
    check(index == nil, "single tap mic shortcut applies to ordinary clicks")
    options:close()
end

-- Verify floating capsule toast & VirtualKeyboard injection
VoiceInject.showToast("正在聆听", 2, "●")
run_scheduled() -- toast auto-dismiss timer
local fake_input_val = ""
local fake_vk = {
    inputbox = {
        addChars = function(_, txt) fake_input_val = fake_input_val .. txt end,
    },
}
table.insert(UIManager_obj._window_stack, { widget = fake_vk })
check(VoiceInject.injectText("你好 KOReader", {}) == true, "injectText into active VirtualKeyboard")
check_eq(fake_input_val, "你好 KOReader", "injected UTF-8 text")

-- Verify voice command execution when no inputbox on screen
run_scheduled() -- close "语音已输入" toast
table.remove(UIManager_obj._window_stack)
local prev_events = #sent_events
check(VoiceInject.injectText("下一页。", { voice_commands = true }) == true, "voice command recognized")
check_eq(#sent_events, prev_events + 1, "GotoViewRel event sent")
check_eq(sent_events[#sent_events].name, "GotoViewRel", "event name is GotoViewRel")

-- Verify EventServer TCP chunk reassembly & escaped-quote fallback JSON decoding
check(#tcp_servers >= 1 and type(tcp_servers[#tcp_servers].receiveCallback) == "function", "EventServer registered receiveCallback")
local srv_cb = tcp_servers[#tcp_servers].receiveCallback
table.insert(UIManager_obj._window_stack, { widget = fake_vk })
fake_input_val = ""
srv_cb("POST /koreader/voice/text HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: 48\r\n\r\n{\"text\":\"鲁迅说：", "mock_client_1")
check_eq(fake_input_val, "", "chunk 1 alone must wait for remaining Content-Length")
srv_cb("\\\"希望本无所谓有\\\"\"}", "mock_client_1")
check_eq(fake_input_val, "鲁迅说：\"希望本无所谓有\"", "chunked JSON with escaped quotes reassembled and injected")
table.remove(UIManager_obj._window_stack)

-- Regression test for KOReader stock SimpleTCPServer format: header string WITHOUT double \r\n\r\n
-- and client table supplying POST body via client:receive(n)!
local prev_ev_cnt = #sent_events
local mock_sock_client = {
    send = function() end,
    close = function() end,
}
-- Ensure no modal PanelDialog is intercepting Reader GotoViewRel
UIManager_obj._window_stack = {}
srv_cb("GET /koreader/event/GotoViewRel/1 HTTP/1.0\r\nHost: 127.0.0.1:8766\r\n", mock_sock_client)
check_eq(#sent_events, prev_ev_cnt + 1, "SimpleTCPServer single-CRLF GET GotoViewRel/1 must dispatch immediately")
check_eq(sent_events[#sent_events].name, "GotoViewRel", "dispatched GotoViewRel event")

table.insert(UIManager_obj._window_stack, { widget = fake_vk })
fake_input_val = ""
local post_body = '{"text":"0x011B语音上屏"}'
local mock_post_client = {
    receive = function(_, n) return post_body:sub(1, n) end,
    send = function() end,
    close = function() end,
}
srv_cb("POST /koreader/voice/text HTTP/1.0\r\nContent-Length: " .. tostring(#post_body) .. "\r\n", mock_post_client)
check_eq(fake_input_val, "0x011B语音上屏", "SimpleTCPServer header-only callback reads POST body from client:receive(n)")
table.remove(UIManager_obj._window_stack)

-- Suspend stops input before sleep. Resume restores the listener first.
do
    local events = require("kremote_lib/event_server")
    local signals = {}
    local running = mock_backend.isDaemonRunningFast
    mock_backend.setSuspended = function(_, sleep)
        if not sleep then check(events.isRunning(), "restore receiver before reconnect") end
        signals[#signals+1] = sleep and "sleep" or "wake"
        return true
    end
    plugin:onSuspend()
    check(not events.isRunning(), "stop receiver during suspend")
    plugin:onResume()
    check_eq(table.concat(signals, ","), "sleep,wake", "power notifications")
    plugin:onSuspend()
    mock_backend.isDaemonRunningFast = function() return false end
    plugin:onResume()
    check(not events.isRunning() and #signals == 3, "resume cannot restart a stopped service")
    mock_backend.isDaemonRunningFast = running

    -- Thawing daemon after deep sleep: retries twice (0.5s then 1.8s), and aborts if re-suspended.
    _G.__scheduled = {}
    local wake_attempts = 0
    mock_backend.setSuspended = function(_, sleep)
        if sleep then return true end
        wake_attempts = wake_attempts + 1
        return wake_attempts >= 3
    end
    plugin:onResume()
    check_eq(wake_attempts, 1, "initial resume attempt on thaw")
    check_eq(#_G.__scheduled, 1, "first retry scheduled at 0.5s")
    local r1 = table.remove(_G.__scheduled, 1)
    r1()
    check_eq(wake_attempts, 2, "0.5s retry executed")
    check_eq(#_G.__scheduled, 1, "second retry scheduled at 1.8s")
    local r2 = table.remove(_G.__scheduled, 1)
    r2()
    check_eq(wake_attempts, 3, "1.8s fallback retry succeeded")
    check_eq(#_G.__scheduled, 0, "no further retry after success")

    wake_attempts = 0
    plugin:onResume()
    check_eq(#_G.__scheduled, 1, "retry armed before immediate re-suspend")
    plugin:onSuspend()
    local stale_retry = table.remove(_G.__scheduled, 1)
    stale_retry()
    check_eq(wake_attempts, 1, "stale retry must not wake daemon after a new suspend")

    mock_backend.setSuspended = nil
    plugin:startEventServer()
end

-- Verify lifecycle: onCloseWidget does NOT stop daemon; onExit DOES stop daemon
local stop_calls = 0
mock_backend.stopDaemon = function() stop_calls = stop_calls + 1; return true, "stopped" end
plugin:onCloseWidget()
check_eq(stop_calls, 0, "onCloseWidget must not stop daemon")
plugin:onExit()
check_eq(stop_calls, 1, "onExit stops daemon when stop_on_exit=true")

-- ---------------------------------------------------------------------------
-- 3. 回归验证：真机 rapidjson.null (userdata) 绝不能导致 buildHeroCard / 任意 Tab 闪退
-- ---------------------------------------------------------------------------
local Backend = require("kremote_lib/backend")
-- Update notices share a modal layer and must release Trapper on cancellation.
;(function()
    local saved_trap = package.loaded["ui/trapper"]
    local function top() return UIManager_obj:getNthTopWidget(1) end
    local mode, cancel, events = nil, false, {}
    local backend = setmetatable({
        updateCommand = function(_, action)
            events[#events+1] = action
            return action
        end,
    }, {__index = mock_backend})
    local test_panel = PanelDialog:new{backend = backend}
    UIManager_obj:show(test_panel)
    package.loaded["ui/trapper"] = {
        wrap = function(_, fn) fn() end,
        dismissablePopen = function(_, action, progress)
            check(top() == progress and progress.modal and progress.busy, "custom progress above panel")
            check_eq(action, mode, "expected update phase")
            progress:paintTo(mock_bb, 0, 0)
            local card = progress._card.dimen
            check(card.x > 0 and card.y > 0 and card.y + card.h < mock_screen_h, "progress centered within screen")
            if cancel then
                local dismissed = 0
                progress.dismiss_callback = function() dismissed = dismissed + 1 end
                collectTapCells(progress).notice_cancel:onTapKRemoteCell()
                progress:onDismissChoice()
                check_eq(dismissed, 1, "cancellation releases Trapper exactly once")
                return false
            end
            return true, "result"
        end,
    }
    mode, cancel = "check", true
    test_panel:checkUpdate()
    check(top() == test_panel and not test_panel._update_progress, "cancel removes progress without an error dialog")
    cancel = false
    mock_next_json_val = {error="请检查 settings/kremote/github.token 的读取权限。"}
    test_panel:checkUpdate()
    local err = top()
    check(err.title == "无法检查更新" and err.detail == "settings/kremote/github.token", "token path separate from explanation")
    local function checkFocus(selected, other)
        local controls = collectTapCells(err)
        local frame = controls[selected][1]
        check(frame.background == 0xE0 and frame[1][1].fgcolor == 0x33, "notice focus stays light with dark lettering")
        check(controls[other][1].background == 0xFF, "inactive notice action stays white")
    end
    checkFocus("notice_ok", "notice_cancel")
    err:onRemoteKey("left", "click")
    checkFocus("notice_cancel", "notice_ok")
    check_eq(UIManager_obj:getNthTopWidget(2),test_panel,"error replaces progress")
    mock_next_json_val = {version=Backend.VERSION}
    collectTapCells(err).notice_ok:onTapKRemoteCell()
    check(err.closed and top().title == "已是最新版本", "retry from error to current version")
    top():onRemoteKey("back", "click")
    mock_next_json_val = {version="v99.1.0", digest="mock", notes="- 测试更新"}
    test_panel:checkUpdate()
    check(top().cancel_selected and top().text:find("测试更新"), "new version asks before download")
    top():onRemoteKey("ok","click")
    check(top()==test_panel and events[#events]=="check", "default remote choice leaves release untouched")
    test_panel:checkUpdate()
    mode, cancel = "download", true
    top():onRemoteKey("right","click")
    top():onRemoteKey("ok","click")
    check(top()==test_panel and events[#events]=="download" and not test_panel._updated, "cancel download skips installation")

    -- 安装完成后弹窗提供「立即重启 KOReader」与「稍后重启」，一键安全保存阅读进度并重启 KOReader
    mode, cancel = "check", false
    local saved_popen = io.popen
    io.popen = function(cmd)
        events[#events + 1] = cmd
        return {
            read = function() return '{"version":"v99.1.0"}' end,
            close = function() return true, "exit", 0 end,
        }
    end
    mock_next_json_val = { version = "v99.1.0", digest = "mock", notes = "- 测试更新" }
    test_panel:checkUpdate()
    mode = "download"
    top():onRemoteKey("right", "click")
    top():onRemoteKey("ok", "click")
    io.popen = saved_popen
    local done_dlg = top()
    check_eq(done_dlg.title, "更新已安装", "installed notice shown after install")
    check_eq(done_dlg.ok_text, "立即重启 KOReader", "installed notice primary action is immediate restart")
    check_eq(done_dlg.cancel_text, "稍后重启", "installed notice secondary action is restart later")
    check(not done_dlg.cancel_selected, "immediate restart button is focused by default for remote OK")
    done_dlg:paintTo(mock_bb, 0, 0)
    collectTapCells(done_dlg).notice_cancel:onTapKRemoteCell()
    check_eq(top(), test_panel, "restart later returns to panel")
    test_panel:paintTo(mock_bb, 0, 0)
    collectTapCells(test_panel).check_update:onTapKRemoteCell()
    check_eq(top().title, "更新已安装", "tapping header update pill reopens restart prompt")

    local exit_or_restart_called = false
    local restart_ko_called = false
    local saved_restart = UIManager_obj.restartKOReader
    UIManager_obj.restartKOReader = function() restart_ko_called = true end
    test_panel.plugin = {
        settings = { flush = function() end },
        ui = {
            menu = {
                exitOrRestart = function(_, cb)
                    exit_or_restart_called = true
                    if cb then cb() end
                end,
            },
        },
    }
    top():onRemoteKey("ok", "click")
    UIManager_obj.restartKOReader = saved_restart
    check(test_panel.closed and exit_or_restart_called and restart_ko_called,
        "immediate restart closes panel, saves open book via exitOrRestart, and restarts KOReader")

    test_panel = PanelDialog:new{ backend = backend }
    UIManager_obj:show(test_panel)
    mock_next_json_val = nil
    test_panel:onForgetDevice("mock")
    top():onRemoteKey("ok","click")
    check(top()==test_panel, "remote OK defaults to retaining a pairing")
    test_panel:onDeleteAIChannel{profile_index=1,name="测试",model="model"}
    top():paintTo(mock_bb,0,0)
    top():onTapClose(nil,{pos={x=0,y=0}})
    check(top()==test_panel, "dismiss deletion without saving changes")
    test_panel:onClose()
    package.loaded["ui/trapper"] = saved_trap
end)()

mock_next_json_val = {
    devices = mock_json_null,
    paired_devices = mock_json_null,
    last_error = mock_json_null,
    last_transcript = mock_json_null,
    key_map = mock_json_null,
    asr = {
        preset = "siliconflow",
        api_key = mock_json_null,
        proxy_url = mock_json_null,
    },
}
local dec_ok, cleaned_tbl = Backend.safeJsonDecode('{"devices":null}')
mock_next_json_val = nil
check(dec_ok and type(cleaned_tbl) == "table", "safeJsonDecode returned table")
check(cleaned_tbl.devices == nil, "rapidjson.null devices stripped to nil")
check(cleaned_tbl.last_error == nil, "rapidjson.null last_error stripped to nil")
check(cleaned_tbl.asr.api_key == nil, "nested rapidjson.null api_key stripped to nil")
check_eq(Backend.maskKey(mock_json_null), "", "maskKey tolerates userdata null")

-- Even if raw userdata slips into status/cfg directly, all 3 tabs must render cleanly
local null_backend = {
    isDaemonRunningFast = function() return true, "1234" end,
    getStatus = function()
        return {
            connected = false,
            paired_devices = mock_json_null,
            last_error = mock_json_null,
            last_transcript = mock_json_null,
        }
    end,
    getConfig = function()
        return {
            devices = mock_json_null,
            key_map = mock_json_null,
            asr = {
                preset = "siliconflow",
                api_key = mock_json_null,
                proxy_url = mock_json_null,
            },
        }
    end,
    saveConfig = function(_, cfg) return { ok = true, config = cfg }, nil end,
}
for _, tab in ipairs({ "devices", "voice", "ai", "keys" }) do
    local p_null = PanelDialog:new{
        plugin = plugin,
        backend = null_backend,
        active_tab = tab,
    }
    p_null:paintTo(mock_bb, 0, 0)
    check(p_null._layout_metrics.content_h <= mock_screen_h, "userdata-null guard layout ok on tab " .. tab)
end


-- ---------------------------------------------------------------------------
-- 4. v0.1.3 零卡死：异步任务 + 状态轮询 + 翻页合并 + 超时钳制
-- ---------------------------------------------------------------------------
_G.__scheduled = {}
local async_calls = {}
local task_state = { busy_task = "scan", task_seq = 7, scan_results = {} }
local async_backend = {
    isDaemonRunningFast = function() return true, "1234" end,
    getStatus = function()
        local st = { connected = true, device_address = "02:00:00:00:00:01", battery_level = 88 }
        for k, v in pairs(task_state) do st[k] = v end
        return st
    end,
    getConfig = mock_backend.getConfig,
    saveConfig = mock_backend.saveConfig,
    scan = function(_, ms) table.insert(async_calls, "scan"); return { ok = true, async = true, task_seq = 7 }, nil end,
    cancelTask = function() table.insert(async_calls, "cancel"); return { ok = true }, nil end,
}
local ap = PanelDialog:new{ plugin = plugin, backend = async_backend, active_tab = "devices" }
check_eq(#_G.__scheduled, 0, "zero idle status poller scheduled when no async task is active")
ap:onScanDevices()
check_eq(async_calls[1], "scan", "scan triggered via async backend call")
check(ap._task ~= nil and ap._task.seq == 7, "polled task registered with task_seq")
check(#_G.__scheduled == 1, "exactly one poller pending after starting task (no duplicates)")
run_scheduled()
check(ap._task ~= nil, "task still running while busy_task non-empty")
task_state = { busy_task = "", task_seq = 7, task_ok = true, task_message = "扫描完成：发现 1 台蓝牙设备",
    scan_results = { { address = "02:00:00:00:00:01", addr_type = 0, name = "Chromecast Remote", rssi = -50 } } }
run_scheduled()
check(ap._task == nil, "task finished after busy_task cleared")
check_eq(ap.feedback_text, "扫描完成：发现 1 台蓝牙设备", "task_message shown in banner")
check_eq(#ap.scan_devices, 1, "scan_results copied from /status")
check_eq(#_G.__scheduled, 0, "status poller stops automatically once async task completes (zero idle polling)")
ap:onClose()
check_eq(#_G.__scheduled, 0, "poller unscheduled on close")

-- Backend clamps every UI-thread HTTP timeout to <= 0.6s and uses ?async=1
local seen = {}
package.loaded["socket.http"].request = function(req)
    table.insert(seen, { url = req.url, timeout = package.loaded["socket.http"].TIMEOUT })
    return nil, "mock"
end
local be = Backend:new()
be:scan(5000); be:pair("AA", 0, "x"); be:connect("AA", 0); be:testASR(); be:getStatus()
for _, r in ipairs(seen) do
    check(r.timeout <= 0.6, "UI-thread HTTP timeout clamped: " .. r.url)
end
check(seen[1].url:find("/scan?async=1", 1, true) ~= nil, "scan uses ?async=1")
check(seen[3].url:find("/connect?async=1", 1, true) ~= nil, "connect uses ?async=1")
check(seen[4].url:find("/test/asr?async=1", 1, true) ~= nil, "ASR connectivity check is nonblocking")

-- Rapid page turns within one tick coalesce into a single GotoViewRel render
local EventServer = require("kremote_lib/event_server")
local real_nextTick = UIManager_obj.nextTick
local ticks = {}
UIManager_obj.nextTick = function(_, fn) table.insert(ticks, fn) end
UIManager_obj._window_stack = {}
local before = #sent_events
for _ = 1, 5 do EventServer.queuePageTurn(1) end
check_eq(#ticks, 1, "5 rapid page turns schedule only one flush")
check_eq(EventServer._pendingPageDelta(), 5, "page deltas accumulated")
ticks[1]()
UIManager_obj.nextTick = real_nextTick
check_eq(#sent_events, before + 1, "coalesced into one GotoViewRel event")
check_eq(sent_events[#sent_events].args and sent_events[#sent_events].args[1] or sent_events[#sent_events][1], 5, "coalesced delta = 5")

-- ---------------------------------------------------------------------------
-- 5. v0.1.4 回归验证：pinyinime / KOReader util.wrapMethod 包装下输入框识别与注入
-- ---------------------------------------------------------------------------
local WrappedFunction_mt = {
    __call = function(self, ...)
        if self.before_callback then
            self.before_callback(self.target_table, ...)
        end
        if self.func then
            return self.func(...)
        end
    end,
}
local function mockWrapMethod(tbl, field, new_fn, before_cb)
    local old_fn = tbl[field]
    local wrapped = setmetatable({
        target_table = tbl,
        old_func = old_fn,
        before_callback = before_cb,
        func = new_fn or old_fn,
        raw_method_call = function(self, ...)
            return self.old_func(self.target_table, ...)
        end,
    }, WrappedFunction_mt)
    tbl[field] = wrapped
    return wrapped
end

local ime_buf = ""
local ime_preedit = "ni"
local ime_box = {
    addChars = function(_, txt) ime_buf = ime_buf .. txt end,
}
-- Simulate pinyinime.koplugin wrapping addChars (turning type(addChars) into "table")
-- and hooking onSwitchingKeyboardLayout to flush pending pinyin preedit.
mockWrapMethod(ime_box, "addChars", function(_, txt)
    -- Simulate pinyinime hijacking single lowercase ASCII letters into preedit if raw_method_call isn't used
    if #txt == 1 and txt:match("^[a-z]$") then
        ime_preedit = ime_preedit .. txt
    else
        ime_box.addChars:raw_method_call(txt)
    end
end, nil)
mockWrapMethod(ime_box, "onSwitchingKeyboardLayout", nil, function()
    if ime_preedit ~= "" then
        ime_box.addChars:raw_method_call("[" .. ime_preedit .. "]")
        ime_preedit = ""
    end
end)

check_eq(type(ime_box.addChars), "table", "pinyinime util.wrapMethod turns addChars into table")
UIManager_obj._window_stack = { { widget = { inputbox = ime_box } } }
check(VoiceInject.injectText("今天读书心得", {}) == true, "injects into pinyinime-wrapped VirtualKeyboard instead of QuickNote")
run_scheduled()
check_eq(ime_preedit, "", "pending pinyin preedit flushed before voice injection")
check_eq(ime_buf, "[ni]今天读书心得", "committed preedit + voice transcript inserted cleanly")
check_eq(#UIManager_obj._window_stack, 1, "QuickNote dialog NOT opened on top of existing inputbox")

-- Even a single lowercase ASCII letter ("a") must commit directly rather than entering pinyin preedit
check(VoiceInject.injectText("a", {}) == true, "single ASCII letter injected into wrapped inputbox")
run_scheduled()
check_eq(ime_preedit, "", "single ASCII voice transcript must not enter pinyin preedit")
check_eq(ime_buf, "[ni]今天读书心得a", "single ASCII voice transcript committed directly")

-- MultiInputDialog (keyboard hidden, focused_field_idx = 2) + FormDialog detached dummy _input_widget guard
local field1_buf, field2_buf, dummy_buf = "", "", ""
local field1 = { addChars = function(_, t) field1_buf = field1_buf .. t end }
local field2 = { focused = true, addChars = function(_, t) field2_buf = field2_buf .. t end }
mockWrapMethod(field2, "addChars", nil, nil)
local multi_dlg = {
    { field1, field2 },
    input_fields = { field1, field2 },
    focused_field_idx = 2,
}
local detached_dummy_box = { addChars = function(_, t) dummy_buf = dummy_buf .. t end }
local form_dlg_on_top = {
    { { text = "Just buttons, detached _input_widget" } },
    _input_widget = detached_dummy_box,
}
UIManager_obj._window_stack = {
    { widget = multi_dlg },
    { widget = form_dlg_on_top },
}
check(VoiceInject.injectText("第二栏内容", {}) == true, "skips FormDialog detached dummy and injects into MultiInputDialog field 2")
run_scheduled()
check_eq(dummy_buf, "", "detached FormDialog dummy _input_widget untouched")
check_eq(field1_buf, "", "unfocused field 1 untouched")
check_eq(field2_buf, "第二栏内容", "focused field 2 received voice text")
do
    local lan = require("kremote_lib/lan_input")
    local d = require("device")
    local oldKindle = d.isKindle
    d.isKindle = function() return true end
    local nextEvent,closed,options
    local function top() return UIManager_obj:getNthTopWidget(1) end
    local instance={ensureWifiReady=function(_,cb)cb()end,backend={
        startRemoteInput=function(_,opts)
            options=opts
            closed=false
            return { close=function()closed=true end, poll=function()return nextEvent end }
        end,
    }}
    lan.setup(instance)
    local native=require("ui/widget/inputdialog")
    local first=native:new{title_bar_left_icon="other"}
    check_eq(first.title_bar_left_icon,"other","native title action preserved")
    check(not native:new{readonly=true}._kremote_lan_button,"read-only title untouched")
    local editor=native:new{input="old"}
    UIManager_obj:show(editor)
    local box=editor._input_widget
    box.text,box.is_password_type="old",true
    box.setText=function(self,text)self.text=text end
    nextEvent={state="streaming",url="http://127.0.0.1:8089/",qr="test"}
    editor.title_bar_left_icon_tap_callback()
    check(options.require_pin==false and top().detail==nextEvent.url and not top().text:find("配对码"), "direct QR and URL without a PIN")
    nextEvent={state="received",text="auto",mode="replace"}
    run_scheduled()
    check(not options.confirm and box.text=="auto" and top()==editor and closed,"direct fill without confirmation or submission")
    box.text="old"
    instance.getPref=function(_,key) return key=="lan_input_pin" or key=="lan_input_confirm" or key=="lan_input_icon" or key=="lan_input_swipe" end
    nextEvent={state="streaming",url="http://127.0.0.1:8089/",pin="123456",qr="test"}
    check_eq(editor.title_bar_left_icon,"kremote_lan_input","custom wireless keyboard icon marker on ordinary KOReader dialog")
    check(type(editor.title_bar_left_icon_hold_callback)=="function","long-press hint callback attached")
    editor.title_bar_left_icon_tap_callback()
    check(options.confirm and options.require_pin, "confirmation and PIN enabled on next connection")
    check(options.kindle, "Kindle requests scoped LAN access")
    d.isKindle = function() return false end
    check(options.secret and not options.text and not options.pin and not closed,"passes only type to receiver")
    check(top().detail:find("123 456") and top().detail:find("8089"),"manual pairing on devices without QR")
    nextEvent={state="streaming",paired=true}
    run_scheduled()
    check(top().title=="设备已连接" and not top().detail,"hide PIN once paired")
    nextEvent={state="received",text="key-new",mode="replace"}
    run_scheduled()
    check(closed and box.text=="old" and not top().text:find("key-new"),"secret is hidden and pending approval")
    top():accept()
    check(box.text=="key-new" and box.is_text_edited,"only confirmation replaces field")
    nextEvent=nil
    editor.title_bar_left_icon_tap_callback()
    top():onDismissChoice()
    check(not options.kindle, "other devices skip Kindle network rules")
    d.isKindle = oldKindle
    check(closed and top()==editor,"cancel stops network worker")
    editor.title_bar_left_icon_tap_callback()
    lan.cancel()
    check(closed and top()==editor,"suspend tears down receiver")
    UIManager_obj:close(editor)
    UIManager_obj._window_stack={{widget=multi_dlg}}
    local input=require("ui/widget/inputtext")
    check_eq(input.onSwipeTextBox(field2,nil,{direction="west"}),"original swipe","other gestures preserved")
    nextEvent={state="received",text="！",mode="insert"}
    instance.getPref=function(_,key) return key=="lan_input_icon" or key=="lan_input_swipe" end
    input.onSwipeTextBox(field2,nil,{direction="east"})
    check(top()==multi_dlg,"automatic insert returns to original form")
    instance.getPref=function(_,key) return key=="lan_input_confirm" or key=="lan_input_icon" or key=="lan_input_swipe" end
    check(field2_buf=="第二栏内容！" and field1_buf=="","insert in focused form field through IME")
    lan.open(field2)
    top():onDismissChoice()
    check_eq(field2_buf,"第二栏内容！","discard edit")
    mock_clipboard = ""
    lan.open(field2)
    multi_dlg.focused_field_idx=1
    top():accept()
    check(field1_buf=="" and field2_buf=="第二栏内容！","stale submission never reaches another field")
    check_eq(top().title,"远程输入未自动填入","offers clipboard salvage for non-secret text")
    top():accept()
    check_eq(mock_clipboard,"！","salvaged non-secret text copied to clipboard")
    lan.setup(plugin)
end
UIManager_obj._window_stack = {}

-- ---------------------------------------------------------------------------
-- 6. v0.2.1 端到端验证：独立多渠道 AI 配置 + 阅读 AI 工具箱 + 多轮语音 AI + 遥控光标选词/划线切换 + Dispatcher 全量桥接
-- ---------------------------------------------------------------------------
local AIChat = require("kremote_lib/ai_chat")
local CursorNav = require("kremote_lib/cursor_nav")
local DispatcherBridge = require("kremote_lib/dispatcher_bridge")

-- 6.1 独立 AI 配置解析（密钥和代理与语音完全独立）
local sf_ai = AIChat.resolveActiveProvider({
    ai = {
        preset = "siliconflow",
        endpoint = "https://api.siliconflow.cn/v1/chat/completions",
        api_key = "",
        model = "Qwen/Qwen2.5-7B-Instruct",
    },
    asr = {
        api_key = "sk-sf-shared-key",
        proxy_url = "http://127.0.0.1:7890",
    },
})
check_eq(sf_ai.api_key, "", "AI never borrows a speech key")
check_eq(sf_ai.proxy_url, "", "AI never borrows a speech proxy")

local custom_ai = AIChat.resolveActiveProvider({
    ai = {
        preset = "主力渠道",
        handler = "openai",
        endpoint = "https://custom.example.com/v1/chat/completions",
        api_key = "sk-custom-key",
        model = "gemini-2.5-flash",
    },
    asr = { api_key = "sk-sf-shared-key" },
})
check_eq(custom_ai.source_label, "主力渠道", "custom saved profile name shown as source_label")
check_eq(custom_ai.model, "gemini-2.5-flash", "resolved custom AI model")
check_eq(custom_ai.api_key, "sk-custom-key", "resolved custom AI api_key")

-- 6.2 构造带 3 句可见正文与既有划线的模拟 ReaderUI，测试遥控光标选词 + 语音记批注 + 针对选段多轮语音问 AI
local mock_annotations = {}
local mock_doc_sentences = {
    { y_max = 500, pos0 = "xp_s1_0", pos1 = "xp_s1_1", text = "第一句：人是生而自由的，却无往不在枷锁之中。" },
    { y_max = 950, pos0 = "xp_s2_0", pos1 = "xp_s2_1", text = "第二句：自以为是其他一切的主人的人，反而比其他一切更是奴隶。" },
    { y_max = 1500, pos0 = "xp_s3_0", pos1 = "xp_s3_1", text = "第三句：这种变化是怎样形成的，我不知道。" },
}
local xp_rank = { xp_s1_0 = 1, xp_s1_1 = 2, xp_s2_0 = 3, xp_s2_1 = 4, xp_s3_0 = 5, xp_s3_1 = 6 }
local mock_reader_ui = {
    rolling = true,
    screen_w = 1264,
    screen_h = 1680,
    doc_props = { title = "社会契约论", authors = "卢梭" },
    getCurrentPage = function() return 18 end,
    handleEvent = function(_, ev) table.insert(sent_events, ev); return true end,
    annotation = {
        annotations = mock_annotations,
        addItem = function(_, item)
            table.insert(mock_annotations, item)
            return #mock_annotations
        end,
        onAnnotationsModified = function() end,
    },
    view = {
        highlight = {
            temp = {},
            visible_boxes = {},
        },
    },
    highlight = {
        selected_text = nil,
        clear = function(self) self.selected_text = nil end,
        writePdfAnnotation = function() end,
        saveHighlight = function(self)
            if not self.selected_text then return nil end
            local item = {
                text = self.selected_text.text,
                pos0 = self.selected_text.pos0,
                pos1 = self.selected_text.pos1,
                drawer = "lighten",
            }
            table.insert(mock_annotations, item)
            return #mock_annotations
        end,
    },
    document = {
        getPageCount = function() return 200 end,
        getTextFromPositions = function(_, _, _)
            return { text = mock_doc_sentences[1].text .. "\n" .. mock_doc_sentences[2].text .. "\n" .. mock_doc_sentences[3].text }
        end,
        getWordFromPosition = function(_, pos)
            for _, s in ipairs(mock_doc_sentences) do
                if pos.y <= s.y_max then
                    return { word = s.text, pos0 = s.pos0, pos1 = s.pos1 }
                end
            end
            return nil
        end,
        extendXPointersToSentenceSegment = function(_, p0, p1)
            for _, s in ipairs(mock_doc_sentences) do
                if s.pos0 == p0 then return s end
            end
            return { pos0 = p0, pos1 = p1, text = "" }
        end,
        compareXPointers = function(_, a, b)
            local ra, rb = xp_rank[a] or 0, xp_rank[b] or 0
            if rb > ra then return 1 elseif rb < ra then return -1 else return 0 end
        end,
        getTextFromXPointers = function(_, p0, p1)
            local parts = {}
            local r0, r1 = xp_rank[p0] or 0, xp_rank[p1] or 0
            for _, s in ipairs(mock_doc_sentences) do
                if (xp_rank[s.pos0] or 0) >= r0 and (xp_rank[s.pos1] or 0) <= r1 then
                    parts[#parts + 1] = s.text
                end
            end
            return table.concat(parts, "")
        end,
        isXPointerInCurrentPage = function() return true end,
    },
}
package.loaded["apps/reader/readerui"] = { instance = mock_reader_ui }
UIManager_obj._window_stack = { { widget = mock_reader_ui } }

local ai_requests = {}
mock_backend.startAIChat = function(_, req)
    table.insert(ai_requests, req)
    return { ok = true, request_id = req.request_id }, nil
end
mock_backend.cancelAIChat = function() return { ok = true }, nil end
mock_backend.getAIStatus = function() return { state = "idle" } end
AIChat.setup{
    backend = mock_backend,
    show_toast = VoiceInject.showToast,
    append_note_file = VoiceInject.appendNoteFile,
}

-- 6.2a 开启光标选词 -> 下移到第2句 -> 右扩选第2-3句 -> 语音“记想法：…”静默划线并写批注
check(CursorNav.toggleCursor() == true, "enter cursor mode on ReaderUI")
run_scheduled()
check(CursorNav.isActive() == true, "CursorNav active")
check(CursorNav.onRemoteKey("down", "click") == true, "remote Down moves cursor to sentence 2")
run_scheduled()
check(CursorNav.onRemoteKey("right", "click") == true, "remote Right extends cursor across sentences 2..3")
run_scheduled()
local ctx_23 = CursorNav.getReadingContext()
check(ctx_23.selected_text:find("第二句", 1, true) ~= nil and ctx_23.selected_text:find("第三句", 1, true) ~= nil,
    "multi-sentence cursor selection spans sentence 2 and 3")

check(VoiceInject.injectText("记想法：卢梭开篇的悖论直指现代社会契约", { no_input_mode = "ai_chat" }) == true,
    "spoken note prefix saves highlight + note directly")
run_scheduled()
check(CursorNav.isActive() == false, "cursor mode auto-exits after saving spoken note")
check_eq(#mock_annotations, 1, "one native highlight saved")
check_eq(mock_annotations[1].note, "卢梭开篇的悖论直指现代社会契约", "spoken note attached directly to highlight")

-- 6.2b 本页划线与想法切换 (mute:click / stepHighlight) + ChoiceDialog 遥控方向键控制
mock_reader_ui.view.highlight.visible_boxes = {
    { index = 1, rect = { x = 80, y = 400, w = 300, h = 40 } },
}
check(CursorNav.stepHighlight(1) == true, "stepHighlight focuses saved highlight on current page")
run_scheduled()
check_eq(CursorNav.getMode(), "highlight", "CursorNav in highlight focus mode")
check(CursorNav.onRemoteKey("ok", "click") == true, "OK opens highlight inspect ChoiceDialog")
local hl_dlg = UIManager_obj:getNthTopWidget(1)
check(hl_dlg ~= nil and type(hl_dlg.onRemoteKey) == "function", "ChoiceDialog supports remote D-pad navigation")
check(hl_dlg:onRemoteKey("down", "click") == true, "ChoiceDialog remote Down moves cursor to option 2")
check_eq(hl_dlg.cursor_idx, 2, "ChoiceDialog cursor_idx moved to 2")
check(hl_dlg:onRemoteKey("back", "click") == true, "ChoiceDialog remote Back closes menu")
CursorNav.exit(true)
run_scheduled()

-- 6.2c 光标选中第1句后直接按语音键问 AI -> 流式完成 -> 继续按语音键多轮追问 -> 一键存为该段批注
check(CursorNav.enterCursor(false) == true, "re-enter cursor on sentence 1")
run_scheduled()
check(VoiceInject.injectText("这句话里的枷锁指什么？", { no_input_mode = "ai_chat" }) == true,
    "speaking while cursor active asks AI about selected sentence")
run_scheduled()
check_eq(#ai_requests, 1, "AI request sent to daemon")
check(ai_requests[1].messages[2].content:find("《社会契约论》", 1, true) ~= nil, "AI prompt includes book title")
check(ai_requests[1].messages[2].content:find("人是生而自由的", 1, true) ~= nil, "AI prompt includes cursor-selected sentence")
check(AIChat.isViewerOpen() == true, "AIChatViewer modal is open")

AIChat.onDaemonEvent({
    request_id = ai_requests[1].request_id,
    state = "done",
    content = "这里的“枷锁”既指专制制度，也指文明社会对自然自由的约束。",
})
-- Multi-turn voice follow-up while AIChatViewer is still open!
check(VoiceInject.injectText("他和霍布斯的观点有什么不同？", { no_input_mode = "ai_chat" }) == true,
    "speaking while AIChatViewer open sends multi-turn follow-up")
run_scheduled()
check_eq(#ai_requests, 2, "second turn AI request sent in same session")
check_eq(#ai_requests[2].messages, 4, "multi-turn history contains system + user1 + assistant1 + user2")
AIChat.onDaemonEvent({
    request_id = ai_requests[2].request_id,
    state = "done",
    content = "霍布斯认为自然状态是一切人对一切人的战争，而卢梭认为自然人本性自由平和。",
})

local open_ai_viewer = UIManager_obj:getNthTopWidget(1)
-- Exercise the reader's short-edge scaling without requiring any external font files.
do
    local screen = require("device").screen
    local old_w, old_h, old_scale = mock_screen_w, mock_screen_h, mock_scale
    local old_scale_by_size = screen.scaleBySize
    local reader, cre = package.loaded["apps/reader/readerui"], package.loaded["document/credocument"]
    local font = { font_face = "Unavailable" }
    package.loaded["apps/reader/readerui"] = { instance = { document = {}, font = font } }
    package.loaded["document/credocument"] = { engineInit = function()
        return { getFontFaceFilenameAndFaceIndex = function(name)
            if name == "Custom" then return PLUGIN_DIR .. "/_meta.lua", 0 end
        end }
    end }
    screen.scaleBySize = function(_, n) return math.ceil(n * mock_scale) end
    local Viewer = getmetatable(open_ai_viewer)
    for _, dims in ipairs({ {600,800}, {758,1024}, {1072,1448}, {1272,1696}, {1696,1272} }) do
        mock_screen_w, mock_screen_h = dims[1], dims[2]
        mock_scale = math.min(mock_screen_w, mock_screen_h) / 600
        local v = Viewer:new{ font_size = 21, turns = { { question = "问", answer = "答" } } }
        local render = html_renders[#html_renders]
        check(render.css:find("Noto Sans CJK SC", 1, true) and not render.css:find("@font-face", 1, true),
            "missing book font uses the CJK fallback chain")
        check_eq(render.font_size, math.ceil(21 * mock_scale), "AI text scales once with the screen")
        local ems = v._body_box.width / render.font_size
        check(ems >= 24 and ems <= 27, "AI line width stays consistent at " .. mock_screen_w .. "x" .. mock_screen_h)
    end
    font.font_face = "Custom"
    local custom = Viewer:new{ font_size = 23 }
    check(custom._css_cache:find(PLUGIN_DIR .. "/_meta.lua", 1, true), "available book font takes priority")
    check_eq(html_renders[#html_renders].font_size, math.ceil(23 * mock_scale), "custom AI size is respected")
    package.loaded["apps/reader/readerui"], package.loaded["document/credocument"] = reader, cre
    screen.scaleBySize = old_scale_by_size
    mock_screen_w, mock_screen_h, mock_scale = old_w, old_h, old_scale
end
-- Verify v0.2.3 unified ScrollHtmlWidget typography across Waiting -> Streaming -> Done (zero font/size switching!)
local n_renders_before = #html_renders
open_ai_viewer:promptFollowupText()
check(open_ai_viewer._followup_dlg ~= nil, "keyboard follow-up InputDialog opened")
check(VoiceInject.injectText("那卢梭的公意概念怎么理解？", { no_input_mode = "ai_chat" }) == true,
    "voice input while follow-up InputDialog open auto-submits to AIChatViewer")
run_scheduled()
check(open_ai_viewer._followup_dlg == nil, "follow-up InputDialog auto-closed on voice submit")
check_eq(#ai_requests, 3, "third turn AI request auto-submitted without trapping in InputDialog")
check_eq(open_ai_viewer.view_turn_idx, 3, "new follow-up immediately focuses latest turn 3")
open_ai_viewer:paintTo(mock_bb, 0, 0)
local waiting_render = html_renders[#html_renders]
check(waiting_render ~= nil and waiting_render.html:find("kr-wait", 1, true) ~= nil
    and waiting_render.html:find("思考中", 1, true) ~= nil
    and waiting_render.html:find("正在结合", 1, true) == nil,
    "waiting phase renders compact small-font model caption via unified ScrollHtmlWidget")

AIChat.onDaemonEvent({
    request_id = ai_requests[3].request_id,
    state = "streaming",
    content = "",
    reasoning_bytes = 64,
})
local thinking_render = html_renders[#html_renders]
check(thinking_render ~= nil and thinking_render.html:find("深度思考中", 1, true) ~= nil,
    "reasoning_bytes switches compact hint to deep-thinking state")

AIChat.onDaemonEvent({
    request_id = ai_requests[3].request_id,
    state = "streaming",
    content = "## 1. 公意与众意的区别\n\n卢梭认为公意着眼于公共利益。",
})
local streaming_render = html_renders[#html_renders]
check_eq(streaming_render.font_size, waiting_render.font_size,
    "streaming phase keeps exact same pixel font size as waiting phase")

do
    local v = open_ai_viewer
    local card, body = v._card, v._body_box
    local answer = string.rep("逐行滚动的测试文本。", 100)
    local mark = #dirty_calls
    v:applyDaemonEvent{ state = "streaming", content = answer }
    check(v._card == card and v._body_box == body, "streaming keeps dialog and answer viewport in place")
    check(v.total_pages > 2 and v.current_page == v.total_pages, "streaming follows the end across pages")
    for n = mark + 1, #dirty_calls do
        local call = dirty_calls[n]
        local mode, region = call.m()
        check(mode == "ui" and (region == body.dimen or region == v._status_bar_box.dimen),
            "stream updates only answer or status")
    end
    v:scrollPages(-1)
    local pinned = v.current_page
    v:applyDaemonEvent{ state = "streaming", content = answer .. answer }
    check_eq(v.current_page, pinned, "scrolling back pins the reading position during streaming")
    while v.current_page < v.total_pages do v:scrollPages(1) end
    v:applyDaemonEvent{ state = "streaming", content = answer .. answer .. answer }
    check_eq(v.current_page, v.total_pages, "returning to the end resumes following")
end

AIChat.onDaemonEvent({
    request_id = ai_requests[3].request_id,
    state = "done",
    content = "## 1. 公意与众意的区别\n\n霍布斯认为主权不可分割，而卢梭提出公意代表共同利益。",
})
local done_render = html_renders[#html_renders]
check_eq(done_render.font_size, waiting_render.font_size,
    "completed phase keeps exact same pixel font size as waiting & streaming phases")
check(done_render.css:find("h1, h2", 1, true) ~= nil and done_render.css:find("1.10em", 1, true) ~= nil,
    "unified CSS caps heading sizes harmoniously")
for _, render in ipairs({ streaming_render, done_render }) do
    check(render.css:match("body%s*{[^}]*color:%s*#000000;"), "AI answer text stays black while streaming and after completion")
    check(render.css:match("blockquote%s*{[^}]*color:%s*#525252;"), "quoted text stays gray")
    check(render.css:match("%.kr%-wait%s*{[^}]*color:%s*#666666;"), "waiting hints stay gray")
end
do
    local html = require("ui/widget/scrollhtmlwidget")
    local new = html.new
    html.new = function() error("simulate unavailable HTML rendering") end
    local viewer = setmetatable({
        turns = { { answer = "测试正文" } }, view_turn_idx = 1, _body_box = open_ai_viewer._body_box,
    }, { __index = open_ai_viewer })
    check_eq(viewer:makeAnswerBody().fgcolor, 0x00, "plain-text fallback keeps answer black")
    viewer.streaming, viewer.streaming_text = true, ""
    check_eq(viewer:makeAnswerBody().fgcolor, 0x33, "plain-text fallback keeps waiting caption gray")
    html.new = new
end
check(#html_renders >= n_renders_before + 3, "all three phases rendered through unified HTML pipeline")

-- Interface and reading choices are independent, including during downloads.
do
    local old_cre, old_trap = package.loaded["document/credocument"], package.loaded["ui/trapper"]
    local installed, calls = false, 0
    local function top() return UIManager_obj:getNthTopWidget(1) end
    local cre = {
        getFontFaces = function() return { "My Font", "Unavailable" } end,
        getFontFaceFilenameAndFaceIndex = function(name)
            if installed and name == "LXGW WenKai" then return PLUGIN_DIR .. "/_meta.lua", 0 end
            if installed and name == "WenQuanYi Micro Hei" then
                return PLUGIN_DIR .. "/kremote_lib/appearance.lua", 0
            end
            if installed and name == "Sarasa UI SC" then return PLUGIN_DIR .. "/kremote_lib/ui_theme.lua", 0 end
            if name == "My Font" then return PLUGIN_DIR .. "/main.lua", 0 end
        end,
    }
    package.loaded["document/credocument"] = { engineInit = function() return cre end }
    local cmd = mock_backend.updateCommand
    mock_backend.updateCommand = function(_, mode, opts) return mode .. "/" .. opts.version end
    package.loaded["ui/trapper"] = {
        wrap = function(_, f) f() end,
        dismissablePopen = function(_, mode, progress)
            check(mode == "font/wenkai" and top() == progress and progress.busy, "font transfer uses a dedicated command")
            calls = calls + 1
            return true, "result"
        end,
    }
    local initial_size, turns = open_ai_viewer.font_size, open_ai_viewer.turns
    local Theme = require("kremote_lib/ui_theme")
    plugin:openAppearance()
    check(top().title == "外观" and #top().options == 4, "one global appearance menu")
    top():activateOption(1)
    check_eq(#top().options, 2, "picker lists follow mode and installed fonts only")
    top():activateOption(2)
    check(Theme.interface_font == PLUGIN_DIR .. "/main.lua" and plugin:getPref("ai_font_face") == "",
        "interface choice leaves the reading preference alone")
    top():activateOption(2)
    top():activateOption(2)
    check(open_ai_viewer._css_cache:find("/main.lua", 1, true), "selected local face applies to the open answer")
    top():activateOption(1)
    top():activateOption(1)
    check(not Theme.interface_font and plugin:getPref("ai_font_face")=="My Font", "reset UI independently")
    top():activateOption(3)
    top():activateOption(8)
    check_eq(plugin:getPref("ai_font_size"), 23, "font sheet changes the existing size preference")
    top():activateOption(4)
    check(#top().options == 8 and top().subtitle:find("koreader/fonts/",1,true), "standard font destination")
    for i, label in ipairs({"霞鹜文楷屏幕阅读版", "思源黑体", "文泉驿微米黑", "得意黑", "更纱黑体 UI SC（常规）"}) do
        check(top().options[3+i].text:find(label, 1, true), "download option for " .. label)
    end
    top():activateOption(6)
    check(top().detail:find("Apache 2.0", 1, true) and top().text:find("2.4 MB",1,true), "Micro Hei license and archive size")
    top():onDismissChoice()
    plugin:openAppearance()
    top():activateOption(4)
    top():activateOption(7)
    check(top().detail:find("OFL 1.1",1,true) and top().title:find("斜体",1,true), "Smiley is one oblique face")
    top():onDismissChoice()
    plugin:openAppearance()
    top():activateOption(4)
    top():activateOption(8)
    check(top().detail:find("OFL 1.1",1,true) and top().text:find("12 MB",1,true), "Sarasa regular download size and license")
    top():onDismissChoice()
    plugin:openAppearance()
    top():activateOption(4)
    top():activateOption(1)
    check(calls == 0 and top().detail:find("OFL 1.1", 1, true), "show the license before requesting a download")
    top():onDismissChoice()
    check(top() == open_ai_viewer and calls == 0, "cancel before download leaves the answer open")
    plugin:openAppearance()
    top():activateOption(4)
    top():activateOption(1)
    mock_next_json_val = {error="下载失败"}
    top():accept()
    check(top().title == "未能下载霞鹜文楷" and calls == 1, "download errors offer a retry")
    check(plugin:getPref("ai_font_face") == "My Font" and plugin:getPref("ai_font_size") == 23,
        "failed font transfer preserves the user's font and size")
    top():onDismissChoice()
    mock_next_json_val = nil
    installed = true
    plugin:openAppearance()
    top():activateOption(4)
    check(top().options[1].text:find("已安装", 1, true), "installed font is identified")
    check(top().options[8].text:find("已安装", 1, true), "installed Sarasa UI SC is recognized")
    top():activateOption(1)
    check(calls == 1 and plugin:getPref("ai_font_face") == "My Font" and open_ai_viewer.font_size == 23,
        "existing font does not download or change preferences")
    top():activateOption(2)
    check(#top().options == 5 and top().options[5].text == "文泉驿微米黑", "installed Micro Hei uses its Chinese label in the picker")
    check(top().options[4].text == "更纱黑体 UI SC（常规）", "Sarasa regular is listed once by its Chinese name")
    top():activateOption(2)
    check_eq(plugin:getPref("ai_font_face"), "LXGW WenKai", "explicit local choice applies")
    installed = false
    top():close()
    plugin:openAppearance()
    check(top().options[2].text:find("原字体不可用", 1, true), "missing selected font reports fallback")
    top():activateOption(2)
    top():activateOption(1)
    top():close()
    check(plugin:getPref("ai_font_face") == "" and top() == open_ai_viewer and open_ai_viewer.turns == turns,
        "following the reader again keeps the conversation")
    do
        local original_open, original_list = io.open, package.loaded.fontlist
        local regular = "/mnt/us/fonts/LXGWWenKai-Regular.ttf"
        local medium = "/mnt/us/fonts/LXGWWenKai-Medium.ttf"
        local song = "/mnt/us/fonts/京华老宋体.ttf"
        local black = "/mnt/us/fonts/simhei.ttf"
        local files = {
            [regular]={{name="LXGW WenKai", index=0}},
            [medium]={{name="LXGW WenKai", index=0}},
            [song]={{name="JHLaoSongTi J", index=0}},
            [black]={{name="SimHei", index=0, names={["zh-cn"]={[1]="黑体"}}}},
        }
        package.loaded.fontlist = { fontinfo=files, fontdir="./fonts" }
        io.open = function(path, mode)
            if files[path] and mode == "rb" then return original_open(PLUGIN_DIR .. "/main.lua", mode) end
            return original_open(path, mode)
        end
        cre.getFontFaces = function() return {"My Font","JHLaoSongTi J","LXGW WenKai"} end
        cre.getFontFaceFilenameAndFaceIndex = function(name)
            return ({["My Font"]=PLUGIN_DIR .. "/main.lua", ["JHLaoSongTi J"]=song, ["LXGW WenKai"]=regular})[name], 0
        end
        plugin:openAppearance()
        top():activateOption(1)
        local opts = top().options
        check(#opts == 6 and opts[6].text=="My Font", "list each user file once before system fonts")
        check(opts[2].sample_font==medium and opts[3].sample_font==regular, "preview the exact weight")
        check(opts[4].text=="黑体" and opts[5].text=="京华老宋体", "prefer localized names and recognizable filenames")
        top():activateOption(2)
        check_eq(Theme.interface_font, medium, "select a weight missing from the CRE family list")
        plugin:changeAppearance("ai_font_face", "LXGW WenKai")
        top():activateOption(2)
        check(top().options[3].active, "match a saved family preference to its file")
        top():activateOption(3)
        check(open_ai_viewer._css_cache:find(regular,1,true) and Theme.interface_font==medium, "same family can use different weights")
        files[medium] = nil
        require("kremote_lib/appearance").setInterface(plugin:getPref("ui_font_face"))
        check(not Theme.interface_font, "removed weight falls back without guessing a different file")
        plugin:changeAppearance("ui_font_face","")
        plugin:changeAppearance("ai_font_face","")
        top():close()
        io.open, package.loaded.fontlist = original_open, original_list
    end
    if open_ai_viewer.font_size ~= initial_size then open_ai_viewer:adjustFontSize(initial_size - open_ai_viewer.font_size) end
    mock_backend.updateCommand = cmd
    package.loaded["document/credocument"], package.loaded["ui/trapper"] = old_cre, old_trap
end

-- Verify [A+] / [A-] persistent font size adjustment & [< >] multi-turn switcher
local ai_cells = collectTapCells(open_ai_viewer)
local prev_font_sp = open_ai_viewer.font_size
check(ai_cells["ai_font_inc"] ~= nil and ai_cells["ai_font_dec"] ~= nil, "A- and A+ buttons present in AI header")
ai_cells["ai_font_inc"]:onTapKRemoteCell()
check_eq(open_ai_viewer.font_size, prev_font_sp + 2, "A+ increased AI reading font size by 2")
check_eq(plugin:getPref("ai_font_size"), prev_font_sp + 2, "AI reading font size persisted in preferences")
check(ai_cells["ai_prev_turn"] ~= nil, "multi-turn [<] switcher shown when turns > 1")
ai_cells["ai_prev_turn"]:onTapKRemoteCell()
check_eq(open_ai_viewer.view_turn_idx, 2, "switched back to turn 2 cleanly")
ai_cells = collectTapCells(open_ai_viewer)
ai_cells["ai_next_turn"]:onTapKRemoteCell()
check_eq(open_ai_viewer.view_turn_idx, 3, "switched forward to turn 3 cleanly")
ai_cells = collectTapCells(open_ai_viewer)
check(ai_cells["ai_save_note"] ~= nil, "AIChatViewer shows save-to-highlight-note button")
ai_cells["ai_save_note"]:onTapKRemoteCell()
run_scheduled()
check_eq(#mock_annotations, 2, "AI Q&A saved as a new highlight + note on sentence 1")
check(mock_annotations[2].note:find("霍布斯", 1, true) ~= nil, "saved highlight note contains AI answer")
open_ai_viewer:onRemoteKey("back", "click")
check(AIChat.isViewerOpen() == false, "AIChatViewer closed cleanly via remote Back")

-- 6.2d 内置独立阅读 AI 工具箱（总结本页 / 防剧透前情提要 / X-Ray / 全书划线想法复盘）
check(AIChat.analyzeHighlights() == true, "standalone analyzeHighlights collects all book annotations and queries AI")
run_scheduled()
check_eq(#ai_requests, 4, "analyzeHighlights sent AI request")
check(ai_requests[4].messages[2].content:find("本书我的划线与批注清单", 1, true) ~= nil
    and ai_requests[4].messages[2].content:find("卢梭开篇的悖论", 1, true) ~= nil,
    "analyzeHighlights includes all saved highlights and user notes")
UIManager_obj:getNthTopWidget(1):onRemoteKey("back", "click")

check(AIChat.bookRecap() == true, "standalone bookRecap sends spoiler-free progress prompt")
run_scheduled()
check(ai_requests[5].messages[2].content:find("绝对不要剧透", 1, true) ~= nil, "bookRecap enforces anti-spoiler guard")
UIManager_obj:getNthTopWidget(1):close()

-- Touch-only reading must work with neither a paired remote nor a daemon.
;(function()
    local actions, menu, buttons, dialogs, requests = {}, {}, {}, {}, {}
    local original_register = package.loaded.dispatcher.registerAction
    package.loaded.dispatcher.registerAction = function(_, id, spec) actions[id] = spec.event end
    local reader = mock_reader_ui
    reader.highlight:clear()
    UIManager_obj._window_stack = { {widget = reader} }
    reader.menu = { registerToMainMenu = function(_, plugin) plugin:addToMainMenu(menu) end }
    reader.dictionary = { addToDictButtons = function(_, spec) buttons[spec.id] = spec end }
    reader.highlight.addToHighlightDialog = function(_, key, fn) dialogs[key] = fn end
    reader.highlight.onClose = function(self) self.selected_text = nil end
    local old_text = reader.document.getTextFromXPointers
    reader.document.getPageXPointer = function(_, n) return n end
    reader.document.getTextFromXPointers = function(_, a,b)
        if b > 18 or a < 1 then return "后文不该出现" end
        return "摘录" .. a
    end
    local backend = {
        isDaemonRunningFast = function() return false end,
        getConfig = function() return {ai={model="mock"}} end,
        startAIChat = function(_, req) requests[#requests+1] = req; return {ok=true} end,
        cancelAIChat = function() end,
        getAIStatus = function() end,
        startDaemon = function() error("touch must not enable BT") end,
        powerOffBTAsync = function() error("touch must not change BT") end,
    }
    local function top() return UIManager_obj:getNthTopWidget(1) end
    local function content() return requests[#requests].messages[2].content end
    local kr = dofile(PLUGIN_DIR .. "/main.lua"):new{ ui=reader, backend=backend }
    check_eq(actions.ai_ask_question, "KRemoteAskText", "existing top corner gesture opens keyboard")
    check_eq(actions.ai_xray, "KRemoteAIXRay", "existing X-Ray gesture")
    package.loaded.pluginloader = {enabled_plugins={{name="assistant"}}}
    actions = {}
    kr:onDispatcherRegisterActions()
    check(not actions.ai_recap and actions.kremote_ai_recap, "no collision if both enabled")
    package.loaded.pluginloader = nil
    menu.kremote_reading.callback()
    check_eq(#top().options, 8, "eight touch shortcuts")
    check_eq(#requests, 0, "opening tools sends no book text")
    top():activateOption(3)
    check(content():find("摘录17") and not content():find("后文不该出现"), "recap stops at current page")
    check(requests[1].messages[1].content:find("不连续"), "no guessing missing parts of book")
    AIChat.close()
    kr:onKRemoteAskText()
    local entry = top()
    check(entry._kremote_ai_followup_viewer == UIManager_obj:getNthTopWidget(2), "keyboard question above answer")
    check(entry.text_height or entry.use_available_height, "multiline space for editing questions")
    entry.input = "这个人是谁"
    entry.buttons[1][2].callback()
    check(content():find("这个人是谁") and content():find("当前屏幕"), "text question carries current page")
    AIChat.onDaemonEvent{request_id=requests[#requests].request_id,state="done",content="模拟回答"}
    top():promptFollowupText()
    local next_entry = top()
    check_eq(next_entry._kremote_ai_followup_viewer, UIManager_obj:getNthTopWidget(2), "follow-up editor stays above answer")
    next_entry.input = "为什么"
    next_entry.buttons[1][2].callback()
    check_eq(requests[#requests].messages[3].content, "模拟回答", "touch follow-up includes prior answer")
    local viewer = top()
    viewer:promptFollowupText("可以举个例子吗？")
    local editing = top()
    local keyboard = { modal=true, inputbox=editing._input_widget }
    UIManager_obj:show(keyboard)
    AIChat.onDaemonEvent{request_id=requests[#requests].request_id,state="streaming",content="仍在回答"}
    AIChat.onDaemonEvent{request_id=requests[#requests].request_id,state="done",content="回答完毕"}
    check(top() == keyboard and UIManager_obj:getNthTopWidget(2) == editing
        and UIManager_obj:getNthTopWidget(3) == viewer, "keyboard and editable draft stay above streamed result")
    check_eq(editing:getInputText(), "可以举个例子吗？", "answer refresh preserves draft")
    UIManager_obj:close(keyboard)
    editing.buttons[1][1].callback()
    check(top() == viewer and viewer._followup_dlg == nil, "cancel follow-up returns to original answer")
    local function toolbox()
        viewer:openActionMenu()
        top():activateOption(6)
    end
    toolbox()
    top():activateOption(7)
    top():activateOption(4)
    local note = top()
    check(note.title == "随手记" and UIManager_obj:getNthTopWidget(2) == viewer, "quick note above answer")
    note.buttons[1][1].callback()
    toolbox()
    top():activateOption(7)
    local old_open = io.open
    io.open = function(path, ...)
        if path == "/mnt/us/koreader/kremote_notes.md" then
            return {read=function() return "测试笔记" end, close=function() end}
        end
        return old_open(path, ...)
    end
    top():activateOption(6)
    io.open = old_open
    check(top().title == "读书笔记" and not top().modal, "native note viewer can open its ordinary search dialog")
    UIManager_obj:close(top())
    toolbox()
    top():activateOption(8)
    local settings = top()
    check(settings.active_tab == "ai" and not settings.modal, "settings above chat without forcing modal children")
    backend.getLogs = function() return "测试日志" end
    settings:onShowLogs()
    check_eq(top().title, "KRemote 运行日志", "logs above nested settings")
    UIManager_obj:close(top())
    local count = #requests
    viewer:sendFollowup("再讲讲")
    settings:onTestAI()
    check(#requests == count + 1 and top().toast and viewer.streaming, "busy probe preserves streaming answer")
    VoiceInject.clearToast()
    AIChat.onDaemonEvent{request_id=requests[#requests].request_id,state="done",content="继续回答"}
    settings:onTestAI()
    check(top() ~= settings and top() ~= viewer and not content():find("社会契约论"), "standalone probe above settings")
    AIChat.onDaemonEvent{request_id=requests[#requests].request_id,state="done",content="连接成功"}
    AIChat.close()
    check(top() == settings, "close probe to return to settings")
    settings:onClose()
    check(top() == viewer and viewer.turns[3].answer == "继续回答", "original conversation survives probe")
    AIChat.prompt()
    check(top()._kremote_ai_followup_viewer == viewer, "resume original conversation")
    top().buttons[1][1].callback()
    AIChat.close()
    local modal, toast = {modal=true}, {toast=true}
    UIManager_obj:show(modal)
    UIManager_obj:show(toast)
    kr:onKRemoteVoicePrompt()
    check(top() == toast and UIManager_obj:getNthTopWidget(2).title == "随手记"
        and UIManager_obj:getNthTopWidget(3) == modal, "remote quick note above modal but below toast")
    UIManager_obj:close(toast)
    top().buttons[1][1].callback()
    kr:onKRemoteAskText()
    check(top()._kremote_ai_followup_viewer == UIManager_obj:getNthTopWidget(2)
        and UIManager_obj:getNthTopWidget(3) == modal, "editor and new chat both above modal parent")
    top().buttons[1][1].callback()
    check(top() == modal, "cancel returns to modal parent")
    local nested = kr:openPanel("ai")
    nested:onShowLogs()
    local logs = top()
    logs:findDialog()
    check(top().modal and top().title == "查找文字" and UIManager_obj:getNthTopWidget(2) == logs,
        "search editor above a modal text viewer")
    top().input = "日志"
    top().buttons[1][2].callback()
    check(top() == logs and logs.search_value == "日志", "search uses native viewer results")
    UIManager_obj:close(logs)
    nested:onClose()
    UIManager_obj:close(modal)
    reader.highlight.selected_text = {text="选中的原文",pos0="a",pos1="b"}
    dialogs.kremote_reading(reader.highlight, 1).callback()
    check(not reader.highlight.selected_text and #top().options==6, "selection retained after closing native menu")
    top():activateOption(2)
    check(content():find("选中的原文") and top().read_ctx.highlight_index==1, "selection keeps existing annotation")
    AIChat.close()
    buttons.kremote_term.callback{word="某个人名"}
    check(content():find("某个人名") and content():find("摘录17"), "dictionary X-Ray uses term and prior pages")
    AIChat.close()
    menu.kremote_reading.callback()
    top():activateOption(4)
    check(content():find("X%-Ray") and content():find("摘录17"), "touch X-Ray")
    AIChat.close()
    local rc = require("kremote_lib/reading_context")
    check_eq(rc.limit("甲乙", 5), "甲", "valid UTF-8 excerpt")
    local pdf = {getCurrentPage=function() return 3 end, document={getTextBoxes=function(_,n) return {{{word="PDF"..n}}} end}}
    local before = rc.previousPages(pdf)
    check(before:find("PDF2") and not before:find("PDF3"), "PDF page boundaries")
    pdf.getCurrentPage=function() return 1 end
    check_eq(rc.previousPages(pdf), "", "first page fallback")
    local before_test=#requests
    local panel = kr:openPanel("ai")
    check_eq(panel.active_tab, "ai", "direct AI settings")
    panel:onTestAI()
    check(#requests == before_test+1 and not content():find("社会契约论"), "AI test with no BT and no book")
    AIChat.close()
    UIManager_obj:close(panel)
    reader.document.getPageXPointer = nil
    reader.document.getTextFromXPointers = old_text
    reader.menu, reader.dictionary = nil, nil
    package.loaded.dispatcher.registerAction = original_register
    AIChat.setup{backend=mock_backend}
end)()

-- 6.3 DispatcherBridge 编码/解码与 EventServer /koreader/dispatcher 投递验证
local executed_dispatcher = nil
package.loaded["dispatcher"].execute = function(_, tbl) executed_dispatcher = tbl end
local disp_spec = DispatcherBridge.encodeSettings({ ai_xray = true })
check_eq(disp_spec, "Dispatcher:ai_xray", "single boolean Dispatcher action encoded compactly")
local disp_body = '{"spec":"Dispatcher:ai_xray","key":"youtube:click"}'
local mock_disp_client = {
    receive = function(_, n) return disp_body:sub(1, n) end,
    send = function() end,
    close = function() end,
}
-- Re-start EventServer if stopped earlier by plugin:onExit() test
EventServer.start(function() return { no_input_mode = "ai_chat", voice_commands = true } end)
local latest_cb = tcp_servers[#tcp_servers].receiveCallback
latest_cb("POST /koreader/dispatcher HTTP/1.0\r\nContent-Length: " .. tostring(#disp_body) .. "\r\n", mock_disp_client)
check(type(executed_dispatcher) == "table" and executed_dispatcher.ai_xray == true,
    "EventServer /koreader/dispatcher executed third-party plugin Dispatcher action")

do
    local function voiceState(state, message)
        local body = '{"state":"' .. state .. '","message":"' .. message .. '"}'
        latest_cb("POST /koreader/voice/state HTTP/1.0\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body, mock_disp_client)
    end
    UIManager_obj._window_stack = { { widget = mock_reader_ui } }
    local prev_requests = #ai_requests
    voiceState("recording", "正在录音 · 再按语音键结束")
    local recording_widget = UIManager_obj:getNthTopWidget(1)
    run_scheduled()
    check(recording_widget ~= mock_reader_ui and UIManager_obj:getNthTopWidget(1) == recording_widget,
        "recording indicator stays visible until capture ends")
    voiceState("recognizing", "正在识别语音...")
    check(UIManager_obj:getNthTopWidget(1) ~= recording_widget, "recognition replaces recording indicator")
    voiceState("no_speech", "已录音 3.6 秒，识别服务未返回文字。")
    local empty_viewer = UIManager_obj:getNthTopWidget(1)
    check(AIChat.isViewerOpen() and empty_viewer.error_text:find("3.6", 1, true), "empty transcript opens reading chat with the recording duration")
    check_eq(#ai_requests, prev_requests, "empty voice result never submits a fabricated question")
    empty_viewer:onRemoteKey("back", "click")
    voiceState("recognizing", "正在识别语音...")
    UIManager_obj:show(fake_vk)
    voiceState("no_speech", "未返回文字")
    check(not AIChat.isViewerOpen(), "late empty result leaves the user's new input window active")
    VoiceInject.clearToast()
    UIManager_obj:close(fake_vk)
end

do
    local dispatcher = package.loaded.dispatcher
    local saved_execute, saved_display = dispatcher.execute, dispatcher.getDisplayList
    local saved_broadcast = UIManager_obj.broadcastEvent
    local enabled, calls, warmth, broadcasts = false, 0, 12, 0
    dispatcher.execute = function(_, settings)
        calls = calls + 1
        if settings.toggle_frontlight then enabled = not enabled end
        warmth = warmth + (settings.increase_frontlight_warmth or 0) - (settings.decrease_frontlight_warmth or 0)
    end
    UIManager_obj.broadcastEvent = function() broadcasts = broadcasts + 1 end
    local function press(id)
        latest_cb("GET /koreader/event/" .. id .. "?key=volume_up%3Aclick HTTP/1.0\r\n\r\n", mock_disp_client)
    end
    press("ToggleFrontlight")
    check(enabled, "legacy light toggle calls native Dispatcher once")
    press("ToggleFrontlight")
    check(not enabled and calls == 2, "second press switches off")
    press("IncreaseFlWarmth/1")
    check_eq(warmth, 13, "one native hardware warmth step")
    press("DecreaseFlWarmth/1")
    check_eq(warmth, 12, "one native warmth step back")
    press("FullRefresh")
    press("GotoViewRel/-1")
    press("CustomEvent")
    check_eq(broadcasts, 0, "nil native delivery result never replays an action")
    check_eq(DispatcherBridge.bindingForAction("ToggleFrontlight"), "Dispatcher:toggle_frontlight",
        "shortcut stores the same action as the native picker")
    check_eq(DispatcherBridge.catalogId("Dispatcher:toggle_frontlight"), "ToggleFrontlight",
        "native assignment and historical assignment share a shortcut")
    dispatcher.getDisplayList = function() return {} end
    check(not DispatcherBridge.isActionAvailable("ToggleFrontlight"), "missing native capability hides shortcut")
    dispatcher.execute, dispatcher.getDisplayList = saved_execute, saved_display
    UIManager_obj.broadcastEvent = saved_broadcast
end

package.loaded["apps/reader/readerui"] = nil
UIManager_obj._window_stack = {}

-- ---------------------------------------------------------------------------
-- 7. v0.2.4 回归验证：中文 Markdown 零裸星号渲染 + Weink 微信读书划线/想法弹窗 + 自然标点断句选词
-- ---------------------------------------------------------------------------

-- 7.1 还原真机截图《小狗钱钱2》原始 LLM 输出（含中文引号紧贴 **、** 内部尾空格、### 标题、* 列表、流式未闭合 **）
local raw_cjk_md = table.concat({
    "如果说《小狗钱钱》第一部教的是**“如何变富”的财商启蒙**，那么第二部传授的核心方法论则是**“如何成为一个配得上财富的人”的品格养成**。",
    "",
    "### 1. 核心世界观：“甜甜圈原理”",
    "",
    "作者借“甜甜圈”来比喻人生与财富的关系：",
    "",
    "* **甜甜圈的圆环（外在） **：代表金钱、名誉、成功、物质享受等**看得见**的东西。",
    "* **中间的圆孔（内核） **：代表人的品格、内心世界、道德与灵魂等**看不见**的东西。",
    "  * 嵌套要点：保持 `snake_case_var` 原样，不破坏下划线。",
}, "\n")
local clean_html = AIChat.markdownToHtml(raw_cjk_md, false)
check(clean_html:find("**", 1, true) == nil, "CJK Markdown leaves zero raw ** markers")
check(clean_html:find("###", 1, true) == nil, "CJK Markdown leaves zero raw ### markers")
check(clean_html:find("<b>“如何变富”的财商启蒙</b>", 1, true) ~= nil, "bold adjacent to Chinese quotes parsed cleanly")
check(clean_html:find("<h3>1. 核心世界观：“甜甜圈原理”</h3>", 1, true) ~= nil, "h3 heading parsed cleanly")
check(clean_html:find("<li><b>甜甜圈的圆环（外在）</b>：代表金钱", 1, true) ~= nil,
    "list item with inner trailing space before closing ** parsed cleanly")
check(clean_html:find("<b>看得见</b>", 1, true) ~= nil, "inline CJK bold inside list item parsed cleanly")
check(clean_html:find("<code>snake_case_var</code>", 1, true) ~= nil, "inline code preserves underscores")

-- 流式输出半截未闭合的 ** / 孤立 * / 裸 ### 绝不裸露到墨水屏
local mid_stream_html = AIChat.markdownToHtml("核心要点是**正在流式输出中", true)
check(mid_stream_html:find("**", 1, true) == nil and mid_stream_html:find("<b>正在流式输出中</b>", 1, true) ~= nil,
    "mid-stream unclosed ** auto-closes cleanly without flashing asterisks")
local mid_star_html = AIChat.markdownToHtml("刚吐出第一个星号*", true)
check(mid_star_html:find("*", 1, true) == nil, "mid-stream lone trailing * suppressed cleanly")
local mid_heading_html = AIChat.markdownToHtml("第一段。\n\n###", true)
check(mid_heading_html:find("###", 1, true) == nil, "mid-stream bare ### heading prefix suppressed cleanly")

-- 7.2 自然标点断句引擎（还原真机截图《管理百年》真实段落）
local mgmt_page = table.concat({
    "“他并不像有些人说的那样，是个工作狂人，”他的弟子亨利·甘特说，“但他确实相信，奋发上进的生活才值得一过。这不光能带来金钱上的收益，也能让人变得更有用、更幸福。”",
    "泰勒还有着超乎常人的毅力。1906 年，当泰勒向美国机械工程师协会提交论文《金属切割之艺术》(On the Art of Cutting Metals) 时，他已经为此做了整整 26 年的实验。实验中，他用工具把近 400 吨重的钢和生铁切割成片。实验记录了 3 万～ 5 万次，总计花掉了 15 万～ 20 万美元的巨款（这笔钱在那时候可是天文数字）。",
}, "\n")
local clauses = CursorNav.splitTextIntoNaturalClauses(mgmt_page)
check(#clauses >= 8, "natural clause splitter breaks multi-sentence page into natural breath units (got " .. #clauses .. ")")
check_eq(clauses[1], "“他并不像有些人说的那样，是个工作狂人，”", "clause 1 breaks cleanly after dialogue closing quote")
check_eq(clauses[2], "他的弟子亨利·甘特说，“但他确实相信，", "clause 2 breaks cleanly at natural comma pause")
check_eq(clauses[3], "奋发上进的生活才值得一过。", "clause 3 keeps short complete sentence intact")
check_eq(clauses[4], "这不光能带来金钱上的收益，也能让人变得更有用、更幸福。”", "clause 4 keeps balanced parallel sentence + closing quote intact")
check_eq(clauses[5], "泰勒还有着超乎常人的毅力。", "clause 5 separates new paragraph sentence cleanly")
check(clauses[6]:find("《金属切割之艺术》(On the Art of Cutting Metals) 时，", 1, true) ~= nil,
    "clause 6 does not split inside parentheses or book title and breaks at natural 时，")
check_eq(clauses[7], "他已经为此做了整整 26 年的实验。", "clause 7 captures main predicate clause cleanly")
check(clauses[8]:find("实验中，他用工具把近 400 吨重的钢和生铁切割成片。", 1, true) ~= nil,
    "short introductory adverbial 实验中， stays attached to sentence")

-- 验证英文缩写、小数与千分位不被误断句
local en_clauses = CursorNav.splitTextIntoNaturalClauses("In 1906, Dr. Taylor spent $15,000 on 3.14 tons of steel. Then he published his report.")
check_eq(#en_clauses, 2, "English decimals, thousands commas, and short intro do not over-split")

-- 验证流式 EPUB XPointer 逐字符自然断句遍历器（无需依赖粗网格）
local walk_text = "第一句完整。第二句也很短！第三句很长，包含很多细节与背景信息，所以会在自然停顿处分句。"
local walk_runes = {}
do
    local i = 1
    while i <= #walk_text do
        local b = walk_text:byte(i)
        local step = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        walk_runes[#walk_runes + 1] = walk_text:sub(i, i + step - 1)
        i = i + step
    end
end
local function xpNum(xp) return tonumber(tostring(xp or ""):match("xp_(%d+)")) or 0 end
local walk_reader_ui = {
    rolling = true,
    screen_w = 1264,
    screen_h = 1680,
    doc_props = { title = "管理百年", authors = "斯图尔特·克雷纳" },
    getCurrentPage = function() return 42 end,
    handleEvent = function() return true end,
    annotation = { annotations = {} },
    view = {
        view_modules = {},
        highlight = { temp = {}, visible_boxes = {} },
    },
    highlight = { selected_text = nil, clear = function(self) self.selected_text = nil end },
    document = {
        file = "/mnt/us/books/guanli.epub",
        getPageCount = function() return 300 end,
        getHeaderHeight = function() return 40 end,
        getTextFromPositions = function()
            return { text = walk_text, pos0 = "xp_1", pos1 = "xp_" .. tostring(#walk_runes + 1) }
        end,
        getNextVisibleChar = function(_, xp)
            local k = xpNum(xp)
            if k < #walk_runes + 1 then return "xp_" .. tostring(k + 1) end
            return nil
        end,
        getPrevVisibleChar = function(_, xp)
            local k = xpNum(xp)
            if k > 1 then return "xp_" .. tostring(k - 1) end
            return nil
        end,
        compareXPointers = function(_, a, b)
            local na, nb = xpNum(a), xpNum(b)
            if nb > na then return 1 elseif nb < na then return -1 else return 0 end
        end,
        getTextFromXPointers = function(_, a, b)
            local na, nb = xpNum(a), xpNum(b)
            if nb <= na then return "" end
            return table.concat(walk_runes, "", math.max(1, na), math.min(#walk_runes, nb - 1))
        end,
        getScreenBoxesFromPositions = function() return { { x = 60, y = 120, w = 400, h = 36 } } end,
        clearSelection = function() end,
    },
}
package.loaded["apps/reader/readerui"] = { instance = walk_reader_ui }
UIManager_obj._window_stack = { { widget = walk_reader_ui } }
check(CursorNav.enterCursor(false) == true, "XPointer clause walker enters cursor mode")
run_scheduled()
check_eq(CursorNav.getReadingContext().selected_text, "第一句完整。", "cursor starts on exact first natural sentence")
CursorNav.onRemoteKey("down", "click"); run_scheduled()
check_eq(CursorNav.getReadingContext().selected_text, "第二句也很短！", "Down jumps to exact second natural sentence on same line")
CursorNav.onRemoteKey("down", "click"); run_scheduled()
check_eq(CursorNav.getReadingContext().selected_text, "第三句很长，包含很多细节与背景信息，",
    "Down jumps to first natural clause of long compound sentence")
CursorNav.onRemoteKey("down", "click"); run_scheduled()
check_eq(CursorNav.getReadingContext().selected_text, "所以会在自然停顿处分句。",
    "Down jumps cleanly to second half of long compound sentence")
CursorNav.exit(true)

-- 7.3 Weink（微信读书）极简交互：静音键切换条目 + 按 OK 一步直达原生想法弹窗 + 按语音键直接评论（OK 发送）
local weink_rec_1 = {
    book_id = "wr_book_1",
    chapter_uid = "ch1",
    range = "10-40",
    text = "奋发上进的生活才值得一过。",
    pos0 = "xp_1",
    pos1 = "xp_7",
    items = {
        { author = "读书人甲", content = "泰勒的科学管理理念极具时代震撼力", likes_count = 18 },
        { author = "读书人乙", content = "但过度追求效率也带来人的异化", likes_count = 9 },
    },
}
local weink_rec_2 = {
    book_id = "wr_book_1",
    chapter_uid = "ch1",
    range = "80-110",
    text = "泰勒不光是发明家和运动家，更是一个擅长用分析法解决问题的专家。",
    pos0 = "xp_8",
    pos1 = "xp_14",
}
local weink_dict_rec = { kind = "dictionary", text = "效率工程", chapter_uid = "ch1", match_start = 12, pos0 = "xp_1", pos1 = "xp_2" }
local mock_weink_popup_shown = nil
local mock_weink_popup_pages_turned = 0
local mock_weink_popup_closed = 0
local mock_weink_submitted = {}
local mock_note_editor_dlg = nil
package.loaded["weink.ui.thought_popup.popup_config"] = {
    build = function(_, items, extra) return { pages = items, comment_ctx = extra and extra.comment_ctx } end,
}
package.loaded["weink.ui.thought_popup"] = {
    show = function(opts)
        local w = {
            _pages = true,
            items = opts.pages,
            changePage = function(_, delta) mock_weink_popup_pages_turned = mock_weink_popup_pages_turned + delta end,
            onClose = function(self)
                mock_weink_popup_closed = mock_weink_popup_closed + 1
                UIManager_obj:close(self)
            end,
        }
        mock_weink_popup_shown = w
        UIManager_obj:show(w)
        return w
    end,
}
package.loaded["weink.ui.note_editor"] = {
    show = function(opts)
        local dlg = {
            _text = opts.input or "",
            context = opts.context,
            getInputText = function(self) return self._text end,
            onCloseKeyboard = function() end,
        }
        mock_note_editor_dlg = dlg
        UIManager_obj:show(dlg)
        return dlg
    end,
}
local mock_dict_lookups = {}
local mock_dict_popup_shown = nil
local mock_dict_popup_pages_turned = 0
walk_reader_ui.weink = {
    name = "weink",
    ui = walk_reader_ui,
    _reader_session_gen = 1,
    _current_weink_book_id = "wr_book_1",
    client = {
        can_eink_download = function() return true end,
        eink_credentials = function() return "vid_123" end,
        eink_add_review = function() return true end,
    },
    showDictLookup = function(_, term, is_dict_term, opts)
        table.insert(mock_dict_lookups, { term = term, is_dict_term = is_dict_term, opts = opts })
        local dw = {
            _pages = { { top = 0, bottom = 500 }, { top = 500, bottom = 1000 } },
            blocks = { { kind = "ai_wiki", text = "AI百科解释" } },
            word = term,
            changePage = function(_, delta) mock_dict_popup_pages_turned = mock_dict_popup_pages_turned + delta end,
            onClose = function(self) UIManager_obj:close(self) end,
        }
        mock_dict_popup_shown = dw
        UIManager_obj:show(dw)
        return dw
    end,
    runBackgroundAction = function(_, _label, kind, payload, hooks)
        table.insert(mock_weink_submitted, { kind = kind, payload = payload })
        if hooks and hooks.on_done then
            hooks.on_done({ ok = true }, nil)
        end
        return true
    end,
    _annotation_context = {
        book_id = "wr_book_1",
        store = {
            get = function(_, _, kind, key)
                if kind == "thought" and key == "ch1:80-110" then
                    return { { author = "评论者丙", content = "第一位现代管理咨询师！", likes_count = 5 } }
                end
                return nil
            end,
        },
    },
}
walk_reader_ui.view.view_modules.weink_xpointer_overlay = {
    enabled = true,
    records = { weink_rec_1, weink_rec_2, weink_dict_rec },
    visible = {
        { rect = { x = 80, y = 160, w = 360, h = 34 }, record = weink_rec_1 },
        { rect = { x = 80, y = 160, w = 80, h = 34 }, record = weink_dict_rec },
        { rect = { x = 80, y = 520, w = 420, h = 34 }, record = weink_rec_2 },
    },
}

check(CursorNav.stepHighlight(1) == true, "Mute key finds Weink WeRead underlines even when KOReader native annotations are empty")
run_scheduled()
local wk_ctx_1 = CursorNav.getReadingContext()
check_eq(wk_ctx_1.selected_text, "奋发上进的生活才值得一过。", "Weink highlight 1 quote injected into reading context")
check(wk_ctx_1.selected_note:find("读书人甲", 1, true) ~= nil, "Weink highlight 1 thoughts injected into context")

-- 按 OK 一步直接弹出 Weink 原生想法弹窗（不再套一层 4 选项中间菜单！）
check(CursorNav.onRemoteKey("ok", "click") == true, "OK directly opens native Weink thought popup without extra menu")
check(mock_weink_popup_shown ~= nil and CursorNav.isWeinkThoughtPopup(mock_weink_popup_shown),
    "native Weink thought popup opened directly on single OK press")

-- 在微信想法弹窗打开期间：↓ 翻页；按语音键直接呼出微信评论编辑器预填语音并按 OK 直接发送！
check(CursorNav.handleWeinkPopupKey(mock_weink_popup_shown, "down", "click") == true, "remote Down pages forward in Weink thought popup")
check_eq(mock_weink_popup_pages_turned, 1, "Weink thought popup changePage(+1) called")
local ai_cnt_before_comment = #ai_requests
check(VoiceInject.injectText("这句话点透了人生意义", { no_input_mode = "ai_chat" }) == true,
    "voice while Weink thought popup open routes to Weink comment editor instead of AI chat")
run_scheduled()
check_eq(#ai_requests, ai_cnt_before_comment, "voice on Weink popup must NOT open AI chat")
check(mock_note_editor_dlg ~= nil and mock_note_editor_dlg:getInputText() == "这句话点透了人生意义",
    "Weink note_editor pre-filled with voice transcript")
check(mock_note_editor_dlg:onRemoteKey("ok", "click") == true, "OK inside voice comment editor submits directly to WeRead")
check_eq(#mock_weink_submitted, 1, "Weink thought_add background action triggered")
check_eq(mock_weink_submitted[1].kind, "thought_add", "submitted WeRead thought_add action")
check_eq(mock_weink_submitted[1].payload.content, "这句话点透了人生意义", "WeRead comment content matches voice transcript")
check_eq(mock_weink_submitted[1].payload.range, "10-40", "WeRead comment targets exact highlight range")

-- v0.2.8: 第 2 条为微信高亮的 AI 百科词汇（已纳入本页循环切换！）
check(CursorNav.stepHighlight(1) == true, "Mute key includes Weink AI百科 dictionary term in page cycle")
run_scheduled()
local wk_ctx_dict = CursorNav.getReadingContext()
check_eq(wk_ctx_dict.selected_text, "效率工程", "AI百科 term focused as item 2/3")
-- 按 OK 一步直接弹出 Weink 原生 AI 百科弹窗，支持方向键翻页与静音切下一条！
check(CursorNav.onRemoteKey("ok", "click") == true, "OK opens Weink native AI百科 popup")
check_eq(#mock_dict_lookups, 1, "Weink showDictLookup invoked for AI百科 term")
check_eq(mock_dict_lookups[1].term, "效率工程", "showDictLookup passed exact AI百科 term")
check_eq(mock_dict_lookups[1].is_dict_term, true, "showDictLookup marked dictionary_term=true")
check(CursorNav.isWeinkDictPopup(mock_dict_popup_shown) == true, "isWeinkDictPopup identifies Weink DictPopupWidget")
check(CursorNav.handleWeinkPopupKey(mock_dict_popup_shown, "down", "click") == true, "remote Down pages forward in Weink AI百科 popup")
check_eq(mock_dict_popup_pages_turned, 1, "AI百科 popup changePage(+1) called")

-- 再按静音键自动关闭 AI 百科弹窗并无缝跳到第 3 条微信划线，聚焦态按语音键直接评论该条划线！
check(CursorNav.stepHighlight(1) == true, "Mute key closes AI百科 popup and advances to highlight 3/3")
run_scheduled()
local wk_ctx_2 = CursorNav.getReadingContext()
check(wk_ctx_2.selected_text:find("发明家和运动家", 1, true) ~= nil, "Mute stepped seamlessly to Weink highlight 3")
check(VoiceInject.injectText("第一位现代管理咨询师确实名副其实", { no_input_mode = "ai_chat" }) == true,
    "voice directly on focused Weink highlight opens Weink comment editor")
run_scheduled()
check_eq(mock_note_editor_dlg:getInputText(), "第一位现代管理咨询师确实名副其实", "highlight 3 comment pre-filled")
check(mock_note_editor_dlg:onRemoteKey("ok", "click") == true, "OK submits highlight 3 comment")
check_eq(#mock_weink_submitted, 2, "second WeRead thought submitted")
check_eq(mock_weink_submitted[2].payload.range, "80-110", "highlight 3 range matched")

-- v0.2.8 本页双向循环验证：当前在第 3/3 条，再按下一条回到第 1/3 条；再按上一条(静音长按)回退到第 3/3 条，再按上一条回到第 2/3 条(AI百科)！
check(CursorNav.stepHighlight(1) == true, "next wraps around from 3/3 back to 1/3 on same page")
check_eq(CursorNav.getReadingContext().selected_text, "奋发上进的生活才值得一过。", "wrapped cleanly to item 1/3")
check(CursorNav.stepHighlight(-1) == true, "prev wraps around from 1/3 back to 3/3 on same page")
check(CursorNav.getReadingContext().selected_text:find("发明家和运动家", 1, true) ~= nil, "prev wrapped cleanly to item 3/3")
check(CursorNav.stepHighlight(-1) == true, "prev steps backward from 3/3 to 2/3 (AI百科)")
check_eq(CursorNav.getReadingContext().selected_text, "效率工程", "prev landed back on AI百科 item 2/3")

-- v0.3.2 方向上/下切想法 + 方向左/右翻页（通过真实 EventServer 链路验证）：
-- 1) 在划线聚焦态按 ↓ (KRemoteNextHighlight?key=down:click) 必须顺滑前进到第 3/3 条（绝不先退出重置回 1/3）；
-- 2) 在划线聚焦态按 → (GotoViewRel/1?key=right:click) 必须自动退出聚焦并直接翻书页！
check(CursorNav.isActive() == true and CursorNav.getMode() == "highlight", "highlight focus mode active before down/right keys")
UIManager_obj._window_stack = { { widget = walk_reader_ui } }
srv_cb("GET /koreader/event/KRemoteNextHighlight?key=down%3Aclick HTTP/1.0\r\nHost: 127.0.0.1:8766\r\n\r\n", mock_sock_client)
check(CursorNav.isActive() == true and CursorNav.getMode() == "highlight", "down key stays in highlight mode while stepping")
check(CursorNav.getReadingContext().selected_text:find("发明家和运动家", 1, true) ~= nil, "down key stepped cleanly from 2/3 to 3/3 without resetting")
local ev_cnt_before_right = #sent_events
srv_cb("GET /koreader/event/GotoViewRel/1?key=right%3Aclick HTTP/1.0\r\nHost: 127.0.0.1:8766\r\n\r\n", mock_sock_client)
check_eq(CursorNav.isActive(), false, "right page-turn key exits highlight focus automatically")
check_eq(#sent_events, ev_cnt_before_right + 1, "right key dispatched GotoViewRel page turn immediately")
check_eq(sent_events[#sent_events].name, "GotoViewRel", "dispatched GotoViewRel event on right key")

-- 验证整书复盘 (collectAllBookAnnotations) 仍自动收集微信读书划线且过滤 AI 百科词条
local book_dump, book_cnt = CursorNav.collectAllBookAnnotations(4000)
check_eq(book_cnt, 2, "collectAllBookAnnotations includes Weink book underlines (still ignoring dictionary hits)")
check(book_dump:find("奋发上进的生活才值得一过", 1, true) ~= nil, "book dump includes Weink underline text")

-- 7.4 v0.2.5 致命卡死回归验证：ShowMenu 防重入（重复按 OK 收起而非叠僵尸菜单）+ Back 强制兜底关闭
local open_menu_calls = 0
local active_menu_container = nil
local function makeMockMenuContainer(broken_close_cb)
    local mc
    local tm = {
        item_table_stack = {},
        backToUpperMenu = function(self)
            if #self.item_table_stack > 0 then
                table.remove(self.item_table_stack)
            end
        end,
        closeMenu = function()
            if broken_close_cb then
                -- 模拟 ReaderMenu.menu_container 被覆盖为 nil 后的僵尸菜单无响应状态
                return true
            end
            if active_menu_container then
                UIManager_obj:close(active_menu_container)
                active_menu_container = nil
            end
        end,
    }
    mc = { tm }
    return mc, tm
end
local orig_sendEvent = UIManager_obj.sendEvent
UIManager_obj.sendEvent = function(self, ev)
    if ev and ev.name == "ShowMenu" then
        open_menu_calls = open_menu_calls + 1
        local mc = makeMockMenuContainer(false)
        active_menu_container = mc
        UIManager_obj:show(mc)
        return true
    end
    return orig_sendEvent(self, ev)
end
UIManager_obj._window_stack = { { widget = walk_reader_ui } }
local ev_cb = tcp_servers[#tcp_servers].receiveCallback
local dummy_c = { send = function() end, close = function() end }
-- 第 1 次 OK (ShowMenu) 打开主菜单
ev_cb("GET /koreader/event/ShowMenu?key=ok:click HTTP/1.0\r\nHost: 127.0.0.1\r\n", dummy_c)
check_eq(open_menu_calls, 1, "first ShowMenu opens KOReader menu once")
check_eq(#UIManager_obj._window_stack, 2, "menu container pushed onto window stack")
-- 第 2 次 OK (ShowMenu) 绝不能叠加第二个菜单，必须干净收起已打开的菜单！
ev_cb("GET /koreader/event/ShowMenu?key=ok:click HTTP/1.0\r\nHost: 127.0.0.1\r\n", dummy_c)
check_eq(open_menu_calls, 1, "second ShowMenu must NOT reopen/stack duplicate menu")
check_eq(#UIManager_obj._window_stack, 1, "second ShowMenu cleanly toggles menu closed")
-- 再次打开后按 Back 键干净收起；即使遇到僵尸 menu_container (close_callback 失效) 也能被 Back 强制移除！
local zombie_mc = makeMockMenuContainer(true)
UIManager_obj:show(zombie_mc)
check_eq(#UIManager_obj._window_stack, 2, "zombie menu container on stack")
ev_cb("GET /koreader/event/Back?key=back:click HTTP/1.0\r\nHost: 127.0.0.1\r\n", dummy_c)
check_eq(#UIManager_obj._window_stack, 1, "Back force-closes even a zombie menu container so KOReader never freezes")
do
    local old_fm = package.loaded["apps/filemanager/filemanager"]
    local calls = 0
    local fm = { menu = { onShowMenu = function()
        calls = calls + 1
        active_menu_container = makeMockMenuContainer(false)
        UIManager_obj:show(active_menu_container)
    end } }
    package.loaded["apps/filemanager/filemanager"] = { instance = fm }
    local home = {name="homescreen", covers_fullscreen=true, onScreenOpenMenu=function()
        if fm.menu.activation_menu ~= "swipe" then fm.menu:onShowMenu() end
        return true
    end}
    UIManager_obj._window_stack = {{widget=fm},{widget=home}}
    local function power()
        ev_cb("GET /koreader/event/ShowMenu?key=power%3Aclick HTTP/1.0\r\n\r\n", dummy_c)
    end
    power()
    check_eq(calls, 1, "power opens the SimpleUI home top menu")
    power()
    check_eq(#UIManager_obj._window_stack, 2, "second power closes only the menu")
    check_eq(UIManager_obj:getNthTopWidget(1), home, "home stays visible")
    local dialog = {modal=true}
    UIManager_obj:show(dialog)
    power()
    check_eq(calls, 1, "no menu behind a dialog")
    UIManager_obj:close(dialog)
    fm.menu.activation_menu = "swipe"
    local body = '{"spec":"Dispatcher:show_menu","key":"power:click"}'
    ev_cb("POST /koreader/dispatcher HTTP/1.0\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body, dummy_c)
    check_eq(calls, 2, "native menu binding also works with swipe-only touch settings")
    power()
    executed_dispatcher = nil
    ev_cb("GET /koreader/event/RequestSuspend?key=power%3Along HTTP/1.0\r\n\r\n", dummy_c)
    check(executed_dispatcher and executed_dispatcher.suspend, "power long press keeps its binding")
    check_eq(calls, 2, "long press does not open a menu")
    package.loaded["apps/filemanager/filemanager"] = old_fm
    UIManager_obj._window_stack = {{widget=walk_reader_ui}}
end
UIManager_obj.sendEvent = orig_sendEvent

-- 7.5 v0.2.6 蓝牙电源随 KRemote 启停开关与后台异步断电验证
local bt_off_calls, bt_restore_calls = 0, 0
local saved_bt_cfg = { restore_stock_bt_on_exit = false, devices = {}, key_map = {} }
local bt_pref_backend = {
    isDaemonRunningFast = function() return false, nil end,
    getStatus = function() return { connected = false } end,
    getConfig = function() return saved_bt_cfg end,
    saveConfig = function(_, c) saved_bt_cfg = c; return { ok = true, config = c }, nil end,
    powerOffBTAsync = function() bt_off_calls = bt_off_calls + 1; return true, "bt-off scheduled" end,
    restoreStockBTAsync = function() bt_restore_calls = bt_restore_calls + 1; return true, "bt-restore scheduled" end,
}
local bt_panel = PanelDialog:new{ plugin = plugin, backend = bt_pref_backend, active_tab = "devices" }
bt_panel:paintTo(mock_bb, 0, 0)
check(bt_panel._layout_metrics.content_h <= mock_screen_h, "devices tab with 2x2 footer fits comfortably on single screen")
local dev_cells = collectTapCells(bt_panel)
check(dev_cells["pref_bt_follow"] ~= nil, "devices tab exposes pref_bt_follow toggle pill")
-- 初始为随服务关蓝牙 (restore_stock_bt_on_exit=false)，点一次切为恢复原生蓝牙并异步拉起
dev_cells["pref_bt_follow"]:onTapKRemoteCell()
check_eq(saved_bt_cfg.restore_stock_bt_on_exit, true, "toggling pref_bt_follow off sets restore_stock_bt_on_exit=true")
check_eq(bt_restore_calls, 1, "toggling pref_bt_follow off while stopped calls restoreStockBTAsync")
-- 再点一次切回随服务关蓝牙并异步断电蓝牙
dev_cells = collectTapCells(bt_panel)
dev_cells["pref_bt_follow"]:onTapKRemoteCell()
check_eq(saved_bt_cfg.restore_stock_bt_on_exit, false, "toggling pref_bt_follow on sets restore_stock_bt_on_exit=false")
check_eq(bt_off_calls, 1, "toggling pref_bt_follow on while stopped calls powerOffBTAsync")
bt_panel:onClose()

-- 7.6 v0.2.7 回归验证：
--   (1) 书籍阅读界面按返回键直接发 Home 关闭书籍回书架（不触发「位置历史记录为空」→「退出 KOReader」）
--   (2) 书架(FileManager)按返回键仍走正常 Back
--   (3) 停止服务文案准确反映「蓝牙已同步关闭」；启动服务后自动重连观察器无须手动点「连接」即自动刷新为已连接
local v027_events = {}
local orig_sendEvent_v027 = UIManager_obj.sendEvent
UIManager_obj.sendEvent = function(self, ev)
    if ev and ev.name then
        table.insert(v027_events, ev.name)
    end
    return true
end
CursorNav.exit(true)
local link_selected_flag = true
local link_cleared_count = 0
walk_reader_ui.link = {
    isPageLinkSelected = function() return link_selected_flag end,
    clearSelectedPageLink = function()
        link_selected_flag = false
        link_cleared_count = link_cleared_count + 1
    end,
}
package.loaded["apps/reader/readerui"] = { instance = walk_reader_ui }
UIManager_obj._window_stack = { { widget = walk_reader_ui } }
-- 若当前页有选中链接，第一次 Back 先清链接不关书
ev_cb("GET /koreader/event/Back?key=back:click HTTP/1.0\r\nHost: 127.0.0.1\r\n", dummy_c)
check_eq(link_cleared_count, 1, "Back clears selected page link first if one is focused")
check_eq(#v027_events, 0, "clearing selected page link does not close book yet")
-- 正常阅读状态按 Back：直接发送 Home 关闭书籍回书架！
ev_cb("GET /koreader/event/Back?key=back:click HTTP/1.0\r\nHost: 127.0.0.1\r\n", dummy_c)
check_eq(#v027_events, 1, "Back inside book dispatches one event")
check_eq(v027_events[1], "Home", "Back inside book sends Home to close book to bookshelf instead of ReaderBack")
-- 已在书架（FileManager）时按 Back：正常派发 Back
local mock_fm = { name = "FileManager" }
package.loaded["apps/filemanager/filemanager"] = { instance = mock_fm }
UIManager_obj._window_stack = { { widget = mock_fm } }
ev_cb("GET /koreader/event/Back?key=back:click HTTP/1.0\r\nHost: 127.0.0.1\r\n", dummy_c)
check_eq(v027_events[2], "Back", "Back on FileManager bookshelf still dispatches normal Back")
UIManager_obj.sendEvent = orig_sendEvent_v027
package.loaded["apps/filemanager/filemanager"] = nil
walk_reader_ui.link = nil

-- 面板启停服务与自动重连观察器测试
local mock_srv_running = true
local mock_srv_connected = false
local mock_poll_count = 0
local mock_toggle_backend = {
    isDaemonRunningFast = function() return mock_srv_running, mock_srv_running and "1234" or nil end,
    getStatus = function()
        mock_poll_count = mock_poll_count + 1
        if mock_poll_count >= 3 then
            mock_srv_connected = true
        end
        return {
            bt_ready = mock_srv_running,
            connected = mock_srv_connected,
            device_address = mock_srv_connected and "02:00:00:00:00:01" or "",
            device_name = mock_srv_connected and "Chromecast Remote" or "",
        }
    end,
    getConfig = function()
        return {
            restore_stock_bt_on_exit = false,
            devices = { { address = "02:00:00:00:00:01", addr_type = 0, name = "Chromecast Remote", auto_connect = true } },
            key_map = {},
        }
    end,
}
local mock_toggle_plugin = {
    getPref = function(_, k)
        if k == "bt_follow_service" then return true end
        return true
    end,
    setPref = function() end,
    stopService = function() mock_srv_running = false; mock_srv_connected = false end,
    startService = function() mock_srv_running = true; mock_srv_connected = false; mock_poll_count = 0; return true, "started" end,
}
local toggle_panel = PanelDialog:new{ plugin = mock_toggle_plugin, backend = mock_toggle_backend, active_tab = "devices" }
-- 停止服务：反馈文案必须反映“蓝牙已同步关闭”，不能再出现过时的“原生蓝牙已释放”
toggle_panel:onToggleService()
run_scheduled()
check(toggle_panel.running == false, "onToggleService stops running service")
check(toggle_panel.feedback_text:find("蓝牙已同步关闭", 1, true) ~= nil,
    "stopping service with bt_follow=true reports Bluetooth powered off")
check(toggle_panel.feedback_text:find("原生蓝牙已释放", 1, true) == nil,
    "stopping service no longer displays stale stock-BT-released copy")
-- 重新启动服务：自动重连观察器在后台把面板更新为已连接，无需用户手点连接按钮，且连上后立即停轮询
toggle_panel:onToggleService()
run_scheduled() -- runAsyncAction -> startService + reloadData(#1) + schedule watcher
check(toggle_panel.running == true, "onToggleService restarts service")
run_scheduled() -- watcher tick 1 -> poll(#2, still connecting)
run_scheduled() -- watcher tick 2 -> poll(#3, connected=true -> stops watcher!)
check(toggle_panel.status and toggle_panel.status.connected == true,
    "startup auto-connect watcher detects automatic reconnection without clicking Connect")
check(toggle_panel.feedback_text:find("遥控器已自动连接", 1, true) ~= nil,
    "panel feedback updates automatically once remote reconnects")
check_eq(run_scheduled(), 0, "auto-connect watcher stops immediately once remote connects (zero idle polling)")
toggle_panel:onClose()

-- 7.7 v0.3.1 双模界面遥控引擎（TouchMenu 原生 FORCED_FOCUS 细下划线 + 极细透明小圆环 "ui" 灰度微刷 + 区间重叠寻路）
;(function()
local UINav = require("kremote_lib/ui_nav")
local Device_mod = require("device")
UINav.setEnabled(true)
check_eq(Device_mod.hasDPad, nil, "v0.3.1 UINav NEVER mutates Device.hasDPad (pure native touch mode)")
check_eq(Device_mod.hasKeys, nil, "v0.3.1 UINav NEVER mutates Device.hasKeys")
check_eq(Device_mod:isTouchDevice(), true, "UINav preserves Device:isTouchDevice()")

-- 在书籍正文顶层（ReaderUI.instance）绝不拦截
package.loaded["apps/reader/readerui"] = { instance = walk_reader_ui }
check_eq(UINav.shouldIntercept(walk_reader_ui), false, "UINav stays inert on ReaderUI book reading screen")

-- A staggered dialog: a widget, a clipped child touch zone, and two tap
-- ranges sharing one owner. Exercise the same entry point as the remote.
do
    local function rect(x,y,w,h) return Geom:new{x=x,y=y,w=w,h=h} end
    local start = {dimen=rect(40,400,80,40), callback=function() end}
    local hit, tapped
    local zone = {def={id="action"}, gs_range={ges="tap",range=rect(142,445,100,60)},
        handler=function(ges) hit = "zone"; tapped = ges.pos; return true end}
    local clip = {dimen=rect(140,400,150,60), _scrollBy=function() end,
        _max_scroll_offset_x=0, _max_scroll_offset_y=0,
        [1]={_ordered_touch_zones={zone}}}
    local split = {dimen=rect(300,600,80,50), ges_events={ Item={
        {ges="tap",range=rect(300,600,18,40)}, {ges="tap",range=rect(320,600,18,40)}
    }}}
    local modal = {modal=true, [1]=start, [2]=clip, [3]=split, paintTo=function() end,
        handleEvent=function(_, ev)
            local pos=ev.args[1].pos
            if ev.args[1].ges ~= "tap" then return false end
            if pos.x>=142 and pos.x<242 and pos.y>=445 and pos.y<460 then
                return zone.handler(ev.args[1])
            end
            hit = pos.x >= 320 and "second" or "first"
            return true
        end}
    UIManager_obj._window_stack={{widget=modal}}
    UINav.clearPointer(true)
    local targets=UINav._collectTargets(modal)
    check_eq(#targets,4,"nested zone and tightly spaced sibling gesture ranges remain distinct")
    check_eq(targets[2].dimen.h,15,"zone retains its visible strip even with original center outside crop")
    UINav.handleRemoteKey(modal,"down","click")
    check_eq(UINav._getPointerState().target.widget,start,"first visible control is focused")
    UINav.handleRemoteKey(modal,"right","click")
    check_eq(UINav._getPointerState().target.tz,zone,"Right can reach an offset child button")
    UINav.handleRemoteKey(modal,"ok","click")
    check(hit=="zone" and tapped.y>=445 and tapped.y<460,"OK lands in the visible strip")
    UINav.handleRemoteKey(modal,"down","click")
    UINav.handleRemoteKey(modal,"right","click")
    UINav.handleRemoteKey(modal,"right","click")
    check_eq(UINav._getPointerState().target.cx,309,"modal row end advances to the following visible control")
    UINav.handleRemoteKey(modal,"right","click")
    check_eq(UINav._getPointerState().target.cx,329,"focus keeps distinct gesture ranges on one widget")
    UINav.handleRemoteKey(modal,"ok","click")
    check_eq(hit,"second","OK activates the selected one of two adjacent ranges")

    clip.dimen.h=40
    check_eq(#UINav._collectTargets(modal),3,"a fully clipped touch zone disappears")
    UINav.clearPointer(true)

    -- Same scroll context: geometry wins before the old row wrap or page turn.
    local shifted={dimen=rect(150,449,80,40),callback=function() end}
    local gap_host={ [1]=start,[2]=shifted,paintTo=function() end,
        onNextPage=function() error("visible button must precede paging") end }
    UIManager_obj._window_stack={{widget=gap_host}}
    UINav.handleRemoteKey(gap_host,"down","click")
    UINav.handleRemoteKey(gap_host,"right","click")
    check_eq(UINav._getPointerState().target.widget,shifted,"horizontal move reaches diagonally offset neighbor")
    UINav.handleRemoteKey(gap_host,"left","click")
    check_eq(UINav._getPointerState().target.widget,start,"opposite direction returns across the same gap")
    UINav.clearPointer(true)
end

-- A. TouchMenu 顶栏菜单：零侵入原生 FocusManager.FORCED_FOCUS（绝不标 "all" dirty，绝不画圆环）
local tm_switched_tab = nil
local tm_closed = 0
local tm_tapped = {}
local tm_move_flags = {}
local tm_item1 = { id = "item1", onTapSelect = function() table.insert(tm_tapped, "item1"); return true end }
local tm_item2 = { id = "item2", onTapSelect = function() table.insert(tm_tapped, "item2"); return true end }
local tm_tab2_item1 = { id = "tab2_item1", onTapSelect = function() table.insert(tm_tapped, "tab2_item1"); return true end }
local tm_mock = {
    cur_tab = 1,
    page = 1,
    page_num = 1,
    selected = { x = 1, y = 1 },
    tab_item_table = { { icon = "tab1" }, { icon = "tab2" } },
    item_table_stack = {},
    layout = {
        { { id = "icon1" }, { id = "icon2" } },
        { [1] = tm_item1 },
        { [1] = tm_item2 },
    },
    moveFocusTo = function(self, x, y, flags)
        self.selected = { x = x, y = y }
        table.insert(tm_move_flags, flags)
        return true
    end,
    switchMenuTab = function(self, next_tab)
        tm_switched_tab = next_tab
        self.cur_tab = next_tab
        self.layout = {
            { { id = "icon1" }, { id = "icon2" } },
            { [next_tab] = tm_tab2_item1 },
        }
        self.selected = { x = next_tab, y = 1 }
    end,
    backToUpperMenu = function() end,
    closeMenu = function() tm_closed = tm_closed + 1 end,
}
local tm_container = { tm_mock, paintTo = function() end }
UIManager_obj._window_stack = { { widget = walk_reader_ui }, { widget = tm_container } }
-- 刚打开未移动焦点时直接按 OK：干净关闭菜单
check(UINav.handleRemoteKey(tm_container, "ok", "click") == true, "TouchMenu OK without focus closes menu cleanly")
check_eq(tm_closed, 1, "TouchMenu closeMenu called once")

-- 使用方向键激活原生 FORCED_FOCUS 焦点，验证零 "all" dirty 重绘
UIManager_obj._window_stack = { { widget = walk_reader_ui }, { widget = tm_container } }
local tm_dirty_before = #dirty_calls
check(UINav.handleRemoteKey(tm_container, "down", "click") == true, "TouchMenu Down focuses item 1 via FORCED_FOCUS")
check_eq(tm_mock.selected.y, 2, "TouchMenu focused row 2")
check_eq(tm_move_flags[#tm_move_flags], 4, "TouchMenu passed FORCED_FOCUS=4 without mutating Device.hasDPad")
check_eq(UINav._getPointerState().target, nil, "TouchMenu does NOT draw ring pointer")
check(UINav.handleRemoteKey(tm_container, "down", "click") == true, "TouchMenu Down advances to row 3")
check_eq(tm_mock.selected.y, 3, "TouchMenu focused row 3")
-- 子菜单内按 → 不越层乱切顶栏；按 Back 先退回顶栏 (y=1)，再按 → 切到 Tab 2 且稳留顶栏 (2,1)，再按 OK/↓ 进入 Tab 2 子菜单！
check(UINav.handleRemoteKey(tm_container, "right", "click") == true, "TouchMenu Right inside 1-page submenu stays in submenu without leaking to top tab")
check_eq(tm_mock.cur_tab, 1, "sub-menu Right did NOT jump to tab 2")
check(UINav.handleRemoteKey(tm_container, "back", "click") == true, "TouchMenu Back from submenu returns cleanly to top tab bar")
check_eq(tm_mock.selected.y, 1, "TouchMenu Back landed on top tab bar row 1")
check(UINav.handleRemoteKey(tm_container, "right", "click") == true, "TouchMenu Right on top tab bar switches to tab 2")
check_eq(tm_switched_tab, 2, "TouchMenu switched to tab 2")
check_eq(tm_mock.selected.y, 1, "TouchMenu stays on top tab bar after switching tab so consecutive Right browses tabs")
check(UINav.handleRemoteKey(tm_container, "down", "click") == true, "TouchMenu Down enters tab 2 submenu row 2")
check_eq(tm_mock.selected.y, 2, "TouchMenu entered tab 2 row 2")
check(UINav.handleRemoteKey(tm_container, "ok", "click") == true, "TouchMenu OK triggers item:onTapSelect directly")
check_eq(table.concat(tm_tapped, ","), "tab2_item1", "TouchMenu activated focused item cleanly once")
local had_all_dirty_on_tm = false
for di = tm_dirty_before + 1, #dirty_calls do
    if dirty_calls[di].w == "all" then had_all_dirty_on_tm = true end
end
check_eq(had_all_dirty_on_tm, false, "TouchMenu native focus NEVER triggers setDirty('all') background redraw")

-- B. FileManager + 多页 CoverBrowser + SimpleUI 底栏 TouchZones (def.id) + 极细镂空小圆环与 "ui" 灰度微刷
local fm_gestures = {}
local nav_tab_clicks = {}
local fc_page1_b1 = { id = "p1_b1", dimen = Geom:new{ x = 60,  y = 140, w = 260, h = 360 } }
local fc_page1_b2 = { id = "p1_b2", dimen = Geom:new{ x = 380, y = 140, w = 260, h = 360 } }
local fc_page2_b1 = { id = "p2_b1", dimen = Geom:new{ x = 60,  y = 140, w = 260, h = 360 } }
local fc_mock = {
    page = 1,
    page_num = 2,
    layout = { { fc_page1_b1, fc_page1_b2 } },
    onNextPage = function(self)
        self.page = 2
        self.layout = { { fc_page2_b1 } }
    end,
    onPrevPage = function(self)
        self.page = 1
        self.layout = { { fc_page1_b1, fc_page1_b2 } }
    end,
}
local fm_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    file_chooser = fc_mock,
    _ordered_touch_zones = {
        {
            def = { id = "simpleui_hs_footer_tap" },
            gs_range = { ges = "tap", range = Geom:new{ x = 0, y = 1320, w = 1072, h = 128 } },
            handler = function() table.insert(nav_tab_clicks, "WRONG_FOOTER"); return true end,
        },
        {
            def = { id = "navbar_pos_1" },
            gs_range = { ges = "tap", range = Geom:new{ x = 80, y = 1340, w = 200, h = 90 } },
            handler = function() table.insert(nav_tab_clicks, "tab1"); return true end,
        },
        {
            def = { id = "navbar_pos_2" },
            gs_range = { ges = "tap", range = Geom:new{ x = 360, y = 1340, w = 200, h = 90 } },
            handler = function() table.insert(nav_tab_clicks, "tab2"); return true end,
        },
    },
    paintTo = function() end,
    handleEvent = function(_, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] then
            table.insert(fm_gestures, ev.args[1])
            return true
        end
        return false
    end,
}
UIManager_obj._window_stack = { { widget = fm_host } }
local dirty_before = #dirty_calls
check(UINav.handleRemoteKey(fm_host, "down", "click") == true, "FM first Down places ring on book 1")
check_eq(UINav._getPointerState().target.widget, fc_page1_b1, "FM ring starts on book 1")
local d_last = dirty_calls[#dirty_calls]
check(#dirty_calls > dirty_before, "moving ring queued dirty repaint")
check_eq(d_last.w, fm_host, "ring repaint targets host widget directly (no full-stack lag)")
check_eq(d_last.m, "ui", "ring repaint uses 'ui' grayscale mode (NEVER 1-bit 'fast' square patch on book covers)")
check(d_last.r ~= nil and d_last.r.w <= 48 and d_last.r.h <= 48, "ring dirty region is tight ~32px box")

-- 验证极细双层透明小圆环绘制（1~2px 白外轮廓 + 2px 炭灰环，无内白填充圈）
local painted_circles = {}
local ring_bb = {
    paintCircle = function(_, cx, cy, r, c, w)
        table.insert(painted_circles, { cx = cx, cy = cy, r = r, c = c, w = w })
    end,
}
fm_host:paintTo(ring_bb, 0, 0)
check_eq(#painted_circles, 2, "slim hollow ring paints exactly 2 thin circles (white outer + thin charcoal ring)")
check_eq(painted_circles[1].c, 0xFF, "white halo remains visible on dark covers")
check_eq(painted_circles[2].c, 0x33, "ring shares the charcoal foreground")
check(painted_circles[2].r <= 14, "slim ring radius stays compact (<= 14px)")
check(painted_circles[2].w <= 3, "slim ring stroke stays crisp & thin (<= 3px)")
check_eq(painted_circles[2].cx, 190, "ring center X matches book 1 cover center")
check_eq(painted_circles[2].cy, 320, "ring center Y matches book 1 cover center")

-- 右移到第 2 本书 -> 再右移自动翻至第 2 页并聚焦第 2 页第 1 本书
check(UINav.handleRemoteKey(fm_host, "right", "click") == true, "FM Right moves ring to book 2")
check_eq(UINav._getPointerState().target.widget, fc_page1_b2, "FM ring landed on book 2")
check(UINav.handleRemoteKey(fm_host, "right", "click") == true, "FM Right at right edge turns to page 2")
check_eq(fc_mock.page, 2, "FileChooser turned to page 2")
check_eq(UINav._getPointerState().target.widget, fc_page2_b1, "FM ring refocused page 2 book 1")

-- OK 单击打开书籍 + 长按发 hold + hold_release 弹出操作菜单
check(UINav.handleRemoteKey(fm_host, "ok", "click") == true, "FM OK click opens book 1 on page 2")
check_eq(#fm_gestures, 1, "FM OK click dispatched single tap gesture")
check_eq(fm_gestures[1].ges, "tap", "FM click gesture is tap")
check_eq(fm_gestures[1].pos.x, 190, "FM tap hits center X of book")
check_eq(fm_gestures[1].pos.y, 320, "FM tap hits center Y of book")

check(UINav.handleRemoteKey(fm_host, "down", "click") == true, "FM re-lights ring on book")
check(UINav.handleRemoteKey(fm_host, "ok", "long") == true, "FM OK long triggers hold + hold_release")
check_eq(#fm_gestures, 3, "FM long dispatched hold followed by hold_release")
check_eq(fm_gestures[2].ges, "hold", "first long event is hold")
check_eq(fm_gestures[3].ges, "hold_release", "second long event is hold_release")

-- 向下切到 SimpleUI 底栏 Tab，OK 直接触发 TouchZone handler
check(UINav.handleRemoteKey(fm_host, "down", "click") == true, "FM re-lights ring on book")
check(UINav.handleRemoteKey(fm_host, "down", "click") == true, "FM Down steps onto SimpleUI bottom navbar tab 1")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_1", "ring stepped cleanly onto navbar_pos_1")
check(UINav.handleRemoteKey(fm_host, "right", "click") == true, "FM Right moves along bottom navbar to tab 2")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_2", "ring stepped cleanly onto navbar_pos_2")
check(UINav.handleRemoteKey(fm_host, "ok", "click") == true, "FM OK activates navbar_pos_2 TouchZone")
check_eq(table.concat(nav_tab_clicks, ","), "tab2", "navbar_pos_2 handler fired once and skipped footer_tap")

do
    local fills, borders = {}, {}
    UINav.setShowTargetNumbers(true)
    check(UINav.handleRemoteKey(fm_host, "down", "click"), "target number overlay enabled")
    fm_host:paintTo({
        paintCircle = function() end,
        paintRoundedRect = function(_, x, y, w, h, c) fills[#fills+1] = c end,
        paintBorder = function(_, x, y, w, h, bw, c) borders[c] = true end,
    }, 0, 0)
    check(#fills >= 2 and fills[1] == 0xE0 and fills[2] == 0xE0, "target numbers sit on light gray")
    check(borders[0x52] and not borders[0], "target outlines avoid pure black")
    UINav.setShowTargetNumbers(false)
end

-- C. SimpleUI 主页实机同款布局：正在阅读(全宽大横卡) + 阅读统计 + 4列最近阅读(局部书架翻页) + 未挂载幽灵 title_bar
local shelf_swipes = {}
local home_gestures = {}
local ghost_titlebar = {
    left_button = { dimen = Geom:new{ x = 0, y = 0, w = 88, h = 88 }, callback = function() end },
}
local currently_card = {
    id = "currently_book",
    dimen = Geom:new{ x = 50, y = 220, w = 972, h = 240 },
    ges_events = { TapBook = { { ges = "tap" } } },
}
local stats_card = {
    id = "reading_stats",
    dimen = Geom:new{ x = 50, y = 500, w = 972, h = 130 },
    ges_events = { TapStatCard = { { ges = "tap" } } },
}
local shelf_b1 = {
    id = "recent_1",
    dimen = Geom:new{ x = 50, y = 680, w = 210, h = 300 },
    ges_events = { TapBook = { { ges = "tap" } } },
}
local shelf_b2 = {
    id = "recent_2",
    dimen = Geom:new{ x = 290, y = 680, w = 210, h = 300 },
    ges_events = { TapBook = { { ges = "tap" } } },
}
local shelf_p2_b1 = {
    id = "recent_p2_1",
    dimen = Geom:new{ x = 50, y = 680, w = 210, h = 300 },
    ges_events = { TapBook = { { ges = "tap" } } },
}
local swipe_area = {
    dimen = Geom:new{ x = 40, y = 660, w = 990, h = 340 },
    ges_events = { Swipe = { { ges = "swipe" } } },
    onSwipe = function(self, _, ges)
        table.insert(shelf_swipes, ges.direction)
        if ges.direction == "west" then
            self[1] = shelf_p2_b1
            self[2] = nil
            return true
        end
        return false
    end,
    [1] = shelf_b1,
    [2] = shelf_b2,
}
local sui_home = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    title_bar = ghost_titlebar, -- 未渲染幽灵 title_bar 绝不能混入候选目标！
    paintTo = function() end,
    handleEvent = function(_, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] then
            table.insert(home_gestures, ev.args[1])
            return true
        end
        return false
    end,
    [1] = { currently_card, stats_card, swipe_area },
}
UIManager_obj._window_stack = { { widget = sui_home } }
-- 首次按 ↓ 必先落在「正在阅读」（绝不会落到幽灵 title_bar）
check(UINav.handleRemoteKey(sui_home, "down", "click") == true, "SimpleUI home first Down selects Currently Reading card")
check_eq(UINav._getPointerState().target.widget, currently_card, "ghost title_bar ignored; ring starts directly on Currently Reading")
check(UINav._getPointerState().target.px < 200, "wide Currently Reading card anchors ring cleanly over left cover area")
-- 向下经过阅读统计 -> 到达最近阅读书架 -> 移到最左列书 1 -> 按 ↑ 必须精准回到阅读统计 -> 再按 ↑ 必中正在阅读！
check(UINav.handleRemoteKey(sui_home, "down", "click") == true, "Down moves to reading_stats")
check_eq(UINav._getPointerState().target.widget, stats_card, "ring on reading_stats")
check(UINav.handleRemoteKey(sui_home, "down", "click") == true, "Down moves into recent shelf")
if UINav._getPointerState().target.widget == shelf_b2 then
    check(UINav.handleRemoteKey(sui_home, "left", "click") == true, "Left moves to leftmost recent book 1")
end
check_eq(UINav._getPointerState().target.widget, shelf_b1, "ring on leftmost recent book 1")
check(UINav.handleRemoteKey(sui_home, "up", "click") == true, "Up from leftmost book 1 hits full-width reading_stats (interval overlap)")
check_eq(UINav._getPointerState().target.widget, stats_card, "interval-overlap Up hit reading_stats without skipping")
check(UINav.handleRemoteKey(sui_home, "up", "click") == true, "Up again hits full-width Currently Reading card")
check_eq(UINav._getPointerState().target.widget, currently_card, "Currently Reading card 100% reachable via Up")
-- OK 长按「正在阅读」落点应在左侧封面区域内（兼容 SimpleUI onHoldBook 封面判定）
check(UINav.handleRemoteKey(sui_home, "ok", "long") == true, "Long OK on Currently Reading sends hold+hold_release on cover")
check_eq(home_gestures[1].ges, "hold", "Currently Reading long press sends hold")
check(home_gestures[1].pos.x < 200, "Currently Reading long press hits left cover zone")
-- 最近阅读模块边缘向右触发局部 swipe_area 翻页
check(UINav.handleRemoteKey(sui_home, "down", "click") == true, "re-focus currently")
check(UINav.handleRemoteKey(sui_home, "down", "click") == true, "move to stats")
check(UINav.handleRemoteKey(sui_home, "down", "click") == true, "move to recent")
if UINav._getPointerState().target.widget == shelf_b1 then
    check(UINav.handleRemoteKey(sui_home, "right", "click") == true, "move to shelf_b2")
end
check(UINav.handleRemoteKey(sui_home, "right", "click") == true, "Right at shelf edge swipes module west")
check_eq(table.concat(shelf_swipes, ","), "west", "local book grid swipe_area received west swipe")
check_eq(UINav._getPointerState().target.widget, shelf_p2_b1, "ring refocused page 2 book inside same shelf module")

-- SimpleUI sui_window._wrapper 多页回翻 + 透采底栏（且底栏微刷自动切 "all" 合成）
local sui_win_inst = { _current_page = 2, _total_pages = 3 }
local sui_win_wrapper = {
    _sui_window_instance = sui_win_inst,
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1300 },
    page_num = 3,
    paintTo = function() end,
    handleEvent = function() return true end,
    onNextPage = function() sui_win_inst._current_page = sui_win_inst._current_page + 1; return true end,
    onPrevPage = function() sui_win_inst._current_page = sui_win_inst._current_page - 1; return true end,
    [1] = { dimen = Geom:new{ x = 80, y = 200, w = 260, h = 340 }, callback = function() end },
}
UIManager_obj._window_stack = { { widget = fm_host }, { widget = sui_win_wrapper } }
check(UINav.handleRemoteKey(sui_win_wrapper, "down", "click") == true, "sui_window Down lights ring")
check(UINav.handleRemoteKey(sui_win_wrapper, "left", "click") == true, "sui_window Left flips back from page 2 to page 1")
check_eq(sui_win_inst._current_page, 1, "sui_window._wrapper turned back to page 1")
check(UINav.handleRemoteKey(sui_win_wrapper, "down", "click") == true, "sui_window Down steps onto underlying navbar")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_1", "sui_window pierced through to bottom navbar_pos_1")
check_eq(dirty_calls[#dirty_calls].w, "all", "underlay navbar below semi-overlay sui_window uses 'all' composite")
check_eq(dirty_calls[#dirty_calls].m, "ui", "underlay navbar refresh still uses 'ui' grayscale mode")

-- C2. v0.3.2 实机「书库」截图复现：顶栏(< | 书库 | 🔍 | ...) 与第 1 排书封面顶部仅相隔 12px！
--     验证严格行带分组：初始按 ↓ 跳过顶栏落到《管理百年》，按 → 100% 去同行《小狗钱钱2》（绝不跳去上方 🔍！），
--     按 ↑ 才进入顶栏并在顶栏行内左右切换；翻页栏(<< < > >>)内左右循环绝不误翻整页；
--     且在书库上收到 KRemoteNextHighlight?key=down:click 走 UINav 下移而不触发划线切换！
local lib_top_back   = { id = "top_back",   dimen = Geom:new{ x = 20,  y = 20, w = 64, h = 68 }, callback = function() end }
local lib_top_title  = { id = "top_title",  dimen = Geom:new{ x = 100, y = 20, w = 110, h = 68 }, callback = function() end }
local lib_top_search = { id = "top_search", dimen = Geom:new{ x = 240, y = 20, w = 72, h = 68 }, callback = function() end }
local lib_top_more   = { id = "top_more",   dimen = Geom:new{ x = 970, y = 20, w = 72, h = 68 }, callback = function() end }
local lib_r1_b1 = { id = "管理百年",   dimen = Geom:new{ x = 20,  y = 100, w = 240, h = 350 }, callback = function() end }
local lib_r1_b2 = { id = "小狗钱钱2",  dimen = Geom:new{ x = 285, y = 100, w = 240, h = 350 }, callback = function() end }
local lib_r1_b3 = { id = "知更鸟",     dimen = Geom:new{ x = 550, y = 100, w = 240, h = 350 }, callback = function() end }
local lib_r1_b4 = { id = "三体",       dimen = Geom:new{ x = 815, y = 100, w = 240, h = 350 }, callback = function() end }
local lib_r2_b1 = { id = "逻辑新引",   dimen = Geom:new{ x = 20,  y = 480, w = 240, h = 350 }, callback = function() end }
local lib_r2_b2 = { id = "鲁迅全集",   dimen = Geom:new{ x = 285, y = 480, w = 240, h = 350 }, callback = function() end }
local lib_pg_prev = { id = "pg_prev",  dimen = Geom:new{ x = 320, y = 1230, w = 60, h = 50 }, callback = function() end }
local lib_pg_next = { id = "pg_next",  dimen = Geom:new{ x = 700, y = 1230, w = 60, h = 50 }, callback = function() end }
local lib_paged = 0
local lib_screen = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    page = 1,
    page_num = 3,
    onNextPage = function(self) lib_paged = lib_paged + 1; self.page = self.page + 1; return true end,
    onPrevPage = function(self) self.page = math.max(1, self.page - 1); return true end,
    paintTo = function() end,
    handleEvent = function() return true end,
    [1] = {
        lib_top_back, lib_top_title, lib_top_search, lib_top_more,
        lib_r1_b1, lib_r1_b2, lib_r1_b3, lib_r1_b4,
        lib_r2_b1, lib_r2_b2,
        lib_pg_prev, lib_pg_next,
    },
}
UIManager_obj._window_stack = { { widget = lib_screen } }
-- 模拟新默认 down:click = KRemoteNextHighlight 经 EventServer 到达书库：必须由 UINav 接管并跳过顶栏落到《管理百年》！
srv_cb("GET /koreader/event/KRemoteNextHighlight?key=down%3Aclick HTTP/1.0\r\nHost: 127.0.0.1:8766\r\n\r\n", mock_sock_client)
check_eq(UINav._getPointerState().target.widget, lib_r1_b1, "Library first Down skips top chrome and lands directly on book 1 (管理百年)")
-- 关键回归：按右键去第 2 本书，绝不允许跳到仅相距 12px 的上方搜索 🔍！
check(UINav.handleRemoteKey(lib_screen, "right", "click") == true, "Library Right from book 1 stays strictly inside book row 1")
check_eq(UINav._getPointerState().target.widget, lib_r1_b2, "Library Right landed on book 2 (小狗钱钱2), NEVER jumped up to search icon")
check(UINav.handleRemoteKey(lib_screen, "left", "click") == true, "Library Left returns to book 1")
check_eq(UINav._getPointerState().target.widget, lib_r1_b1, "back on book 1")
-- 按 ↑ 才切到顶栏行，且顶栏内左右严格在顶栏内部切换
check(UINav.handleRemoteKey(lib_screen, "up", "click") == true, "Library Up from book row 1 enters top chrome row")
local top_row_w = UINav._getPointerState().target.widget
check(top_row_w == lib_top_back or top_row_w == lib_top_title, "Up landed on left side of top bar")
check(UINav.handleRemoteKey(lib_screen, "down", "click") == true, "Down from top bar returns cleanly to book row 1")
check_eq(UINav._getPointerState().target.widget, lib_r1_b1, "Down returned to book 1")
-- 下移到第 2 排书 -> 再下移到翻页栏 -> 在翻页栏最右端按 → 仅在翻页栏行内循环，不误翻整页
check(UINav.handleRemoteKey(lib_screen, "down", "click") == true, "Down moves to book row 2 col 1")
check_eq(UINav._getPointerState().target.widget, lib_r2_b1, "landed on row 2 col 1 (逻辑新引)")
check(UINav.handleRemoteKey(lib_screen, "down", "click") == true, "Down moves into pager bar row")
check_eq(UINav._getPointerState().target.widget, lib_pg_prev, "landed on pager bar prev")
check(UINav.handleRemoteKey(lib_screen, "right", "click") == true, "Right inside pager bar moves to next arrow")
check_eq(UINav._getPointerState().target.widget, lib_pg_next, "landed on pager bar next")
check(UINav.handleRemoteKey(lib_screen, "right", "click") == true, "Right at end of pager bar wraps inside pager bar without auto-paging")
check_eq(UINav._getPointerState().target.widget, lib_pg_prev, "wrapped cleanly inside pager bar")
check_eq(lib_paged, 0, "pager bar Right did NOT falsely trigger onNextPage")

-- D. Weink 滚动容器（ScrollableContainer）向下滚动 + Back 键清除圆环并放行
local scrolled_dy = 0
local weink_scroll = {
    dimen = Geom:new{ x = 0, y = 120, w = 1072, h = 1100 },
    _scroll_y = 0,
    _scrollBy = function(self, _, dy)
        scrolled_dy = scrolled_dy + dy
        self._scroll_y = self._scroll_y + dy
    end,
}
local weink_view = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    scroll = weink_scroll,
    paintTo = function() end,
    [1] = { dimen = Geom:new{ x = 40, y = 200, w = 980, h = 160 }, callback = function() end },
}
UIManager_obj._window_stack = { { widget = weink_view } }
check(UINav.handleRemoteKey(weink_view, "down", "click") == true, "Weink first Down places ring on row 1")
check(UINav.handleRemoteKey(weink_view, "down", "click") == true, "Weink second Down scrolls container downward")
check(scrolled_dy > 0, "ScrollableContainer scrolled downward cleanly")
check(UINav.handleRemoteKey(weink_view, "back", "click") == false, "Back clears ring and passes through without eating Back")
check_eq(UINav._getPointerState().target, nil, "ring cleared immediately on Back")

-- D2. v0.3.3 跨页面通用回归：
--     1) SimpleUI 6 图标模式下的历史/统计弹层（无 _sui_window_instance / 无 page_num）：仍能透采底栏 & 边缘探测翻页！
--     2) Weink 微信读书书架（self._scroll + HeroRail 横滑 + 滚出视口隐藏项裁剪 + 滚到底后才切出底栏）！
--     3) 通用父子容器壳剪枝：外层带 tap 的包裹容器绝不混为假目标干扰行带！
local sui6_page = 1
local sui6_p1_item = { id = "hist_p1", dimen = Geom:new{ x = 80, y = 240, w = 880, h = 150 }, callback = function() end }
local sui6_p2_item = { id = "hist_p2", dimen = Geom:new{ x = 80, y = 240, w = 880, h = 150 }, callback = function() end }
local sui6_modal
sui6_modal = {
    -- 刻意不设 _sui_window_instance 与 page_num，完整复现 6 图标底栏（_navpager_mode=false）的真实历史/统计窗
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    onTapOutside = function() return false end,
    onNextPage = function(self)
        if sui6_page < 2 then
            sui6_page = 2
            self[1] = sui6_p2_item
        end
        return true
    end,
    onPrevPage = function(self)
        if sui6_page > 1 then
            sui6_page = 1
            self[1] = sui6_p1_item
        end
        return true
    end,
    paintTo = function() end,
    handleEvent = function() return true end,
    [1] = sui6_p1_item,
}
UIManager_obj._window_stack = { { widget = fm_host }, { widget = sui6_modal } }
check(UINav.handleRemoteKey(sui6_modal, "down", "click") == true, "6-icon sui_window Down focuses page 1 item")
check_eq(UINav._getPointerState().target.widget, sui6_p1_item, "ring on history page 1 item")
check(UINav.handleRemoteKey(sui6_modal, "right", "click") == true, "6-icon sui_window Right probes & turns to page 2 without page_num")
check_eq(sui6_page, 2, "6-icon sui_window turned to page 2")
check_eq(UINav._getPointerState().target.widget, sui6_p2_item, "ring refocused page 2 item")
check(UINav.handleRemoteKey(sui6_modal, "down", "click") == true, "6-icon sui_window Down reaches underlying 6-icon navbar")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_2", "6-icon sui_window pierced through directly down to aligned bottom navbar_pos_2")

-- Weink 书架：self._scroll + HeroRail + 视口外隐藏卡片裁剪 + 滚到底后切底栏
local hero_scroll_x = 0
local hero_c1 = { id = "hero_1", dimen = Geom:new{ x = 60, y = 180, w = 380, h = 220 }, callback = function() end }
local hero_c2 = { id = "hero_2", dimen = Geom:new{ x = 480, y = 180, w = 380, h = 220 }, callback = function() end }
local hero_offscreen = { id = "hero_off", dimen = Geom:new{ x = 1300, y = 180, w = 380, h = 220 }, callback = function() end }
local hero_rail = {
    dimen = Geom:new{ x = 40, y = 160, w = 990, h = 260 },
    _scroll_offset_x = 0,
    _max_scroll_offset_x = 600,
    _scroll_offset_y = 0,
    _max_scroll_offset_y = 0,
    getScrolledOffset = function(self) return { x = self._scroll_offset_x, y = 0 } end,
    _scrollBy = function(self, dx, _)
        self._scroll_offset_x = math.max(0, math.min(self._max_scroll_offset_x, self._scroll_offset_x + dx))
        hero_scroll_x = self._scroll_offset_x
    end,
    [1] = hero_c1,
    [2] = hero_c2,
    [3] = hero_offscreen,
}
local wk_vis_book = { id = "wk_b1", dimen = Geom:new{ x = 60, y = 500, w = 260, h = 340 }, callback = function() end }
local wk_offscreen_book = { id = "wk_off", dimen = Geom:new{ x = 60, y = 1360, w = 260, h = 340 }, callback = function() end }
local wk_vscroll = {
    dimen = Geom:new{ x = 0, y = 120, w = 1072, h = 1100 },
    _scroll_offset_x = 0,
    _max_scroll_offset_x = 0,
    _scroll_offset_y = 0,
    _max_scroll_offset_y = 500,
    getScrolledOffset = function(self) return { x = 0, y = self._scroll_offset_y } end,
    _scrollBy = function(self, _, dy)
        self._scroll_offset_y = math.max(0, math.min(self._max_scroll_offset_y, self._scroll_offset_y + dy))
    end,
    [1] = hero_rail,
    [2] = wk_vis_book,
    [3] = wk_offscreen_book, -- 滚出 _scroll 视口下方，必须被自动裁剪！
}
local wk_bottom_tab = { id = "wk_tab_shelf", dimen = Geom:new{ x = 60, y = 1320, w = 260, h = 90 }, callback = function() end }
local wk_shell_wrapper = {
    -- 外层透明容器壳包裹多个子按钮，必须被父子剪枝剔除，绝不吸走焦点！
    dimen = Geom:new{ x = 20, y = 1300, w = 960, h = 120 },
    ges_events = { TapShell = { { ges = "tap" } } },
    [1] = wk_bottom_tab,
    [2] = { id = "wk_tab_discover", dimen = Geom:new{ x = 400, y = 1320, w = 260, h = 90 }, callback = function() end },
}
local wk_shelf_page = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 1448 },
    _scroll = wk_vscroll,
    paintTo = function() end,
    handleEvent = function() return true end,
    [1] = wk_vscroll,
    [2] = wk_shell_wrapper,
}
UIManager_obj._window_stack = { { widget = wk_shelf_page } }
local wk_targets = UINav._collectTargets(wk_shelf_page)
local has_offscreen, has_shell = false, false
for _, t in ipairs(wk_targets) do
    if t.widget == wk_offscreen_book or t.widget == hero_offscreen then has_offscreen = true end
    if t.widget == wk_shell_wrapper then has_shell = true end
end
check_eq(has_offscreen, false, "Weink _scroll & HeroRail clip out offscreen scrolled cards")
check_eq(has_shell, false, "universal parent-container pruning drops wrapper shell containing >=2 child targets")

check(UINav.handleRemoteKey(wk_shelf_page, "down", "click") == true, "Weink shelf Down focuses HeroRail card 1")
check_eq(UINav._getPointerState().target.widget, hero_c1, "ring starts on HeroRail card 1")
check(UINav.handleRemoteKey(wk_shelf_page, "right", "click") == true, "HeroRail Right moves to card 2")
check_eq(UINav._getPointerState().target.widget, hero_c2, "ring on HeroRail card 2")
check(UINav.handleRemoteKey(wk_shelf_page, "right", "click") == true, "HeroRail Right at edge scrolls HeroRail horizontally")
check(hero_scroll_x > 0, "HeroRail horizontal _scrollBy triggered cleanly")
-- 下移到滚区可见书 -> 继续按 ↓ 因 _scroll 还没滚到底，优先向下滚屏而不是直接跳到底栏；滚到底后再按 ↓ 才自然切到底栏！
check(UINav.handleRemoteKey(wk_shelf_page, "down", "click") == true, "Down moves to visible book row inside _scroll")
check_eq(UINav._getPointerState().target.widget, wk_vis_book, "ring on visible Weink shelf book")
check(UINav.handleRemoteKey(wk_shelf_page, "down", "click") == true, "Down at bottom of _scroll scrolls downward first before leaving scroll area")
check(wk_vscroll._scroll_offset_y > 0, "Weink _scroll scrolled downward via _scroll_offset_y")
wk_vscroll._scroll_offset_y = wk_vscroll._max_scroll_offset_y -- 已滚到最底
check(UINav.handleRemoteKey(wk_shelf_page, "down", "click") == true, "Down at scroll bottom now steps cleanly out onto bottom tab bar")
check_eq(UINav._getPointerState().target.widget, wk_bottom_tab, "once scrolled to bottom, Down reaches Weink bottom tab cleanly")

-- PanelDialog 界面遥控开关测试 & 布局不溢出
local ui_nav_pref_val = true
local nav_plugin = {
    getPref = function(_, k)
        if k == "ui_nav_enabled" then return ui_nav_pref_val end
        return true
    end,
    setPref = function(_, k, v)
        if k == "ui_nav_enabled" then ui_nav_pref_val = v end
    end,
}
local nav_panel = PanelDialog:new{ plugin = nav_plugin, backend = bt_pref_backend, active_tab = "devices" }
nav_panel:paintTo(mock_bb, 0, 0)
check(nav_panel._layout_metrics.content_h <= mock_screen_h, "devices tab with 3-pill footer row fits cleanly on single screen")
local nav_cells = collectTapCells(nav_panel)
check(nav_cells["pref_ui_nav"] ~= nil, "devices tab exposes pref_ui_nav toggle pill")
nav_cells["pref_ui_nav"]:onTapKRemoteCell()
check_eq(ui_nav_pref_val, false, "toggling pref_ui_nav off updates preference")
check_eq(UINav.isEnabled(), false, "toggling pref_ui_nav off disables UINav")
nav_cells = collectTapCells(nav_panel)
nav_cells["pref_ui_nav"]:onTapKRemoteCell()
check_eq(ui_nav_pref_val, true, "toggling pref_ui_nav back on enables preference")
check_eq(UINav.isEnabled(), true, "toggling pref_ui_nav back on re-enables UINav")
nav_panel:onClose()
end)()

-- 7.8 v0.4.0 纯 KOReader 框架底座零插件适配专项回归
;(function()
local UINav = require("kremote_lib/ui_nav")
UINav.setEnabled(true)
UINav.clearPointer(true)

-- E1. 微信读书横向 3 本书 + KOReader TextBoxWidget 被动 TapImage 假焦点去重
--     同时验证含 images 或 editable=true 的真可交互 TextBoxWidget 仍正常保留
local function makeWeinkBookCard(title, x, title_dx)
    local passive_title_tb = {
        id = title .. "_tb",
        text = title,
        editable = false,
        dimen = Geom:new{ x = x + (title_dx or 0), y = 550, w = 220, h = 66 },
        ges_events = { TapImage = { { ges = "tap" } } },
    }
    return {
        id = title,
        dimen = Geom:new{ x = x, y = 200, w = 240, h = 420 },
        ges_events = { TapCell = { { ges = "tap" } } },
        [1] = { passive_title_tb },
    }
end
local card_xique = makeWeinkBookCard("稀缺", 60, 12)
local card_luxun = makeWeinkBookCard("鲁迅全集", 340, -10)
local card_huozhe = makeWeinkBookCard("活着", 620, 8)
local editable_input_tb = {
    id = "search_input",
    text = "",
    editable = true,
    dimen = Geom:new{ x = 60, y = 720, w = 500, h = 80 },
    ges_events = { TapImage = { { ges = "tap" } } },
}
local image_rich_tb = {
    id = "inline_img_tb",
    text = "fig",
    images = { { src = "a.png" } },
    dimen = Geom:new{ x = 600, y = 720, w = 240, h = 80 },
    ges_events = { TapImage = { { ges = "tap" } } },
}
local weink_row_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    paintTo = function() end,
    handleEvent = function() return true end,
    [1] = { card_xique, card_luxun, card_huozhe, editable_input_tb, image_rich_tb },
}
UIManager_obj._window_stack = { { widget = weink_row_host } }
local tb_targets = UINav._collectTargets(weink_row_host)
check_eq(#tb_targets, 5, "passive TextBoxWidget.TapImage stripped; only 3 book cards + editable + rich-image TB kept")
check(UINav.handleRemoteKey(weink_row_host, "down", "click") == true, "Weink shelf first Down selects 稀缺")
check_eq(UINav._getPointerState().target.widget, card_xique, "starts directly on 稀缺 card")
check(UINav.handleRemoteKey(weink_row_host, "right", "click") == true, "Right jumps directly 稀缺 -> 鲁迅全集 (NO title double-stop)")
check_eq(UINav._getPointerState().target.widget, card_luxun, "landed directly on 鲁迅全集 card")
check(UINav.handleRemoteKey(weink_row_host, "right", "click") == true, "Right jumps directly 鲁迅全集 -> 活着")
check_eq(UINav._getPointerState().target.widget, card_huozhe, "landed directly on 活着 card")
check(UINav.handleRemoteKey(weink_row_host, "down", "click") == true, "Down reaches interactive TextBoxWidget row")
local interactive_tb_w = UINav._getPointerState().target.widget
check(interactive_tb_w == editable_input_tb or interactive_tb_w == image_rich_tb, "editable & image-bearing TextBoxWidgets remain selectable")

-- E2. 带状态栏高顶栏 (y1 = 185 > sh * 0.095) + 书架翻页新封面初始 (0,0) + paintTo 同帧定焦回归
local orig_sched = UIManager_obj.scheduleIn
local pending_fallback_timers = {}
UIManager_obj.scheduleIn = function(_, delay, fn)
    table.insert(pending_fallback_timers, { delay = delay, fn = fn })
end
local sb_top_back   = { id = "sb_back",   dimen = Geom:new{ x = 24,  y = 110, w = 72, h = 75 }, callback = function() end }
local sb_top_search = { id = "sb_search", dimen = Geom:new{ x = 220, y = 110, w = 72, h = 75 }, callback = function() end }
local sb_p1_b1 = { id = "p1_b1", dimen = Geom:new{ x = 30,  y = 210, w = 270, h = 400 }, callback = function() end }
local sb_p1_b2 = { id = "p1_b2", dimen = Geom:new{ x = 340, y = 210, w = 270, h = 400 }, callback = function() end }
-- 新页封面在 paintTo 之前严格模拟真实 KOReader MosaicMenuItem：初始 x = 0, y = 0！
local sb_p2_b1 = { id = "p2_b1", dimen = Geom:new{ x = 0, y = 0, w = 270, h = 400 }, callback = function() end }
local sb_p2_b2 = { id = "p2_b2", dimen = Geom:new{ x = 0, y = 0, w = 270, h = 400 }, callback = function() end }
local sb_page_circles = {}
local sb_bb = {
    paintCircle = function(_, cx, cy, r, c, w)
        table.insert(sb_page_circles, { cx = cx, cy = cy, r = r })
    end,
}
local sb_shelf_host
sb_shelf_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    page = 1,
    page_num = 2,
    onNextPage = function(self)
        self.page = 2
        self[1] = { sb_top_back, sb_top_search, sb_p2_b1, sb_p2_b2 }
        return true
    end,
    onPrevPage = function(self)
        self.page = 1
        self[1] = { sb_top_back, sb_top_search, sb_p1_b1, sb_p1_b2 }
        return true
    end,
    paintTo = function(self)
        -- 模拟 KOReader InputContainer:paintTo 在真正重绘时才写入新页封面屏幕坐标！
        if self.page == 2 then
            sb_p2_b1.dimen.x = 30;  sb_p2_b1.dimen.y = 210
            sb_p2_b2.dimen.x = 340; sb_p2_b2.dimen.y = 210
        end
    end,
    handleEvent = function() return true end,
    [1] = { sb_top_back, sb_top_search, sb_p1_b1, sb_p1_b2 },
}
UIManager_obj._window_stack = { { widget = sb_shelf_host } }
check(UINav.handleRemoteKey(sb_shelf_host, "down", "click") == true, "tall-status-bar shelf first Down skips y1=185 top bar")
check_eq(UINav._getPointerState().target.widget, sb_p1_b1, "lands on page 1 book 1 even when top bar y1=185 > sh*0.095")
check(UINav.handleRemoteKey(sb_shelf_host, "right", "click") == true, "moves to page 1 book 2")
check_eq(UINav._getPointerState().target.widget, sb_p1_b2, "on page 1 book 2")
check(UINav.handleRemoteKey(sb_shelf_host, "right", "click") == true, "Right turns to page 2 and schedules post-paint refocus")
check_eq(sb_shelf_host.page, 2, "shelf turned to page 2")
check(UINav._getPointerState().pending_refocus ~= nil, "pending_refocus armed waiting for paintTo real coords")
-- 模拟主循环下一帧 UIManager:_repaint() 调用 paintTo：必须同帧定焦到第 2 页第 1 本书并直接绘圆环！
sb_shelf_host:paintTo(sb_bb, 0, 0)
check_eq(UINav._getPointerState().pending_refocus, nil, "pending_refocus consumed inside paintTo")
check_eq(UINav._getPointerState().target.widget, sb_p2_b1, "post-paint refocused page 2 book 1 (NEVER jumped up to top bar)")
check_eq(#sb_page_circles, 2, "ring painted in the exact same frame as page 2 repaint")
check_eq(sb_page_circles[2].cx, 165, "same-frame ring X centered on page 2 book 1")
check_eq(sb_page_circles[2].cy, 410, "same-frame ring Y centered on page 2 book 1")
-- 确认之前挂的 0.18s 兜底定时器执行时已失效（幂等无副作用）
for _, tm in ipairs(pending_fallback_timers) do
    if tm.delay < 1 then tm.fn() end
end
check_eq(UINav._getPointerState().target.widget, sb_p2_b1, "stale fallback timer is a clean no-op")
UIManager_obj.scheduleIn = orig_sched

-- E3. 列表视图（ListView）带顶部紧凑工具栏：首次落焦跳过顶栏直达第 1 条书目
local lv_top_back = { id = "lv_back", dimen = Geom:new{ x = 20, y = 30, w = 70, h = 76 }, callback = function() end }
local lv_top_menu = { id = "lv_menu", dimen = Geom:new{ x = 1160, y = 30, w = 70, h = 76 }, callback = function() end }
local lv_row1 = { id = "lv_book1", dimen = Geom:new{ x = 24, y = 140, w = 1220, h = 104 }, callback = function() end }
local lv_row2 = { id = "lv_book2", dimen = Geom:new{ x = 24, y = 260, w = 1220, h = 104 }, callback = function() end }
local lv_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    paintTo = function() end,
    handleEvent = function() return true end,
    [1] = { lv_top_back, lv_top_menu, lv_row1, lv_row2 },
}
UIManager_obj._window_stack = { { widget = lv_host } }
check(UINav.handleRemoteKey(lv_host, "down", "click") == true, "ListView first Down skips compact top toolbar")
check_eq(UINav._getPointerState().target.widget, lv_row1, "ListView lands directly on wide book row 1")

-- E4. 纯框架零适配未知插件：无 page_num、无 onNextPage，仅响应原生 Gesture("swipe")
local unk_p1 = { id = "unk_p1", dimen = Geom:new{ x = 100, y = 300, w = 320, h = 360 }, callback = function() end }
local unk_p2 = { id = "unk_p2", dimen = Geom:new{ x = 100, y = 300, w = 320, h = 360 }, callback = function() end }
local unk_swipes = {}
local unk_plugin_host
unk_plugin_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    paintTo = function() end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "swipe" then
            local dir = ev.args[1].direction
            table.insert(unk_swipes, dir)
            if dir == "west" then
                self[1] = { unk_p2 }
                return true
            end
        end
        return false
    end,
    [1] = { unk_p1 },
}
UIManager_obj._window_stack = { { widget = unk_plugin_host } }
check(UINav.handleRemoteKey(unk_plugin_host, "down", "click") == true, "unknown plugin Down selects item 1")
check_eq(UINav._getPointerState().target.widget, unk_p1, "ring on unknown plugin page 1")
check(UINav.handleRemoteKey(unk_plugin_host, "right", "click") == true, "unknown plugin Right at edge triggers native west swipe")
check_eq(table.concat(unk_swipes, ","), "west", "unknown plugin received standard KOReader west swipe")
check_eq(UINav._getPointerState().target.widget, unk_p2, "ring automatically refocused unknown plugin page 2")

-- E5. 模态确认框（modal=true / TapClose / 居中不透明浮窗）绝不穿透到底层导航栏
local underlay_bar_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    _ordered_touch_zones = {
        {
            def = { id = "underlay_nav_1" },
            gs_range = { ges = "tap", range = Geom:new{ x = 80, y = 1560, w = 180, h = 110 } },
            handler = function() return true end,
        },
    },
    paintTo = function() end,
}
local modal_confirm_btn = { id = "confirm_ok", dimen = Geom:new{ x = 440, y = 820, w = 220, h = 88 }, callback = function() end }
local modal_confirm_box = {
    modal = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    ges_events = { TapClose = { { ges = "tap" } } },
    paintTo = function() end,
    [1] = { modal_confirm_btn },
}
UIManager_obj._window_stack = { { widget = underlay_bar_host }, { widget = modal_confirm_box } }
local modal_targets = UINav._collectTargets(modal_confirm_box)
check_eq(#modal_targets, 1, "modal dialog never pierces through to underlay bottom navbar")
check_eq(modal_targets[1].widget, modal_confirm_btn, "only modal dialog button collected")

local centered_popup_btn = { id = "popup_ok", dimen = Geom:new{ x = 440, y = 820, w = 220, h = 88 }, callback = function() end }
local centered_popup = {
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    paintTo = function() end,
    [1] = {
        background = 0,
        dimen = Geom:new{ x = 220, y = 520, w = 830, h = 480 },
        [1] = centered_popup_btn,
    },
}
UIManager_obj._window_stack = { { widget = underlay_bar_host }, { widget = centered_popup } }
local popup_targets = UINav._collectTargets(centered_popup)
check_eq(#popup_targets, 1, "centered opaque popup never pierces through to underlay bottom navbar")
check_eq(popup_targets[1].widget, centered_popup_btn, "only centered popup button collected")

UINav.clearPointer(true)
end)()

-- 7.9 v0.4.1 智能层级导航与逐级返回全链路回归（底部 6 图标主栏 + 顶部 4 胶囊主栏 + 多层 Back 防双杀）
;(function()
local UINav = require("kremote_lib/ui_nav")
UINav.setEnabled(true)
UINav.clearPointer(true)

local srv_cb = tcp_servers[#tcp_servers].receiveCallback
local mock_c = { send = function() end, close = function() end }
local function sendHTTPBack()
    srv_cb("GET /koreader/event/Back?key=back%3Aclick HTTP/1.0\r\nHost: 127.0.0.1:8766\r\n\r\n", mock_c)
end

-- Regressions from touch-only Kindle layouts. Drive the normal remote entry points.
do
    local function rect(x,y,w,h) return Geom:new{x=x,y=y,w=w,h=h} end
    local row = HorizontalGroup:new{}
    for i, d in ipairs({rect(48,945,320,120), rect(390,945,430,120), rect(842,945,360,120)}) do
        row[i] = {dimen=rect(0,0,d.w,d.h), FrameContainer:new{dimen=d}}
    end
    local grid = {dimen=rect(48,945,1154,120), ges_events={TapStatCard={{ges="tap"}}},
        onTapStatCard=function() end, [1]=row}
    local tap_x
    local home = {name="homescreen", covers_fullscreen=true, [1]=grid,
        handleEvent=function(_,ev)
            if ev.name=="Gesture" then tap_x=ev.args[1].pos.x; return true end
        end,
        onClose=function(self) UIManager_obj:close(self) end}
    local fm_back=0
    local library={handleEvent=function() fm_back=fm_back+1; return true end}
    UIManager_obj._window_stack={{widget=library},{widget=home}}
    local cells=UINav._collectTargets(home)
    check_eq(#cells,3,"shared stat hit tester yields three separate cards")
    local logger = require("logger")
    local previous_info, info_calls = logger.info, 0
    logger.info = function() info_calls = info_calls + 1 end
    UINav.handleRemoteKey(home,"down","click")
    for i=2,3 do
        UINav.handleRemoteKey(home,"right","click")
        check_eq(UINav._getPointerState().target.widget,row[i],"Right advances one painted stat card")
    end
    UINav.handleRemoteKey(home,"ok","click")
    logger.info = previous_info
    check_eq(info_calls, 0, "ordinary home navigation does not write per-key info logs")
    check_eq(tap_x,1022,"OK sends a gesture inside the third unequal-width card")
    -- Add a bottom navbar after the tap, leaving Home with no previous pointer.
    home._ordered_touch_zones={}
    for i=1,6 do
        home._ordered_touch_zones[i]={def={id="navbar_pos_"..i}, handler=function() end,
            gs_range={ges="tap",range=rect((i-1)*212,1590,212,105)}}
    end
    sendHTTPBack()
    check_eq(#UIManager_obj._window_stack,1,"first Home Back exposes library even with bottom navbar")
    check_eq(fm_back,0,"same Back cannot propagate to the exposed library")
    check(dirty_calls[#dirty_calls].w=="all" and dirty_calls[#dirty_calls].m=="ui" and not dirty_calls[#dirty_calls].r,
        "retiring fullscreen Home requests a whole-screen repaint of live windows")

    local page,calls=1,0
    local area={dimen=rect(154,420,970,1000),ges_events={SwipePage={{ges="swipe"}}}}
    function area:onSwipePage(_,ges)
        calls=calls+1
        local dest=page+(ges.direction=="west" and 1 or -1)
        if dest<1 or dest>7 then return false end
        page=dest
        return true
    end
    local dots={dimen=rect(154,1450,970,80),ges_events={TapDot={{ges="tap"}},SwipeDot={{ges="swipe"}}}}
    local sheet={ges_events={TapOutside={{ges="tap"}}},area,dots}
    UIManager_obj._window_stack={{widget=library},{widget=sheet}}
    for i=2,7 do UINav.handleRemoteKey(sheet,"right","click"); check_eq(page,i,"one Right advances one page") end
    UINav.handleRemoteKey(sheet,"right","click")
    check_eq(page,7,"last page holds")
    for i=6,1,-1 do UINav.handleRemoteKey(sheet,"left","click"); check_eq(page,i,"one Left retreats one page") end
    UINav.handleRemoteKey(sheet,"left","click")
    check_eq(calls,14,"one native page gesture per press, including both boundaries")

    local saved_windows = package.loaded["engines/sui_window"]
    for _, name in ipairs({"sui_win_streak_manager", "sui_win_reading_insights"}) do
        local dismissed = 0
        local win = {_wrapper=sheet, _name=name, dismiss=function()
            dismissed=dismissed+1
            UIManager_obj:close(sheet)
        end}
        package.loaded["engines/sui_window"] = {_open_instances={win}}
        UIManager_obj._window_stack={{widget=home},{widget=sheet}}
        for _, target in ipairs(UINav._collectTargets(sheet)) do
            check(not target.from_underlay, "stat detail never borrows Home tab targets")
        end
        sendHTTPBack()
        check_eq(dismissed,1,"first Back dismisses stat detail sheet")
        check_eq(UIManager_obj._window_stack[1].widget,home,"Home remains under dismissed detail")
        check_eq(#UIManager_obj._window_stack,1,"only the detail window closed")
    end
    package.loaded["engines/sui_window"] = saved_windows

    -- Profile's Back closes itself even when embedded. KOReader sends CloseWidget
    -- before checking stack membership, so routing Back to the child frees live text.
    local saved_home = package.loaded["weink.ui.home"]
    local home_class = InputContainer:extend{}
    local child_back, host_closes = 0, 0
    local embedded = {onBack=function() child_back=child_back+1; return true end}
    local weink = home_class:new{[1]=embedded, covers_fullscreen=true,
        handleEvent=function(_,ev) if ev.name=="Back" then return embedded:onBack() end end,
        onClose=function(self) host_closes=host_closes+1; UIManager_obj:close(self) end}
    package.loaded["weink.ui.home"] = home_class
    UIManager_obj._window_stack={{widget=home},{widget=weink}}
    sendHTTPBack()
    check_eq(child_back,0,"embedded profile cannot consume the host exit")
    check_eq(host_closes,1,"remote Back invokes Weink Home's own exit once")
    check_eq(#UIManager_obj._window_stack,1,"Weink host removed before repaint")
    check_eq(UIManager_obj._window_stack[1].widget,home,"underlying home stays open")
    package.loaded["weink.ui.home"] = saved_home

    local scroll={dimen=rect(40,200,1000,700),_scroll_offset_y=0,_max_scroll_offset_y=1900,
        [1]={dimen=rect(50,210,900,450),callback=function() end},
        [2]={dimen=rect(50,875,900,190),callback=function() end}}
    local native_calls=0
    function scroll:onScrollPageDown()
        native_calls=native_calls+1
        if native_calls==1 then self._scroll_offset_y=650 end
        return true
    end
    function scroll:_scrollBy(_,dy,snap)
        if not snap then self._scroll_offset_y=self._scroll_offset_y+dy end
    end
    local host={covers_fullscreen=true,scroll}
    UIManager_obj._window_stack={{widget=host}}
    local rows=UINav._groupIntoRows(UINav._collectTargets(host))
    check_eq(rows[2].items[1].dimen.h,25,"viewport clips final visible Weink card")
    check_eq(rows[2].is_pager_bar,false,"clipped scroll content cannot be a fixed footer")
    for i=1,3 do UINav.handleRemoteKey(host,"down","click") end
    check_eq(scroll._scroll_offset_y,650,"Down at last visible row uses native vertical paging")
    UINav.handleRemoteKey(host,"down","click")
    check_eq(native_calls,2,"next press tries native pager once")
    check(scroll._scroll_offset_y>650,"fallback advances when the native grid reports handled but stalls")
    UINav.clearPointer(true)
end

-- F1. KOReader 首页 / 书库（底部 6 图标均布一级主导航栏）：
--     首次唤醒默认落底栏 -> ↓ 一键直达正文第 1 本书 -> 翻页稳落第 2 页第 1 本书 -> 正文按 Back 退回底栏 -> 底栏再按 Back 收起圆环
local kor_top_back   = { id = "k_back",   dimen = Geom:new{ x = 20,  y = 40, w = 70, h = 76 }, callback = function() end }
local kor_top_search = { id = "k_search", dimen = Geom:new{ x = 220, y = 40, w = 70, h = 76 }, callback = function() end }
local kor_top_more   = { id = "k_more",   dimen = Geom:new{ x = 1170, y = 40, w = 70, h = 76 }, callback = function() end }
local kor_p1_b1 = { id = "k_p1_b1", dimen = Geom:new{ x = 30,  y = 180, w = 270, h = 390 }, callback = function() end }
local kor_p1_b2 = { id = "k_p1_b2", dimen = Geom:new{ x = 340, y = 180, w = 270, h = 390 }, callback = function() end }
local kor_p2_b1 = { id = "k_p2_b1", dimen = Geom:new{ x = 30,  y = 180, w = 270, h = 390 }, callback = function() end }
local kor_nav_zones = {}
local kor_nav_clicked = {}
for idx = 1, 6 do
    local x0 = (idx - 1) * 212
    kor_nav_zones[idx] = {
        def = { id = "kor_tab_" .. idx },
        gs_range = { ges = "tap", range = Geom:new{ x = x0, y = 1586, w = 212, h = 110 } },
        handler = function()
            table.insert(kor_nav_clicked, idx)
            return true
        end,
    }
end
local kor_home
kor_home = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    page = 1,
    page_num = 2,
    onNextPage = function(self)
        self.page = 2
        self[1] = { kor_top_back, kor_top_search, kor_top_more, kor_p2_b1 }
        return true
    end,
    onPrevPage = function(self)
        self.page = 1
        self[1] = { kor_top_back, kor_top_search, kor_top_more, kor_p1_b1, kor_p1_b2 }
        return true
    end,
    _ordered_touch_zones = kor_nav_zones,
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { kor_top_back, kor_top_search, kor_top_more, kor_p1_b1, kor_p1_b2 },
}
package.loaded["apps/filemanager/filemanager"] = { instance = kor_home }
UIManager_obj._window_stack = { { widget = kor_home } }

check(UINav.handleRemoteKey(kor_home, "right", "click") == true, "KOReader home first wake lands on bottom primary nav bar")
check_eq(UINav._getPointerState().target.tz_id, "kor_tab_1", "default initial focus lands cleanly on bottom menu tab 1")
check(UINav.handleRemoteKey(kor_home, "right", "click") == true, "Right moves along bottom primary nav bar")
check_eq(UINav._getPointerState().target.tz_id, "kor_tab_2", "moved to bottom menu tab 2")
check(UINav.handleRemoteKey(kor_home, "down", "click") == true, "Down from bottom primary nav jumps straight to content item 1")
check_eq(UINav._getPointerState().target.widget, kor_p1_b1, "landed directly on page 1 book 1")
check(UINav.handleRemoteKey(kor_home, "right", "click") == true, "Right moves to page 1 book 2")
check_eq(UINav._getPointerState().target.widget, kor_p1_b2, "on page 1 book 2")
check(UINav.handleRemoteKey(kor_home, "right", "click") == true, "Right at edge flips to page 2")
check_eq(kor_home.page, 2, "shelf turned to page 2")
check_eq(UINav._getPointerState().target.widget, kor_p2_b1, "paging keeps ring on page 2 book 1 (NEVER jumps back to bottom nav or top bar)")
-- 正文区按 Back -> 退回底部一级主导航栏；在底栏再按 Back -> 收起圆环（不退出 KOReader）
sendHTTPBack()
check(UINav._getPointerState().target ~= nil and UINav._getPointerState().target.tz_id == "kor_tab_1",
    "Back from shelf content returns focus cleanly to bottom primary nav bar")
sendHTTPBack()
check_eq(UINav._getPointerState().target, nil, "second Back on FileManager bottom nav dismisses ring cleanly")
check_eq(#UIManager_obj._window_stack, 1, "KOReader main host remains open")

-- F2. Weink 顶部 4 胶囊一级主菜单（书架/书城/文章/我的）+ 排行榜双层栈 + 书籍详情：5 步逐级 Back 绝不误退出！
local function makeWeinkPills(active_idx, unlaid_out)
    local labels = { "书架", "书城", "文章", "我的" }
    local pills = {}
    for i = 1, 4 do
        pills[i] = {
            id = "wk_pill_" .. i,
            text = labels[i],
            dimen = Geom:new{ x = unlaid_out and 0 or (820 + (i - 1) * 100), y = unlaid_out and 0 or 26, w = 100, h = 52 },
            ges_events = { TapPill = { { ges = "tap" } } },
            [1] = { bordersize = (i == active_idx) and 2 or 0 },
        }
    end
    return pills
end
local wk_shelf_book = { id = "wk_shelf_b1", dimen = Geom:new{ x = 40, y = 200, w = 260, h = 380 }, callback = function() end }
local wk_store_rank_btn = { id = "wk_store_rank", dimen = Geom:new{ x = 40, y = 200, w = 360, h = 140 }, callback = function() end }
local wk_home_closed = 0
local wk_pills = makeWeinkPills(1, false)
local weink_home
weink_home = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    active = 1,
    switch = function(self, idx)
        self.active = idx
        -- 模拟真实 Home:switch() 重建新页面：新胶囊在 paintTo 前坐标是 (0,0)！
        wk_pills = makeWeinkPills(idx, true)
        local body = (idx == 2) and wk_store_rank_btn or wk_shelf_book
        self[1] = { wk_pills[1], wk_pills[2], wk_pills[3], wk_pills[4], body }
        return true
    end,
    paintTo = function(self)
        for i = 1, 4 do
            wk_pills[i].dimen.x = 820 + (i - 1) * 100
            wk_pills[i].dimen.y = 26
        end
    end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "tap" then
            local p = ev.args[1].pos
            for i = 1, 4 do
                local d = wk_pills[i].dimen
                if p.x >= d.x and p.x <= d.x + d.w and p.y >= d.y and p.y <= d.y + d.h then
                    self:switch(i)
                    return true
                end
            end
        end
        return false
    end,
    onClose = function(self)
        wk_home_closed = wk_home_closed + 1
        UIManager_obj:close(self)
        return true
    end,
    [1] = { wk_pills[1], wk_pills[2], wk_pills[3], wk_pills[4], wk_shelf_book },
}

local orig_sched_f2 = UIManager_obj.scheduleIn
UIManager_obj.scheduleIn = function() end -- 模拟真机异步，强制由 paintTo 同帧定焦

UIManager_obj._window_stack = { { widget = kor_home }, { widget = weink_home } }
-- v0.4.3 即时直切分页 Tab：进 Weink（默认书架 active=1）直接按 → 一步秒切 [书城]，无需移光标再按 OK！
check(UINav.handleRemoteKey(weink_home, "right", "click") == true, "Weink fresh Right switches straight from [书架] to [书城] without pressing OK")
check_eq(weink_home.active, 2, "Weink switched instantly to tab 2 (书城)")
weink_home:paintTo(mock_bb, 0, 0)
check_eq(UINav._getPointerState().target.widget, wk_pills[2], "after instant tab switch repaint, ring stays on new active [书城] pill")
-- 连续按 → 再秒切 [文章]，按 ← 秒回 [书城]，完全同原生顶栏丝滑手感！
check(UINav.handleRemoteKey(weink_home, "right", "click") == true, "second Right switches straight to [文章]")
check_eq(weink_home.active, 3, "Weink switched instantly to tab 3 (文章)")
weink_home:paintTo(mock_bb, 0, 0)
check(UINav.handleRemoteKey(weink_home, "left", "click") == true, "Left switches straight back to [书城]")
check_eq(weink_home.active, 2, "Weink switched instantly back to tab 2 (书城)")
weink_home:paintTo(mock_bb, 0, 0)
check_eq(UINav._getPointerState().target.widget, wk_pills[2], "ring landed cleanly back on [书城] pill")
-- 按 ↓（或 OK）进入书城正文
check(UINav.handleRemoteKey(weink_home, "down", "click") == true, "Down from [书城] enters store content")
check_eq(UINav._getPointerState().target.widget, wk_store_rank_btn, "ring entered store content row")

-- 压入第 3 层排行榜（双层内部栈，有 onBack，无 onClose）与第 4 层书籍详情（无 onBack，有 onClose）
local catalog_item = { id = "cat_item", dimen = Geom:new{ x = 40, y = 200, w = 960, h = 150 }, callback = function() end }
local catalog_win
catalog_win = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    stack = { { title = "全部排行榜" }, { title = "飙升榜" } },
    key_events = { Back = { { "Back" }, { "Esc" } } },
    onBack = function(self)
        if #self.stack <= 1 then
            UIManager_obj:close(self)
        else
            table.remove(self.stack)
        end
        return true
    end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Back" then
            return self:onBack()
        end
        return false
    end,
    paintTo = function() end,
    [1] = { catalog_item },
}
local detail_closed = 0
local book_detail_win = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    onClose = function(self)
        detail_closed = detail_closed + 1
        UIManager_obj:close(self)
        return true
    end,
    handleEvent = function() return false end,
    paintTo = function() end,
    [1] = { { id = "detail_read", dimen = Geom:new{ x = 100, y = 900, w = 300, h = 90 }, callback = function() end } },
}
UIManager_obj._window_stack = {
    { widget = kor_home },
    { widget = weink_home },
    { widget = catalog_win },
    { widget = book_detail_win },
}
UIManager_obj.scheduleIn = orig_sched_f2

-- Back #1：关闭书籍详情，精准回到排行榜第 2 层（飙升榜），绝不连杀排行榜！
sendHTTPBack()
check_eq(detail_closed, 1, "Back #1 closed BookDetailView")
check_eq(#UIManager_obj._window_stack, 3, "window stack dropped strictly by 1 to Catalog")
check_eq(#catalog_win.stack, 2, "Catalog inner stack untouched by BookDetail Back")

-- Back #2：排行榜弹出飙升榜回到全部排行榜，绝不误关整个排行榜窗口！
sendHTTPBack()
check_eq(#UIManager_obj._window_stack, 3, "Back #2 kept Catalog open after popping sub-frame")
check_eq(#catalog_win.stack, 1, "Catalog popped inner stack 2 -> 1 cleanly")

-- Back #3：关闭排行榜，精准回到 Weink Home（书城），绝不再补刀 Close 把整个 Weink 退出回 KOReader！
sendHTTPBack()
check_eq(#UIManager_obj._window_stack, 2, "Back #3 closed Catalog ONLY and returned to Weink Home (NEVER kicked out to KOReader!)")
check_eq(wk_home_closed, 0, "Weink Home was NOT falsely closed by Back #3")

-- Back #4：已在书城顶层（无上一页）按 Back -> 焦点退回顶部 [书城] 一级导航栏，仍不退出 Weink！
sendHTTPBack()
check_eq(#UIManager_obj._window_stack, 2, "Back #4 kept Weink open and moved focus to primary nav bar")
check_eq(wk_home_closed, 0, "Weink still alive for tab switching")
check_eq(UINav._getPointerState().target.widget, wk_pills[2], "Back #4 landed focus cleanly on active [书城] primary nav pill")

-- Back #5：焦点已在一级导航栏再按 Back -> 这才干净退出 Weink 回到 KOReader 主页！
sendHTTPBack()
check_eq(wk_home_closed, 1, "Back #5 from primary nav cleanly closed Weink Home")
check_eq(#UIManager_obj._window_stack, 1, "returned cleanly to KOReader main host")

-- F3. v0.4.2 KOReader 原生 TouchMenu 严格两层导航回归：
--     1) 刚呼出菜单还没按 ↓ 时，即便当前 Tab 有 3 页子菜单，连按 → 也 100% 依次切换顶栏一级菜单（快捷->书架->设置->搜索）
--        且调用 bar.icon_widgets[k].callback() 同步顶部视觉边框，焦点始终稳留在 y=1 绝不被拽进子菜单！
--     2) 按 ↓ 进入子菜单后，→/← 严格只翻子菜单页，绝不越层乱切顶栏；
--     3) Back 逐级返回：深层子菜单 -> 一级子菜单 -> 顶栏一级菜单 -> 关闭菜单。
local tm4_bar_clicks = {}
local tm4_page_turns = 0
local tm4_closed = 0
local tm4_top_flags = {}
local tm4_sub_flags = {}
local tm4
local tm4_wrap
local tm4_icons = {}
for k = 1, 4 do
    tm4_icons[k] = {
        id = "tm4_icon_" .. k,
        image = { invert = (k == 1) }, -- 刻意模拟旧状态遗留黑块，验证启动切 Tab 时立刻洗白！
        onFocus = function(self) self.image.invert = true; return true end,
        onUnfocus = function(self) self.image.invert = false; return true end,
        callback = function()
            table.insert(tm4_bar_clicks, k)
            tm4:switchMenuTab(k)
        end,
    }
end
local tm4_sub_unfocused = 0
local tm4_sub_item = {
    id = "sub_entry",
    onUnfocus = function() tm4_sub_unfocused = tm4_sub_unfocused + 1; return true end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Unfocus" then return self:onUnfocus() end
        return false
    end,
    onTapSelect = function()
        table.insert(tm4.item_table_stack, { id = "parent_menu" })
        tm4.page = 1
        tm4.page_num = 1
        tm4.layout = { tm4_icons, { [tm4.cur_tab] = { id = "deep_item" } } }
        return true
    end,
}
tm4 = {
    dimen = Geom:new{x=0,y=0,w=mock_screen_w,h=550},
    cur_tab = 1,
    page = 1,
    page_num = 3, -- 刻意给第 1 个 Tab 设 3 页子菜单，验证未按 ↓ 时按 → 绝不误翻页！
    selected = { x = 1, y = 1 },
    tab_item_table = { { icon = "quick" }, { icon = "shelf" }, { icon = "settings" }, { icon = "search" } },
    item_table_stack = {},
    bar = { icon_widgets = tm4_icons, dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = 96 } },
    layout = {
        tm4_icons,
        { [1] = tm4_sub_item },
        { [1] = { id = "row2_item" } },
    },
    moveFocusTo = function(self, x, y, flags)
        self.selected = { x = x, y = y }
        if y == 1 then
            table.insert(tm4_top_flags, flags or 0)
            if flags == 4 and tm4_icons[x] and tm4_icons[x].onFocus then
                tm4_icons[x]:onFocus() -- 真实还原 KOReader FORCED_FOCUS 把顶栏图标反黑成实心黑块！
            end
        else
            table.insert(tm4_sub_flags, flags or 0)
        end
        return true
    end,
    switchMenuTab = function(self, k)
        self.cur_tab = k
        self.page = 1
        self.page_num = (k == 3) and 2 or 3
        self.item_table_stack = {}
        self.layout = {
            tm4_icons,
            { [k] = tm4_sub_item },
            { [k] = { id = "tab" .. k .. "_row2" } },
        }
        -- 模拟 KOReader updateItems 重置焦点为 NOT_FOCUS 在 (cur_tab, 1)
        self.selected = { x = k, y = 1 }
    end,
    onNextPage = function(self)
        tm4_page_turns = tm4_page_turns + 1
        self.page = math.min(self.page_num, self.page + 1)
    end,
    onPrevPage = function(self)
        tm4_page_turns = tm4_page_turns - 1
        self.page = math.max(1, self.page - 1)
    end,
    backToUpperMenu = function(self)
        if #self.item_table_stack > 0 then
            table.remove(self.item_table_stack)
            self.page = 1
            self.page_num = 2
            self.layout = {
                tm4_icons,
                { [self.cur_tab] = tm4_sub_item },
            }
        end
    end,
    closeMenu = function(self)
        tm4_closed = tm4_closed + 1
        UIManager_obj:close(tm4_wrap)
    end,
}
tm4_wrap = { tm4, paintTo = function() end }
UIManager_obj._window_stack = { { widget = kor_home }, { widget = tm4_wrap } }
-- 未按 ↓ 直接连按 3 次 →：必须依次经过 Tab 2(书架) -> Tab 3(设置) -> Tab 4(搜索)，0 次误翻子菜单页！
local preview_paints = 0
local saved_repaint = UIManager_obj.forceRePaint
UIManager_obj.forceRePaint = function()
    local last = dirty_calls[#dirty_calls]
    check(last.w == tm4_wrap and last.r.h >= tm4.dimen.h, "tab preview repaints the entire live menu")
    preview_paints = preview_paints + 1
end
check(UINav.handleRemoteKey(tm4_wrap, "right", "click") == true, "fresh TouchMenu Right #1 switches to tab 2")
check_eq(tm4.cur_tab, 2, "tab moved 1 -> 2 even when tab 1 has 3 subpages")
check_eq(tm4.selected.y, 1, "focus stayed strictly on top tab bar y=1")
check(UINav.handleRemoteKey(tm4_wrap, "right", "click") == true, "TouchMenu Right #2 switches to tab 3")
check_eq(tm4.cur_tab, 3, "tab moved 2 -> 3")
check_eq(tm4.selected.y, 1, "focus stayed strictly on top tab bar y=1")
check(UINav.handleRemoteKey(tm4_wrap, "right", "click") == true, "TouchMenu Right #3 switches to tab 4")
check_eq(tm4.cur_tab, 4, "tab moved 3 -> 4")
check_eq(tm4.selected.y, 1, "focus stayed strictly on top tab bar y=1")
check_eq(tm4_page_turns, 0, "top-bar Right NEVER hijacked by submenu pagination")
UIManager_obj.forceRePaint = saved_repaint
check_eq(preview_paints,3,"all three previews painted before Down or OK")
check_eq(table.concat(tm4_bar_clicks, ","), "2,3,4", "bar.icon_widgets[k].callback fired each time to sync visual tab highlight")
-- v0.4.3 核心防黑块断言：遍历全部 4 个顶栏图标，绝无任何一个被反黑（invert 必须全为 false），且顶栏绝不传 FORCED_FOCUS(4)！
for k = 1, 4 do
    check_eq(tm4_icons[k].image.invert, false, "TouchMenu top icon " .. k .. " NEVER stuck inverted black")
end
for _, fl in ipairs(tm4_top_flags) do
    check(fl ~= 4, "TouchMenu top icon bar NEVER invokes FORCED_FOCUS invert")
end
-- 按 ← 回到 Tab 3(设置，2 页子菜单)，按 OK 或 ↓ 进入子菜单第 1 项
check(UINav.handleRemoteKey(tm4_wrap, "left", "click") == true, "Left on top bar moves 4 -> 3")
check_eq(tm4.cur_tab, 3, "back on tab 3")
check(UINav.handleRemoteKey(tm4_wrap, "ok", "click") == true, "OK on focused top tab enters submenu row 2")
check_eq(tm4.selected.y, 2, "entered submenu row 2")
check_eq(tm4_sub_flags[#tm4_sub_flags], 4, "submenu item still uses clean native FORCED_FOCUS underline")
-- 子菜单内按 →：翻到设置第 2 页；再按 →（已在末页）：稳停在设置第 2 页，绝不越层跳去 Tab 4！
check(UINav.handleRemoteKey(tm4_wrap, "right", "click") == true, "Right inside multi-page submenu turns to page 2")
check_eq(tm4.page, 2, "submenu turned to page 2")
check_eq(tm4.cur_tab, 3, "still on tab 3")
check(UINav.handleRemoteKey(tm4_wrap, "right", "click") == true, "Right at last submenu page does NOT jump tab")
check_eq(tm4.cur_tab, 3, "remained cleanly on tab 3")
-- 进入更深一层子菜单 -> 连按 3 次 Back 逐级返回：深层 -> 一级子菜单 -> 顶栏 -> 关闭
check(UINav.handleRemoteKey(tm4_wrap, "ok", "click") == true, "OK enters deep submenu")
check_eq(#tm4.item_table_stack, 1, "entered deep submenu stack depth 1")
sendHTTPBack()
check_eq(#tm4.item_table_stack, 0, "Back #1 popped deep submenu back to level-1 submenu")
check_eq(tm4.selected.y, 2, "Back #1 refocused level-1 submenu item")
check_eq(tm4_closed, 0, "Back #1 did NOT close TouchMenu")
sendHTTPBack()
check_eq(tm4.selected.y, 1, "Back #2 from level-1 submenu returned focus to top tab bar")
check(tm4_sub_unfocused >= 1, "Back #2 cleanly sent Unfocus to erase submenu underline")
for k = 1, 4 do
    check_eq(tm4_icons[k].image.invert, false, "returning to top tab bar NEVER leaves black inverted icon " .. k)
end
check_eq(tm4_closed, 0, "Back #2 did NOT close TouchMenu yet")
sendHTTPBack()
check_eq(tm4_closed, 1, "Back #3 from top tab bar cleanly closed TouchMenu")
check_eq(#UIManager_obj._window_stack, 1, "TouchMenu closed cleanly back to KOReader host")

-- F4. 带一级主导航栏的页面（如顶部 4 胶囊页）在正文最右项按 → 绝不误发整屏 swipe 越层切走一级 Tab！
local f4_swipes = 0
local f4_pills = makeWeinkPills(1, false)
local f4_b1 = { id = "f4_b1", dimen = Geom:new{ x = 40, y = 200, w = 260, h = 380 }, callback = function() end }
local f4_b2 = { id = "f4_b2", dimen = Geom:new{ x = 340, y = 200, w = 260, h = 380 }, callback = function() end }
local f4_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    active = 1,
    paintTo = function() end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "swipe" then
            f4_swipes = f4_swipes + 1
            self.active = 2
            self[1] = { f4_pills[1], f4_pills[2], f4_pills[3], f4_pills[4] }
            return true
        end
        return false
    end,
    [1] = { f4_pills[1], f4_pills[2], f4_pills[3], f4_pills[4], f4_b1, f4_b2 },
}
UIManager_obj._window_stack = { { widget = kor_home }, { widget = f4_host } }
-- v0.4.3：刚进带顶部即时 Tab 栏的页面，直接按 ↓ 一步直达正文第 1 本书（不再多按一次！）
check(UINav.handleRemoteKey(f4_host, "down", "click") == true, "F4 fresh Down jumps straight to book 1")
check_eq(UINav._getPointerState().target.widget, f4_b1, "on book 1")
check(UINav.handleRemoteKey(f4_host, "right", "click") == true, "Right moves to book 2")
check_eq(UINav._getPointerState().target.widget, f4_b2, "on book 2")
check(UINav.handleRemoteKey(f4_host, "right", "click") == true, "Right at book row edge wraps inside row instead of firing full-screen tab swipe")
check_eq(f4_swipes, 0, "content edge Right NEVER fired full-screen swipe to hijack primary tab")
check_eq(f4_host.active, 1, "primary tab stayed untouched at tab 1")
check_eq(UINav._getPointerState().target.widget, f4_b1, "wrapped cleanly inside book row to book 1")

-- F5. 页内底部等宽分段 Tab 栏（如 KOReader 阅读底部配置栏 ConfigDialog，非跨窗 TouchZone）：同样支持 ←/→ 一步秒切分类！
local cfg_active = 1
local cfg_tabs = {}
local cfg_panel
for i = 1, 5 do
    cfg_tabs[i] = {
        id = "cfg_tab_" .. i,
        dimen = Geom:new{ x = (i - 1) * 254, y = 1580, w = 254, h = 110 },
        callback = function()
            cfg_active = i
            cfg_panel.active = i
        end,
    }
end
local cfg_opt1 = { id = "cfg_font_size", dimen = Geom:new{ x = 80, y = 1320, w = 320, h = 80 }, callback = function() end }
cfg_panel = {
    dimen = Geom:new{ x = 0, y = 1200, w = mock_screen_w, h = 496 },
    active = 1,
    paintTo = function() end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "tap" then
            local p = ev.args[1].pos
            for i = 1, 5 do
                local d = cfg_tabs[i].dimen
                if p.x >= d.x and p.x <= d.x + d.w and p.y >= d.y and p.y <= d.y + d.h then
                    cfg_tabs[i].callback()
                    return true
                end
            end
        end
        return false
    end,
    [1] = { cfg_opt1, cfg_tabs[1], cfg_tabs[2], cfg_tabs[3], cfg_tabs[4], cfg_tabs[5] },
}
UIManager_obj._window_stack = { { widget = kor_home }, { widget = cfg_panel } }
check(UINav.handleRemoteKey(cfg_panel, "right", "click") == true, "in-page bottom ConfigDialog tab bar Right switches instantly to tab 2")
check_eq(cfg_active, 2, "ConfigDialog switched instantly 1 -> 2 without OK")
check(UINav.handleRemoteKey(cfg_panel, "right", "click") == true, "second Right switches instantly 2 -> 3")
check_eq(cfg_active, 3, "ConfigDialog switched instantly 2 -> 3")

-- F6. v0.4.4 像素级还原真机 Weink v3.2.7（左侧 < Weink 退出按钮 + 500px 空白 + 右侧 4 紧贴胶囊 + 慢重绘兜底）
local f6_exit_taps = 0
local f6_exit_btn = {
    id = "weink_v327_exit",
    dimen = Geom:new{ x = 40, y = 0, w = 180, h = 112 },
    ges_events = { TapExit = { { ges = "tap" } } },
}
local f6_pills = makeWeinkPills(1, false)
for i = 1, 4 do f6_pills[i].dimen.y = 30 end
local f6_b1 = { id = "f6_xique", dimen = Geom:new{ x = 40, y = 200, w = 260, h = 380 }, callback = function() end }
local f6_host
f6_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    active = 1,
    switch = function(self, idx)
        self.active = idx
        f6_pills = makeWeinkPills(idx, true) -- 新页胶囊在 paintTo 前坐标是 (0,0)
        self[1] = { f6_exit_btn, f6_pills[1], f6_pills[2], f6_pills[3], f6_pills[4], f6_b1 }
        return true
    end,
    paintTo = function(self)
        for i = 1, 4 do
            f6_pills[i].dimen.x = 820 + (i - 1) * 100
            f6_pills[i].dimen.y = 30
        end
    end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "tap" then
            local p = ev.args[1].pos
            local ed = f6_exit_btn.dimen
            if p.x >= ed.x and p.x <= ed.x + ed.w and p.y >= ed.y and p.y <= ed.y + ed.h then
                f6_exit_taps = f6_exit_taps + 1
                return true
            end
            for i = 1, 4 do
                local d = f6_pills[i].dimen
                if p.x >= d.x and p.x <= d.x + d.w and p.y >= d.y and p.y <= d.y + d.h then
                    self:switch(i)
                    return true
                end
            end
        end
        return false
    end,
    [1] = { f6_exit_btn, f6_pills[1], f6_pills[2], f6_pills[3], f6_pills[4], f6_b1 },
}
local f6_timers = {}
local orig_sched_f6 = UIManager_obj.scheduleIn
UIManager_obj.scheduleIn = function(_, delay, fn)
    table.insert(f6_timers, { delay = delay, fn = fn })
end
UIManager_obj._window_stack = { { widget = kor_home }, { widget = f6_host } }
-- 刚进 Weink v3.2.7（左侧有 < Weink 按钮），按 → 必须 1 步秒切到 [书城]（active=2），绝不误点退出按钮！
check(UINav.handleRemoteKey(f6_host, "right", "click") == true, "Weink v3.2.7 with left exit button still triggers instant Right tab switch")
check_eq(f6_host.active, 2, "Weink v3.2.7 switched instantly 1 -> 2 (书城)")
check_eq(f6_exit_taps, 0, "left < Weink exit button NEVER accidentally tapped")
-- 模拟慢重绘：0.18s fallback 先醒来但 paintTo 还没执行（新胶囊坐标还是 (0,0)），fallback 必须保留 pending_refocus 不提前销毁！
for _, tm in ipairs(f6_timers) do
    if tm.delay < 1 then tm.fn() end
end
check(UINav._getPointerState().pending_refocus ~= nil, "early fallback before slow paintTo preserves pending_refocus")
-- 真正 paintTo 到达：同帧精准把圆环落在新的 [书城] 胶囊上！
f6_host:paintTo(mock_bb, 0, 0)
check_eq(UINav._getPointerState().target.widget, f6_pills[2], "slow paintTo refocused [书城] pill cleanly")
-- 再连按 → → →：2 -> 3(文章) -> 4(我的) -> 1(书架)，全程 0 次误点退出！
check(UINav.handleRemoteKey(f6_host, "right", "click") == true, "2 -> 3")
check_eq(f6_host.active, 3, "switched to tab 3 (文章)")
f6_host:paintTo(mock_bb, 0, 0)
check(UINav.handleRemoteKey(f6_host, "right", "click") == true, "3 -> 4")
check_eq(f6_host.active, 4, "switched to tab 4 (我的)")
f6_host:paintTo(mock_bb, 0, 0)
check(UINav.handleRemoteKey(f6_host, "right", "click") == true, "4 -> 1 wrap")
check_eq(f6_host.active, 1, "wrapped cleanly back to tab 1 (书架)")
f6_host:paintTo(mock_bb, 0, 0)
check_eq(f6_exit_taps, 0, "full 4-tab cycle NEVER tapped left exit button")
-- 按 ↓ 进最左列第 1 本书 -> 再按 ↑ 回顶栏：必须直落当前激活胶囊 [书架]，绝不歪落到左上角 < Weink 退出按钮！
check(UINav.handleRemoteKey(f6_host, "down", "click") == true, "Down enters book 1")
check_eq(UINav._getPointerState().target.widget, f6_b1, "on leftmost book 1")
check(UINav.handleRemoteKey(f6_host, "up", "click") == true, "Up from leftmost book 1 returns to top bar")
check_eq(UINav._getPointerState().target.widget, f6_pills[1], "Up landed cleanly on active [书架] pill (NEVER stray onto left < Weink exit button)")
UIManager_obj.scheduleIn = orig_sched_f6

-- F7. v0.4.5 底部 6 图标混合智能直切全圈回归：
--     [1.书库(home), 2.主页(homescreen), 3.微信读书(custom_qa_1), 4.历史(history), 5.统计(stats_calendar), 6.电源(power)]
--     验证：书库/主页/历史/统计按 ←/→ 一步秒切；微信读书(自定义快捷方式)与电源停驻亮圆环按 OK 才进入，绝不路过误触！
local f7_tab_ids = { "home", "homescreen", "custom_qa_1", "history", "stats_calendar", "power" }
local f7_cells = {}
for i, id in ipairs(f7_tab_ids) do
    f7_cells[i] = { pos = i, id = id }
end
local f7_tab_state = { active = "home", cells = f7_cells }
local f7_fired = {}
local f7_weink_opened = 0
local f7_power_opened = 0
local f7_hs_switches = 0
local f7_fm, f7_hs, f7_hist, f7_stats

local function makeF7Zones()
    local zs = {}
    for i = 1, 6 do
        local aid = f7_tab_ids[i]
        zs[i] = {
            def = { id = "navbar_pos_" .. i },
            gs_range = { ges = "tap", range = Geom:new{ x = (i - 1) * 212, y = 1586, w = 212, h = 110 } },
            handler = function()
                table.insert(f7_fired, aid)
                if aid == "home" then
                    f7_tab_state.active = "home"
                    UIManager_obj._window_stack = { { widget = f7_fm } }
                elseif aid == "homescreen" then
                    f7_hs_switches = f7_hs_switches + 1
                    f7_tab_state.active = "homescreen"
                    UIManager_obj._window_stack = { { widget = f7_fm }, { widget = f7_hs } }
                elseif aid == "custom_qa_1" then
                    f7_weink_opened = f7_weink_opened + 1
                elseif aid == "history" then
                    f7_tab_state.active = "history"
                    UIManager_obj._window_stack = { { widget = f7_fm }, { widget = f7_hist } }
                elseif aid == "stats_calendar" then
                    f7_tab_state.active = "stats_calendar"
                    UIManager_obj._window_stack = { { widget = f7_fm }, { widget = f7_stats } }
                elseif aid == "power" then
                    f7_power_opened = f7_power_opened + 1
                end
                return true
            end,
        }
    end
    return zs
end

f7_fm = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    _navbar_bar = { _tab_state = f7_tab_state },
    _ordered_touch_zones = makeF7Zones(),
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { { id = "f7_book1", dimen = Geom:new{ x = 40, y = 200, w = 260, h = 380 }, callback = function() end } },
}
f7_hs = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    _navbar_bar = { _tab_state = f7_tab_state },
    _ordered_touch_zones = makeF7Zones(),
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { { id = "f7_hs_card", dimen = Geom:new{ x = 40, y = 220, w = 1180, h = 240 }, callback = function() end } },
}
f7_hist = {
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = 1520 },
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { { id = "f7_hist_row", dimen = Geom:new{ x = 40, y = 220, w = 1180, h = 140 }, callback = function() end } },
}
f7_stats = {
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = 1520 },
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { { id = "f7_stats_row", dimen = Geom:new{ x = 40, y = 220, w = 1180, h = 140 }, callback = function() end } },
}

package.loaded["apps/filemanager/filemanager"] = { instance = f7_fm }
UIManager_obj._window_stack = { { widget = f7_fm } }
UINav.clearPointer(true)

-- 1) 在书库(1) 直接按 →：一步秒切到主页(2)，无需按 OK！
check(UINav.handleRemoteKey(f7_fm, "right", "click") == true, "F7 Library Right switches straight to Homescreen")
check_eq(f7_tab_state.active, "homescreen", "switched directly home -> homescreen")
check_eq(f7_hs_switches, 1, "Homescreen handler fired once")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_2", "ring follows onto active Homescreen tab")

-- 2) 在主页(2) 按 →：停驻在微信读书(3 custom_qa_1)，绝不自动打开微信读书！
check(UINav.handleRemoteKey(f7_hs, "right", "click") == true, "F7 Homescreen Right pauses on custom_qa_1 (Weink)")
check_eq(f7_weink_opened, 0, "passing onto custom shortcut Weink does NOT auto-launch it")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_3", "ring cleanly parked on Weink icon awaiting OK")

-- 3) 从微信读书(3) 按 ← 退回当前已激活的主页(2)：只移圆环，绝不多余重刷主页！
check(UINav.handleRemoteKey(f7_hs, "left", "click") == true, "F7 Left from Weink returns to active Homescreen without redundant reload")
check_eq(f7_hs_switches, 1, "returning to already-active Homescreen did NOT fire redundant reload")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_2", "ring back on Homescreen icon")

-- 4) 再按 → 到微信读书(3)，再按 → 丝滑越过微信读书一步秒切历史(4)！
check(UINav.handleRemoteKey(f7_hs, "right", "click") == true, "park on Weink again")
check_eq(f7_weink_opened, 0, "still not auto-launched")
check(UINav.handleRemoteKey(f7_hs, "right", "click") == true, "Right hops cleanly past Weink straight into History")
check_eq(f7_weink_opened, 0, "hopping past Weink NEVER launched it")
check_eq(f7_tab_state.active, "history", "switched directly into native History tab")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_4", "ring landed on active History icon")

-- 5) 在历史(4) 按 →：自动关掉历史弹层并一步秒切统计(5 stats_calendar)！
check(UINav.handleRemoteKey(f7_hist, "right", "click") == true, "Right from History switches straight into Stats")
check_eq(f7_tab_state.active, "stats_calendar", "switched directly into native Stats tab")
check_eq(UIManager_obj._window_stack[#UIManager_obj._window_stack].widget, f7_stats, "Stats overlay now on top")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_5", "ring landed on active Stats icon")

-- 6) 在统计(5) 按 →：停驻在电源(6 power)，不关闭统计也不弹关机框！
check(UINav.handleRemoteKey(f7_stats, "right", "click") == true, "Right from Stats parks cleanly on Power icon")
check_eq(f7_power_opened, 0, "Power action NEVER auto-fired when stepped onto")
check_eq(UIManager_obj._window_stack[#UIManager_obj._window_stack].widget, f7_stats, "Stats overlay stayed open while hovering Power")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_6", "ring parked on Power icon awaiting OK")

-- 7) 从电源(6) 按 →：绕回书库(1)并自动关闭统计弹层！
check(UINav.handleRemoteKey(f7_stats, "right", "click") == true, "Right from Power wraps cleanly into Library")
check_eq(f7_tab_state.active, "home", "wrapped back to Library")
check_eq(#UIManager_obj._window_stack, 1, "Stats overlay closed cleanly on return to Library")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_1", "ring back on Library icon")

-- 8) 移到微信读书(3) 并显式按 OK：这才真正打开微信读书！
check(UINav.handleRemoteKey(f7_fm, "right", "click") == true, "1 -> 2 (Homescreen)")
check(UINav.handleRemoteKey(f7_hs, "right", "click") == true, "2 -> 3 (Weink parked)")
check_eq(f7_weink_opened, 0, "still parked before OK")
check(UINav.handleRemoteKey(f7_hs, "ok", "click") == true, "OK on parked custom shortcut Weink launches it cleanly")
check_eq(f7_weink_opened, 1, "Weink launched exactly once on explicit OK")

-- F8. v0.4.6 专项回归：
--     1) 历史弹层自带 y=1505..1570 页脚翻页条（y1 >= 0.88*sh 但 < 0.94*sh）绝不屏蔽底层 6 图标底栏！
--        连按 → 保持 nav_mode == "bar" 连续切 Tab，绝不自动上屏；只有按 ↓/↑ 才显式上屏进正文！
--     2) Weink 底部紧贴露出 3 本高封面（h=360, y1=1660）绝不误触发 has_bottom_primary 顶掉顶部 4 胶囊！
local f8_hist_pager_prev = { id = "hist_pg_prev", dimen = Geom:new{ x = 360, y = 1505, w = 68, h = 65 }, callback = function() end }
local f8_hist_pager_next = { id = "hist_pg_next", dimen = Geom:new{ x = 840, y = 1505, w = 68, h = 65 }, callback = function() end }
local f8_hist_row1 = { id = "hist_item_1", dimen = Geom:new{ x = 40, y = 200, w = 1180, h = 150 }, callback = function() end }
f7_hist[1] = { f8_hist_row1, f8_hist_pager_prev, f8_hist_pager_next }
f7_tab_state.active = "history"
UIManager_obj._window_stack = { { widget = f7_fm }, { widget = f7_hist } }
UINav.clearPointer(true)
-- 历史弹层带页脚翻页条时按 →：必须依然透采到底层底栏，直接秒切到统计(5)，且稳锁 nav_mode == "bar" 绝不自动上屏！
check(UINav.handleRemoteKey(f7_hist, "right", "click") == true, "F8 History with footer pager still keeps bottom navbar and switches straight to Stats")
check_eq(f7_tab_state.active, "stats_calendar", "switched straight from History(with footer) to Stats")
check_eq(UINav._getPointerState().nav_mode, "bar", "nav_mode stays locked in 'bar' after switching tab")
-- 在统计页按 ↓ 显式上屏：这才解除 bar 锁进入 content 态并选中正文！
check(UINav.handleRemoteKey(f7_stats, "down", "click") == true, "Down explicitly enters Stats content")
check_eq(UINav._getPointerState().nav_mode, "content", "nav_mode switched to 'content' on explicit Down")
check_eq(UINav._getPointerState().target.widget, f7_stats[1][1], "ring entered Stats content row")
-- 按 Back 退回底栏锁：回到 bar 态，接着按 ← 立刻秒切回历史！
sendHTTPBack()
check_eq(UINav._getPointerState().nav_mode, "bar", "Back returned cleanly to 'bar' mode")
check(UINav.handleRemoteKey(f7_stats, "left", "click") == true, "Left in 'bar' mode switches straight back to History")
check_eq(f7_tab_state.active, "history", "switched cleanly back to History")
check_eq(UINav._getPointerState().nav_mode, "bar", "still locked in 'bar' mode (NEVER auto-entered History content)")

-- Weink 底部有 3 本高封面卡片（y=1300..1660, h=360）：绝不能把书封面行误判为底栏从而吞掉顶部 4 胶囊！
local f8_wk_pills = makeWeinkPills(1, false)
for i = 1, 4 do f8_wk_pills[i].dimen.y = 30 end
local f8_exit_btn = { id = "f8_exit", dimen = Geom:new{ x = 40, y = 0, w = 180, h = 112 }, ges_events = { Tap = { { ges = "tap" } } } }
local f8_bot_b1 = { id = "bot_b1", dimen = Geom:new{ x = 40,  y = 1300, w = 360, h = 360 }, callback = function() end }
local f8_bot_b2 = { id = "bot_b2", dimen = Geom:new{ x = 450, y = 1300, w = 360, h = 360 }, callback = function() end }
local f8_bot_b3 = { id = "bot_b3", dimen = Geom:new{ x = 860, y = 1300, w = 360, h = 360 }, callback = function() end }
local f8_wk_host
f8_wk_host = {
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    active = 1,
    paintTo = function() end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "tap" then
            local p = ev.args[1].pos
            for i = 1, 4 do
                local d = f8_wk_pills[i].dimen
                if p.x >= d.x and p.x <= d.x + d.w and p.y >= d.y and p.y <= d.y + d.h then
                    self.active = i
                    return true
                end
            end
        end
        return false
    end,
    [1] = { f8_exit_btn, f8_wk_pills[1], f8_wk_pills[2], f8_wk_pills[3], f8_wk_pills[4], f8_bot_b1, f8_bot_b2, f8_bot_b3 },
}
UIManager_obj._window_stack = { { widget = f7_fm }, { widget = f8_wk_host } }
UINav.clearPointer(true)
-- 连按 3 次 →：必须持续锁在顶部 4 胶囊中连续切 1->2->3->4，绝不被底部 3 本书封面抢走或自动上屏！
check(UINav.handleRemoteKey(f8_wk_host, "right", "click") == true, "F8 Weink Right #1 -> tab 2")
check_eq(f8_wk_host.active, 2, "tab 1 -> 2")
check_eq(UINav._getPointerState().nav_mode, "bar", "stays in bar mode after #1")
check(UINav.handleRemoteKey(f8_wk_host, "right", "click") == true, "F8 Weink Right #2 -> tab 3")
check_eq(f8_wk_host.active, 3, "tab 2 -> 3")
check_eq(UINav._getPointerState().nav_mode, "bar", "stays in bar mode after #2")
check(UINav.handleRemoteKey(f8_wk_host, "right", "click") == true, "F8 Weink Right #3 -> tab 4")
check_eq(f8_wk_host.active, 4, "tab 3 -> 4")
check_eq(UINav._getPointerState().nav_mode, "bar", "stays in bar mode after #3")
-- 显式按 ↓ 上屏：落到书封面第 1 本，再按 → 才在书封面间切换而不切 Tab！
check(UINav.handleRemoteKey(f8_wk_host, "down", "click") == true, "Down explicitly enters book shelf content")
check_eq(UINav._getPointerState().nav_mode, "content", "entered content mode on Down")
check_eq(UINav._getPointerState().target.widget, f8_bot_b1, "landed on book 1")
check(UINav.handleRemoteKey(f8_wk_host, "right", "click") == true, "Right inside content moves book 1 -> book 2")
check_eq(UINav._getPointerState().target.widget, f8_bot_b2, "moved to book 2")
check_eq(f8_wk_host.active, 4, "tab stayed at 4 while browsing books")

-- F9. v0.4.7 真机实证专项回归：
--     1) KOReader 默认自带的 tap_left_bottom_corner（159×212 亮屏手势角）、tap_right_bottom_corner、
--        filemanager_ext_tap（50%×20% 顶栏扩展区）与 simpleui_hs_footer_tap 绝不污染底栏 6 图标索引！
--     2) SimpleUI 统计 (stats_calendar) 作为带 TapClose 的原位 SUIWindow 弹层，切入后仍保持 nav_mode == "bar"
--        支持 ←/→ 丝滑连切不卡死，且按 ← 退回底下的历史页时自动关掉统计且零多余重载！
--     3) 底部导航栏按 ↑ 显式上屏时直接跳过页脚翻页条 (<< < 1/3 > >>) 落到最后一行书封面！
--     4) 在自定义快捷方式（微信读书）按 OK 进入后，绝不把旧 "bottom" 栏锁污染带进微信读书顶栏！
--     5) Weink 的 ScrollableContainer 内底部滚动元素到达 y1 >= 0.92*sh 时绝不误触发 has_bottom_primary！
local f9_fl_toggled = 0
local f9_hs_opened = 0
local f9_hist_opened = 0
local f9_stats_opened = 0
local f9_weink_opened = 0
local f9_tab_state = {
    active = "home",
    cells = {
        { id = "home",           pos = 1 },
        { id = "homescreen",     pos = 2 },
        { id = "custom_qa_1",    pos = 3 },
        { id = "history",        pos = 4 },
        { id = "stats_calendar", pos = 5 },
        { id = "power",          pos = 6 },
    },
}
local f9_fm, f9_hs, f9_hist, f9_stats_sui, f9_weink
local f9_book_r1 = { id = "f9_b1", dimen = Geom:new{ x = 30, y = 200, w = 270, h = 380 }, callback = function() end }
local f9_book_r2 = { id = "f9_b2", dimen = Geom:new{ x = 30, y = 1040, w = 270, h = 380 }, callback = function() end }
local f9_pager_prev = { id = "f9_pg_prev", dimen = Geom:new{ x = 380, y = 1525, w = 68, h = 64 }, callback = function() end }
local f9_pager_next = { id = "f9_pg_next", dimen = Geom:new{ x = 820, y = 1525, w = 68, h = 64 }, callback = function() end }

local function makeF9Zones()
    local z = {
        -- 真机默认启用的四角与顶栏扩展隐形手势热区！
        {
            def = { id = "tap_left_bottom_corner" },
            gs_range = { ges = "tap", range = Geom:new{ x = 0, y = 1484, w = 159, h = 212 } },
            handler = function() f9_fl_toggled = f9_fl_toggled + 1; return true end,
        },
        {
            def = { id = "tap_right_bottom_corner" },
            gs_range = { ges = "tap", range = Geom:new{ x = 1113, y = 1484, w = 159, h = 212 } },
            handler = function() return true end,
        },
        {
            def = { id = "filemanager_ext_tap" },
            gs_range = { ges = "tap", range = Geom:new{ x = 318, y = 0, w = 636, h = 339 } },
            handler = function() return true end,
        },
        {
            def = { id = "simpleui_hs_footer_tap" },
            gs_range = { ges = "tap", range = Geom:new{ x = 200, y = 1611, w = 600, h = 85 } },
            handler = function() return true end,
        },
    }
    for i = 1, 6 do
        local x0 = (i - 1) * 212
        z[#z + 1] = {
            def = { id = "navbar_pos_" .. i },
            gs_range = { ges = "tap", range = Geom:new{ x = x0, y = 1611, w = 212, h = 85 } },
            handler = function()
                local aid = f9_tab_state.cells[i].id
                if aid == "home" then
                    f9_tab_state.active = "home"
                    UIManager_obj._window_stack = { { widget = f9_fm } }
                elseif aid == "homescreen" then
                    f9_hs_opened = f9_hs_opened + 1
                    f9_tab_state.active = "homescreen"
                    UIManager_obj._window_stack = { { widget = f9_fm }, { widget = f9_hs } }
                elseif aid == "custom_qa_1" then
                    f9_weink_opened = f9_weink_opened + 1
                    UIManager_obj._window_stack = { { widget = f9_fm }, { widget = f9_weink } }
                elseif aid == "history" then
                    f9_hist_opened = f9_hist_opened + 1
                    f9_tab_state.active = "history"
                    UIManager_obj._window_stack = { { widget = f9_fm }, { widget = f9_hist } }
                elseif aid == "stats_calendar" then
                    f9_stats_opened = f9_stats_opened + 1
                    local prev_act = f9_tab_state.active
                    f9_tab_state.active = "stats_calendar"
                    f9_stats_sui._restore_active = prev_act
                    table.insert(UIManager_obj._window_stack, { widget = f9_stats_sui })
                end
                return true
            end,
        }
    end
    return z
end

f9_fm = {
    name = "FileManager",
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    _navbar_bar = { _tab_state = f9_tab_state },
    _ordered_touch_zones = makeF9Zones(),
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { f9_book_r1, f9_book_r2, f9_pager_prev, f9_pager_next },
}
f9_hs = {
    name = "homescreen",
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    _navbar_bar = { _tab_state = f9_tab_state },
    _ordered_touch_zones = makeF9Zones(),
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { { id = "f9_hs_card", dimen = Geom:new{ x = 40, y = 260, w = 1180, h = 280 }, callback = function() end } },
}
f9_hist = {
    name = "history",
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    _navbar_bar = { _tab_state = f9_tab_state },
    _ordered_touch_zones = makeF9Zones(),
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = { { id = "f9_hist_item", dimen = Geom:new{ x = 40, y = 200, w = 1180, h = 140 }, callback = function() end } },
}
-- 模拟 SimpleUI 统计 SUIWindow：非全屏 + 带 TapClose（isModalDialogWindow=true!）+ 真实 LuaJIT FFI Color cdata 背景（测试 cdata~=nil 绝不闪退！）
local f9_bg_color = 0
local ok_ffi, ffi_mod = pcall(require, "ffi")
if ok_ffi and ffi_mod then
    pcall(ffi_mod.cdef, "typedef struct { uint8_t a; } KRemoteMockColor8;")
    local mt_ok, ctor = pcall(ffi_mod.metatype, "KRemoteMockColor8", {
        __eq = function(a, b)
            -- 严格复现 KOReader ffi/blitbuffer.lua:601：当对 cdata 执行 `~= nil` 时，b 为 nil 会直接抛错！
            return a.a == b.a
        end,
    })
    if mt_ok and ctor then
        f9_bg_color = ctor(255)
    end
end
local f9_stats_btn = { id = "f9_stats_tab", dimen = Geom:new{ x = 120, y = 620, w = 1030, h = 120 }, callback = function() end }
f9_stats_sui = {
    name = "sui_win_insights",
    covers_fullscreen = false,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    ges_events = { TapClose = { { ges = "tap" } } },
    onCloseWidget = function(self)
        if self._restore_active then
            f9_tab_state.active = self._restore_active
            self._restore_active = nil
        end
    end,
    paintTo = function() end,
    handleEvent = function() return false end,
    [1] = {
        background = f9_bg_color,
        dimen = Geom:new{ x = 80, y = 540, w = 1112, h = 980 },
        [1] = f9_stats_btn,
    },
}
local f9_orig_close = UIManager_obj.close
UIManager_obj.close = function(self, w)
    if w and type(w.onCloseWidget) == "function" then
        w:onCloseWidget()
    end
    return f9_orig_close(self, w)
end

-- 模拟 Weink 带 ScrollableContainer 内底部滚动元素到达 y1=1660（h=60 <= 76dp）绝不误触发底栏！
local f9_wk_pills = makeWeinkPills(1, false)
for i = 1, 4 do f9_wk_pills[i].dimen.y = 30 end
local f9_wk_exit = { id = "f9_wk_exit", dimen = Geom:new{ x = 40, y = 0, w = 170, h = 112 }, ges_events = { Tap = { { ges = "tap" } } } }
local f9_wk_scroller = {
    dimen = Geom:new{ x = 0, y = 120, w = mock_screen_w, h = 1576 },
    _scrollBy = function() end,
    _max_scroll_offset_y = 900,
    [1] = { id = "sc_chip1", dimen = Geom:new{ x = 40,  y = 1600, w = 360, h = 60 }, callback = function() end },
    [2] = { id = "sc_chip2", dimen = Geom:new{ x = 440, y = 1600, w = 360, h = 60 }, callback = function() end },
    [3] = { id = "sc_chip3", dimen = Geom:new{ x = 840, y = 1600, w = 360, h = 60 }, callback = function() end },
}
f9_weink = {
    name = "WeinkHome",
    covers_fullscreen = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    active = 1,
    paintTo = function() end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "tap" then
            local p = ev.args[1].pos
            for i = 1, 4 do
                local d = f9_wk_pills[i].dimen
                if p.x >= d.x and p.x <= d.x + d.w and p.y >= d.y and p.y <= d.y + d.h then
                    self.active = i
                    return true
                end
            end
        end
        return false
    end,
    [1] = { f9_wk_exit, f9_wk_pills[1], f9_wk_pills[2], f9_wk_pills[3], f9_wk_pills[4], f9_wk_scroller },
}

package.loaded["apps/filemanager/filemanager"] = { instance = f9_fm }
UIManager_obj._window_stack = { { widget = f9_fm } }
UINav.clearPointer(true)

-- 验证 1：角落手势与菜单隐形热区被 100% 剔除，6 个底栏槽位零错位！
local f9_targets = UINav._collectTargets(f9_fm)
for _, t in ipairs(f9_targets) do
    check(t.tz_id ~= "tap_left_bottom_corner", "tap_left_bottom_corner excluded from targets")
    check(t.tz_id ~= "tap_right_bottom_corner", "tap_right_bottom_corner excluded from targets")
    check(t.tz_id ~= "filemanager_ext_tap", "filemanager_ext_tap excluded from targets")
    check(t.tz_id ~= "simpleui_hs_footer_tap", "simpleui_hs_footer_tap excluded from targets")
end
local f9_rows = UINav._groupIntoRows(f9_targets)
local f9_bot = f9_rows[#f9_rows]
check(f9_bot.is_primary_nav == true and f9_bot.primary_nav_pos == "bottom", "FileManager bottom 6-icon navbar recognized cleanly despite corner gestures")
check_eq(#(f9_bot.primary_nav_items or {}), 6, "exact 6 primary_nav_items extracted with zero index shift")

-- 验证 2：在书库(1) 按 ↑ 直接跳过页脚翻页条落到最后一行书封面；按 Back 回到书库底栏锁定态
check(UINav.handleRemoteKey(f9_fm, "up", "click") == true, "Up on bottom bar enters content directly")
check_eq(UINav._getPointerState().nav_mode, "content", "Up entered content mode")
check_eq(UINav._getPointerState().target.widget, f9_book_r2, "Up skipped pager bar and landed on bottom book row")
sendHTTPBack()
check_eq(UINav._getPointerState().nav_mode, "bar", "Back returned cleanly to bottom bar lock")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_1", "ring back on slot 1 (home)")

-- 验证 3：书库(1) -> → 秒切主页(2) -> → 停驻微信读书(3) -> → 秒切历史(4) -> → 秒开统计 SUIWindow(5, 带 TapClose!)
check(UINav.handleRemoteKey(f9_fm, "right", "click") == true, "1 -> 2 (Homescreen)")
check_eq(f9_tab_state.active, "homescreen", "immediately switched home -> homescreen (NO +1 index shift!)")
check_eq(f9_fl_toggled, 0, "frontlight corner gesture NEVER triggered")
check_eq(f9_hs_opened, 1, "Homescreen opened once")
check_eq(UINav._getPointerState().nav_mode, "bar", "locked in bar mode on Homescreen")

check(UINav.handleRemoteKey(f9_hs, "right", "click") == true, "2 -> 3 (Weink parked)")
check_eq(f9_weink_opened, 0, "Weink parked awaiting OK")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_3", "ring parked on Weink")

check(UINav.handleRemoteKey(f9_hs, "right", "click") == true, "3 -> 4 (History)")
check_eq(f9_tab_state.active, "history", "hopped past Weink straight to History")
check_eq(f9_hist_opened, 1, "History opened once")

local saved_sui = package.loaded["engines/sui_window"]
f9_stats_sui.ges_events.TapOutside = {{ges="tap"}}
package.loaded["engines/sui_window"] = {_open_instances={{
    _wrapper=f9_stats_sui, _name="sui_win_reading_insights", dismiss=function() UIManager_obj:close(f9_stats_sui) end,
}}}
-- SimpleUI opens action-only tabs on the next tick.
local pending, old_tick = {}, UIManager_obj.nextTick
UIManager_obj.nextTick = function(_,fn) pending[#pending+1]=fn end
local stats_zone
for _,zone in ipairs(f9_hist._ordered_touch_zones) do
    if zone.def.id=="navbar_pos_5" then stats_zone=zone end
end
local open_stats = stats_zone.handler
stats_zone.handler = function() UIManager_obj:nextTick(open_stats); return true end
check(UINav.handleRemoteKey(f9_hist, "right", "click") == true, "4 -> 5 (Stats TapClose SUIWindow)")
while #pending>0 do table.remove(pending,1)() end
UIManager_obj.nextTick = old_tick
stats_zone.handler = open_stats
check_eq(UINav._getPointerState().host,f9_stats_sui,"deferred tab open transfers focus to overlay")
check_eq(f9_tab_state.active, "stats_calendar", "Stats temp tab active")
check_eq(UIManager_obj._window_stack[#UIManager_obj._window_stack].widget, f9_stats_sui, "Stats SUIWindow on top")
check_eq(type(f9_bg_color), "cdata", "Stats SUIWindow uses real LuaJIT FFI cdata Color background")
f9_stats_sui:paintTo({ paintCircle = function() end }, 0, 0)
check_eq(UINav._getPointerState().nav_mode, "bar", "nav_mode stays locked in 'bar' even on TapClose SUIWindow!")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_5", "ring landed on slot 5 (Stats)")

-- 验证 4：在统计 SUIWindow(5) 按 → 停驻电源(6)，按 ← 退回统计(5)，再按 ← 自动收起统计直达底下历史(4)零多余重载！
check(UINav.handleRemoteKey(f9_stats_sui, "right", "click") == true, "5 -> 6 (Power parked)")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_6", "ring parked on Power")
check_eq(UINav._getPointerState().nav_mode, "bar", "still in bar mode")
check(UINav.handleRemoteKey(f9_stats_sui, "left", "click") == true, "6 -> 5 (back to active Stats)")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_5", "ring back on Stats without reload")
check_eq(f9_stats_opened, 1, "Stats NOT reopened redundantly")
check(UINav.handleRemoteKey(f9_stats_sui, "left", "click") == true, "5 -> 4 (closes Stats overlay cleanly back to History)")
check_eq(UIManager_obj._window_stack[#UIManager_obj._window_stack].widget, f9_hist, "Stats overlay closed revealing History underneath")
check_eq(f9_tab_state.active, "history", "active tab cleanly restored to history")
check_eq(f9_hist_opened, 1, "History NOT reloaded redundantly when closing Stats overlay")
check_eq(UINav._getPointerState().nav_mode, "bar", "still locked in bar mode on History")
check_eq(UINav._getPointerState().target.tz_id, "navbar_pos_4", "ring landed cleanly on slot 4 (History)")

package.loaded["engines/sui_window"] = saved_sui

-- 验证 5：从历史(4) 按 ← 停驻微信读书(3)，按 OK 启动微信读书，绝不把旧 bottom 锁带入微信读书；
--         在微信读书（含底部 ScrollableContainer 滚动项 y1=1660）连按 → 丝滑切 1->2->3->4！
check(UINav.handleRemoteKey(f9_hist, "left", "click") == true, "4 -> 3 (Weink parked)")
check(UINav.handleRemoteKey(f9_hist, "ok", "click") == true, "OK launches Weink from parked custom_qa_1")
check_eq(f9_weink_opened, 1, "Weink launched on OK")
check_eq(UINav._getPointerState().nav_mode, nil, "launching non-instant custom shortcut clears old bottom bar lock cleanly")
check(UINav.handleRemoteKey(f9_weink, "right", "click") == true, "Weink Right #1 switches 1 -> 2 despite bottom scrollable items")
check_eq(f9_weink.active, 2, "Weink switched 1 -> 2")
check_eq(UINav._getPointerState().nav_mode, "bar", "Weink top bar locked in bar mode")
check_eq(UINav._getPointerState().nav_pos, "top", "Weink nav_pos is 'top' (NOT polluted by bottom)")
check(UINav.handleRemoteKey(f9_weink, "right", "click") == true, "Weink Right #2 switches 2 -> 3")
check_eq(f9_weink.active, 3, "Weink switched 2 -> 3")
check(UINav.handleRemoteKey(f9_weink, "right", "click") == true, "Weink Right #3 switches 3 -> 4")
check_eq(f9_weink.active, 4, "Weink switched 3 -> 4")
check(UINav.handleRemoteKey(f9_weink, "down", "click") == true, "Weink Down enters scrollable content")
check_eq(UINav._getPointerState().nav_mode, "content", "Weink entered content mode on Down")

-- F10. v0.4.9 回归：
--      1) Tab 栏导航（KOReader 底栏 212×85 + Weink 顶栏 100×52）绘制自适应浅色高亮（darkenRect + 1px 细边），
--         绝不画小圆圈挡住图标/文字；正文区仍绘制极细小圆环（paintCircle）！
--      2) Weink 按 Back 退出时绝不对已关闭销毁的窗口发 setDirty，且已 closed 窗口的 paintTo 钩子安全短路不触发 _bb 崩溃！
--      3) KOReader 首页弹出 ConfirmBox（「是否退出 KOReader？」, modal=true）时绝不穿透到底栏，
--         且再按 Back 100% 立即调用 onClose() 关闭弹窗回到首页！
local f10_darkens = {}
local f10_borders = {}
local f10_circles = {}
local f10_bb = {
    darkenRect = function(_, x, y, w, h, by)
        table.insert(f10_darkens, { x = x, y = y, w = w, h = h, by = by })
    end,
    paintBorder = function(_, x, y, w, h, bw, c, r)
        table.insert(f10_borders, { x = x, y = y, w = w, h = h, bw = bw, r = r })
    end,
    paintCircle = function(_, cx, cy, r, c, w)
        table.insert(f10_circles, { cx = cx, cy = cy, r = r })
    end,
}

-- 1) KOReader 底栏选中态 -> 画自适应浅色高亮（绝不画圆圈挡图标！）
f9_tab_state.active = "home"
UIManager_obj._window_stack = { { widget = f9_fm } }
UINav.clearPointer(true)
check(UINav.handleRemoteKey(f9_fm, "right", "click") == true, "F10 switch 1 -> 2 (Homescreen)")
check(UINav.handleRemoteKey(f9_hs, "right", "click") == true, "F10 park on slot 3 (Weink)")
f10_darkens, f10_borders, f10_circles = {}, {}, {}
f9_hs:paintTo(f10_bb, 0, 0)
check_eq(#f10_circles, 0, "F10 bottom Tab bar draws NO circle occluding icon")
check_eq(#f10_darkens, 1, "F10 bottom Tab bar draws light-gray translucent darkenRect highlight")
check(f10_darkens[1].x > 424 and (f10_darkens[1].x + f10_darkens[1].w) < 636, "F10 bottom Tab highlight insets cleanly inside 212px slot")
check(f10_darkens[1].y > 1611 and (f10_darkens[1].y + f10_darkens[1].h) < 1696, "F10 bottom Tab highlight stays below top active indicator line")

-- 2) 正文内容区 -> 依然画极细小圆环（不画大块高亮）
check(UINav.handleRemoteKey(f9_hs, "down", "click") == true, "F10 Down enters Homescreen content")
f10_darkens, f10_borders, f10_circles = {}, {}, {}
f9_hs:paintTo(f10_bb, 0, 0)
check_eq(#f10_darkens, 0, "F10 content area does NOT draw tab tint highlight")
check(#f10_circles >= 2, "F10 content area draws crisp hollow ring pointer")

-- 3) Weink 顶栏 4 胶囊 -> 画自适应浅色高亮 + 按 Back 退出绝不对已关闭销毁窗口重绘崩溃！
local f10_wk_orig_painted_after_close = 0
local f10_wk_freed = false
local f10_wk_host
f10_wk_host = {
    name = "WeinkHomeF10",
    covers_fullscreen = true,
    closed = false,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    active = 1,
    paintTo = function(self)
        if f10_wk_freed then
            f10_wk_orig_painted_after_close = f10_wk_orig_painted_after_close + 1
            error("TextBoxWidget._bb is nil after free!")
        end
    end,
    onClose = function(self)
        self.closed = true
        f10_wk_freed = true
        UIManager_obj:close(self)
        return true
    end,
    handleEvent = function(self, ev)
        if ev and ev.name == "Gesture" and ev.args and ev.args[1] and ev.args[1].ges == "tap" then
            local p = ev.args[1].pos
            for i = 1, 4 do
                local d = f9_wk_pills[i].dimen
                if p.x >= d.x and p.x <= d.x + d.w and p.y >= d.y and p.y <= d.y + d.h then
                    self.active = i
                    return true
                end
            end
        end
        return false
    end,
    [1] = { f9_wk_exit, f9_wk_pills[1], f9_wk_pills[2], f9_wk_pills[3], f9_wk_pills[4], f9_wk_scroller },
}
UIManager_obj._window_stack = { { widget = f9_fm }, { widget = f10_wk_host } }
UINav.clearPointer(true)
check(UINav.handleRemoteKey(f10_wk_host, "right", "click") == true, "F10 Weink Right switches 1 -> 2")
f10_darkens, f10_borders, f10_circles = {}, {}, {}
f10_wk_host:paintTo(f10_bb, 0, 0)
check_eq(#f10_circles, 0, "F10 Weink top pill bar draws NO circle blocking tab text")
check_eq(#f10_darkens, 1, "F10 Weink top pill bar draws light-gray translucent highlight fitting 100x52 pill")
check(f10_darkens[1].w >= 88 and f10_darkens[1].w <= 96, "F10 Weink highlight auto-adapts to 100px pill width")
-- 按 Back 退出 Weink：绝不把已销毁窗口塞入 dirty，且残留 paintTo 调用安全短路绝不闪退！
local dirty_before_back = #dirty_calls
sendHTTPBack()
check_eq(f10_wk_host.closed, true, "F10 Back closed Weink cleanly")
check_eq(#UIManager_obj._window_stack, 1, "F10 Weink removed from stack")
local dirtied_closed_wk = false
for di = dirty_before_back + 1, #dirty_calls do
    if dirty_calls[di].w == f10_wk_host then
        dirtied_closed_wk = true
    end
end
check(not dirtied_closed_wk, "F10 Back NEVER calls setDirty on about-to-be-freed Weink window")
-- 即便外部残留一次 paintTo 调用，钩子也安全短路不调用已释放的 orig_paint！
f10_wk_host:paintTo(f10_bb, 0, 0)
check_eq(f10_wk_orig_painted_after_close, 0, "F10 paintTo hook short-circuits on closed/freed widget (NO _bb crash!)")

-- 4) KOReader 首页「是否退出 KOReader？」ConfirmBox（modal=true）：
--    绝不穿透到底层底栏，且按 Back 立即调用 onClose() 关闭弹窗回到首页！
local f10_confirm_cancelled = 0
local f10_confirm_closed = 0
local f10_cancel_btn = { id = "cb_cancel", dimen = Geom:new{ x = 300, y = 920, w = 320, h = 90 }, callback = function() end }
local f10_exit_btn = { id = "cb_exit", dimen = Geom:new{ x = 640, y = 920, w = 320, h = 90 }, callback = function() end }
local f10_confirm_box
f10_confirm_box = {
    modal = true,
    dimen = Geom:new{ x = 0, y = 0, w = mock_screen_w, h = mock_screen_h },
    ges_events = { TapClose = { { ges = "tap" } } },
    -- 刻意模拟子控件吞掉 Back 返回 true 但没关窗的场景，验证 event_server 直接安全关闭 modal ConfirmBox！
    handleEvent = function(_, ev)
        if ev and ev.name == "Back" then return true end
        return false
    end,
    onClose = function(self)
        f10_confirm_cancelled = f10_confirm_cancelled + 1
        f10_confirm_closed = f10_confirm_closed + 1
        UIManager_obj:close(self)
        return true
    end,
    paintTo = function() end,
    [1] = {
        background = f9_bg_color,
        dimen = Geom:new{ x = 220, y = 620, w = 824, h = 420 },
        [1] = f10_cancel_btn,
        [2] = f10_exit_btn,
    },
}
f9_tab_state.active = "home"
UIManager_obj._window_stack = { { widget = f9_fm }, { widget = f10_confirm_box } }
-- 故意预置 nav_mode="bar" 模拟刚切完底栏时弹出确认框
UINav._getPointerState().nav_mode = "bar"
UINav._getPointerState().nav_pos = "bottom"
local f10_cb_targets = UINav._collectTargets(f10_confirm_box)
check_eq(#f10_cb_targets, 2, "F10 modal ConfirmBox NEVER pierces through to underlay bottom navbar even in bar mode")
sendHTTPBack()
check_eq(f10_confirm_closed, 1, "F10 Back immediately closed Exit KOReader ConfirmBox via onClose()")
check_eq(#UIManager_obj._window_stack, 1, "F10 ConfirmBox popped cleanly returning to KOReader home")

UIManager_obj.close = f9_orig_close
package.loaded["apps/filemanager/filemanager"] = nil
UINav.clearPointer(true)
end)()

CursorNav.exit(true)
package.loaded["weink.ui.thought_popup"] = nil
package.loaded["weink.ui.thought_popup.popup_config"] = nil
package.loaded["weink.ui.note_editor"] = nil
package.loaded["apps/reader/readerui"] = nil
-- 7.10 v0.5.0 外置数据目录（settings/kremote/）自动无损迁移与升级隔离回归
;(function()
local Backend = require("kremote_lib/backend")
local tmp_root = "/tmp/kremote_ext_test_" .. tostring(os.time())
local fake_plugin = tmp_root .. "/plugins/kremote.koplugin"
local fake_legacy = fake_plugin .. "/runtime"
local fake_ext = tmp_root .. "/settings/kremote"
os.execute("rm -rf '" .. tmp_root .. "' && mkdir -p '" .. fake_legacy .. "'")

local function write_str(p, s)
    local f = assert(io.open(p, "wb"))
    f:write(s)
    f:close()
end
local function read_str(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- 1) 在旧插件内部 runtime/ 写入用户 AI 配置、配对密钥与 GATT 缓存
write_str(fake_legacy .. "/config.json",
    '{"data_dir":"/mnt/us/koreader/plugins/kremote.koplugin/runtime","ai":{"api_key":"sk-user-secret","model":"claude-test"},"key_map":{"left:click":"GotoViewRel/-1"}}')
write_str(fake_legacy .. "/pairing_keys.json", '{"02:00:00:00:00:01":{"ltk":"abcd"}}')
write_str(fake_legacy .. "/gatt_cache.json", '{"schema_version":2,"devices":{}}')

-- 2) 初始化 Backend：自动按字节无损迁移到外置 settings/kremote/，且不污染或丢失用户数据
local b1 = Backend:new({ plugin_dir = fake_plugin, data_dir = fake_ext })
check_eq(b1.data_dir, fake_ext, "v0.5.0 Backend uses external settings/kremote data_dir")
check_eq(b1.config_path, fake_ext .. "/config.json", "v0.5.0 config_path points to external settings/kremote/config.json")
local migrated_cfg = read_str(fake_ext .. "/config.json")
check(migrated_cfg ~= nil and migrated_cfg:find("sk-user-secret", 1, true) ~= nil, "config.json migrated byte-for-byte with AI api_key intact")
check_eq(read_str(fake_ext .. "/pairing_keys.json"), '{"02:00:00:00:00:01":{"ltk":"abcd"}}', "pairing_keys.json migrated intact")
check_eq(read_str(fake_ext .. "/gatt_cache.json"), '{"schema_version":2,"devices":{}}', "gatt_cache.json migrated intact")

-- 验证 loadLocalConfig 在读取旧 data_dir 时自动在内存中修正为外置目录
mock_next_json_val = {
    data_dir = "/mnt/us/koreader/plugins/kremote.koplugin/runtime",
    ai = { api_key = "sk-user-secret", model = "claude-test" },
}
local loaded1 = b1:loadLocalConfig()
check_eq(loaded1.data_dir, fake_ext, "loadLocalConfig rewrites legacy plugin runtime data_dir to external settings/kremote")
check_eq(loaded1.ai.api_key, "sk-user-secret", "loadLocalConfig preserves AI api_key")
mock_next_json_val = nil

-- 3) 模拟用户全新删掉整个 plugins/kremote.koplugin/ 目录并覆盖解压新版插件，外置数据 100% 保留！
write_str(fake_ext .. "/config.json", '{"data_dir":"' .. fake_ext .. '","ai":{"api_key":"sk-newer-key"}}')
os.execute("rm -rf '" .. fake_plugin .. "' && mkdir -p '" .. fake_legacy .. "'")
-- 即使新版旧目录又碰巧有旧文件，也绝不覆盖外置目录里更新的用户配置！
write_str(fake_legacy .. "/config.json", '{"ai":{"api_key":"sk-stale-default"}}')
local b2 = Backend:new({ plugin_dir = fake_plugin, data_dir = fake_ext })
local kept_raw = read_str(fake_ext .. "/config.json")
check(kept_raw ~= nil and kept_raw:find("sk-newer-key", 1, true) ~= nil, "external config survives full plugin directory replacement and never gets overwritten by legacy files")

os.execute("rm -rf '" .. tmp_root .. "'")
end)()

-- ---------------------------------------------------------------------------
-- v0.6.3: 遥控器硬件版本鉴别与语音识别实测窗口 (VoiceTestDialog) 测试
-- ---------------------------------------------------------------------------
;(function()
    local Theme = require("kremote_lib/ui_theme")
    local scroll = { v_scroll_bar = {} }
    Theme.styleScrollBar(scroll)
    check_eq(scroll.v_scroll_bar.rectcolor, 0x52, "scroll thumb matches secondary ink")
    check_eq(scroll.v_scroll_bar.bordercolor, Theme.color.muted, "scroll track remains lighter")
    check(Theme.color.pressed < Theme.color.focus and Theme.color.pressed > Theme.color.muted,
        "pressed surface remains light while distinguishable from focus")
    local VoiceTestDialog = require("kremote_lib/voice_test_dialog")

    -- 1. 硬件版本分级鉴别（原装 26.2 / 原装 26.5 / 杰理 0x011B / 泰凌微 ZTKA-IR57 / GY3LE 无语音）
    local d_orig = VoiceTestDialog.describeRemote({
        connected = true, device_name = "Chromecast Remote", pnp_id = "18D1:9450",
        hid_version = "0x0110", device_model = "A0", firmware_rev = "26.2",
        device_manufacturer = "Google Inc.", voice_ready = true, battery_level = 92,
    }, true)
    check_eq(d_orig.tier, "original", "0x0110 A0/26.2 classified as genuine original")
    check_eq(d_orig.hands_free_supported, true, "genuine 0x0110 supports hands-free")
    check_eq(d_orig.headline, "Google G9N9N · 原装款", "genuine 0x0110 headline")

    local d_a3 = VoiceTestDialog.describeRemote({
        connected = true, hid_version = "0x0110", device_model = "A3", firmware_rev = "26.5", voice_ready = true,
    }, true)
    check_eq(d_a3.tier, "original_15s", "0x0110 A3/26.5 classified as original_15s")
    check_eq(d_a3.hands_free_supported, true, "0x0110 A3/26.5 supports hands-free")

    local d_266 = VoiceTestDialog.describeRemote({
        connected = true, hid_version = "0x0110", device_model = "A0",
        firmware_rev = "26.6", software_rev = "26.6-GLOBAL", voice_ready = true,
    }, true)
    check_eq(d_266.tier, "original_266", "0x0110 A0/26.6-GLOBAL classified as original_266")
    check_eq(d_266.hands_free_supported, true, "0x0110 A0/26.6-GLOBAL keeps hands-free enabled")
    check(d_266.detail_line:find("软件 26.6-GLOBAL", 1, true) ~= nil, "detail_line surfaces DIS 2A28 software_rev")

    local d_267g = VoiceTestDialog.describeRemote({
        connected = true, hid_version = "0x0110", device_model = "A0",
        firmware_rev = "26.7", software_rev = "26.7-GLOBAL", voice_ready = true,
    }, true)
    check_eq(d_267g.tier, "original_hold_only", "0x0110 A0/26.7-GLOBAL classified as original_hold_only")
    check_eq(d_267g.hands_free_supported, false, "0x0110 A0/26.7-GLOBAL disables hands-free")
    check(d_267g.capability_line:find("不支持单点免提", 1, true) ~= nil, "26.7-GLOBAL states single-tap unsupported")

    local d_267jp = VoiceTestDialog.describeRemote({
        connected = true, hid_version = "0x0110", device_model = "A0",
        firmware_rev = "26.7", software_rev = "26.7-JP", voice_ready = true,
    }, true)
    check_eq(d_267jp.tier, "original", "0x0110 A0/26.7-JP remains full original")
    check_eq(d_267jp.hands_free_supported, true, "0x0110 A0/26.7-JP supports hands-free")

    local d_jieli = VoiceTestDialog.describeRemote({
        connected = true, pnp_id = "18D1:9450", hid_version = "0x011B",
        device_model = "hid_mouse", firmware_rev = "0.0.1", device_manufacturer = "zhuhai_jieli", voice_ready = true,
    }, true)
    check_eq(d_jieli.tier, "compat_hold_only", "Jieli 0x011B classified as compat_hold_only")
    check_eq(d_jieli.hands_free_supported, false, "Jieli 0x011B disables hands-free")
    check(d_jieli.capability_line:find("不支持", 1, true) ~= nil, "Jieli 0x011B clearly states single-tap unsupported")

    local d_gy3le = VoiceTestDialog.describeRemote({
        connected = true, device_model = "ZTKA-IR57", firmware_rev = "26.5", voice_ready = false,
    }, true)
    check_eq(d_gy3le.tier, "no_voice", "ZTKA-IR57 26.5 GY3LE classified as no_voice")

    -- 2. 打开实测专窗：拦截 EventServer 语音状态与文本（不误触翻页指令，不跳 AI 弹窗，布局不溢出）
    local mock_vbe = {
        isDaemonRunningFast = function() return true end,
        getStatus = function()
            return {
                connected = true,
                device_name = "Chromecast Remote",
                pnp_id = "18D1:9450",
                hid_version = "0x011B",
                device_model = "hid_mouse",
                firmware_rev = "0.0.1",
                device_manufacturer = "zhuhai_jieli",
                battery_level = 88,
                voice_ready = true,
                task_seq = 5,
                busy_task = "",
                task_ok = true,
                task_message = "语音接口连通正常！响应耗时 240 ms",
            }
        end,
        getConfig = function() return { voice_mode = "smart_toggle", voice_gain_db = 6, asr = { preset = "siliconflow" } } end,
        testASR = function() return { ok = true, async = true, task_seq = 5 } end,
    }
    local vp = PanelDialog:new{ plugin = plugin, backend = mock_vbe, active_tab = "voice" }
    UIManager_obj:show(vp)
    local vdlg = vp:openVoiceTestDialog()
    check(UIManager_obj:getNthTopWidget(1) == vdlg, "VoiceTestDialog is topmost modal")
    check(vdlg._card:getSize().h <= Theme.screenHeight(), "VoiceTestDialog card fits screen height without overflow")

    -- 通过 EventServer 推送录音状态与“下一页。”语音文本，验证被实测窗拦截展示而不触发翻页事件！
    local ev_before = #sent_events
    local test_srv_cb = tcp_servers[#tcp_servers].receiveCallback
    local function pushHTTP(path, json_body)
        test_srv_cb(string.format("POST %s HTTP/1.0\r\nContent-Length: %d\r\n\r\n%s", path, #json_body, json_body), "vtest_client")
        run_scheduled()
    end
    pushHTTP("/koreader/voice/state", '{"state":"recording","message":"正在录音…"}')
    check_eq(vdlg.live_state, "recording", "VoiceTestDialog receives live recording state")
    pushHTTP("/koreader/voice/text", '{"text":"下一页。","duration_ms":2600,"asr_ms":315}')
    check_eq(#sent_events, ev_before, "Voice command '下一页' intercepted inside VoiceTestDialog without turning book page")
    check_eq(vdlg.live_state, "ok", "VoiceTestDialog transitions to ok on voice text")
    check_eq(vdlg.history[1].text, "下一页。", "VoiceTestDialog records recognized transcript verbatim")
    check_eq(vdlg.history[1].asr_ms, 315, "VoiceTestDialog records ASR latency ms")

    -- 遥控器方向键切换焦点并按返回键关闭
    check(vdlg:onRemoteKey("right", "click") == true, "VoiceTestDialog right arrow moves button focus")
    check_eq(vdlg.cursor_idx, 2, "focus moved to Clear button")
    check(vdlg:onRemoteKey("ok", "click") == true, "OK activates Clear button")
    check_eq(#vdlg.history, 0, "history cleared via remote OK")
    check(vdlg:onRemoteKey("back", "click") == true, "Back key closes VoiceTestDialog")
    check_eq(vdlg.closed, true, "VoiceTestDialog marked closed")
    UIManager_obj:close(vp)
end)()

-- ---------------------------------------------------------------------------
-- v1.0.0: 远程输入无线小键盘图标/双开关/剪贴板防丢字 + UINav 叶子背景防崩 + 双实例设置共享回归测试
-- ---------------------------------------------------------------------------
;(function()
    local LanInput = require("kremote_lib/lan_input")
    local UINav = require("kremote_lib/ui_nav")
    local InputDialog = require("ui/widget/inputdialog")
    local InputText = require("ui/widget/inputtext")

    -- 1) 原生 TitleBar.left_button 自动替换为 lan_input.svg ImageWidget，且长按弹出说明 Toast
    local prefs = { lan_input_icon = true, lan_input_swipe = true, lan_input_confirm = false, lan_input_pin = false }
    local next_ev = nil
    local mock_inst = {
        getPref = function(_, k) return prefs[k] end,
        ensureWifiReady = function(_, cb) cb() end,
        backend = {
            startRemoteInput = function()
                return { close = function() end, poll = function() return next_ev end }
            end,
        },
    }
    LanInput.setup(mock_inst)

    local fake_old_img = { width = 24, height = 24, freed = false, free = function(s) s.freed = true end }
    local NativeWithTitleBar = InputDialog:extend{
        init = function(self, ...)
            local raw_init = InputDialog._kremote_lan_init
            InputDialog._kremote_lan_init = function(s, ...)
                raw_init(s, ...)
                if s.title_bar_left_icon then
                    local btn = { width = 24, height = 24, image = fake_old_img, horizontal_group = { "l", fake_old_img, "r" } }
                    s.title_bar = { left_button = btn }
                end
            end
            local ok, res = pcall(InputDialog.init, self, ...)
            InputDialog._kremote_lan_init = raw_init
            assert(ok, res)
            return res
        end,
    }
    local tb_dlg = NativeWithTitleBar:new{ input = "hello" }
    local lb = tb_dlg.title_bar and tb_dlg.title_bar.left_button
    check(lb and lb.image ~= fake_old_img and fake_old_img.freed == true, "replaces default icon widget and frees old one")
    check(lb.image.file and lb.image.file:find("lan_input%.svg$") ~= nil and lb.horizontal_group[2] == lb.image,
        "mounts custom lan_input.svg ImageWidget into TitleBar left_button")
    check(type(lb.hold_callback) == "function", "attaches hold_callback onto TitleBar left_button")

    -- 验证图标文件确实存在于仓库中且无 currentColor
    local svg_f = io.open(PLUGIN_DIR .. "/kremote_lib/lan_input.svg", "rb")
    check(svg_f ~= nil, "lan_input.svg exists in kremote_lib")
    local svg_raw = svg_f:read("*a")
    svg_f:close()
    check(svg_raw:find("viewBox=\"0 0 24 24\"", 1, true) ~= nil and svg_raw:find("currentColor", 1, true) == nil,
        "lan_input.svg uses explicit ink color for KOReader NanoSVG/MuPDF")

    -- 验证 lan_input_icon = false 时，原生输入框和 KRemote 编辑器均不注入图标/按钮
    prefs.lan_input_icon = false
    local dlg_no_icon = InputDialog:new{ input = "abc" }
    check(dlg_no_icon.title_bar_left_icon == nil and dlg_no_icon._kremote_lan_button == nil,
        "lan_input_icon=false disables title bar icon injection")
    prefs.lan_input_icon = true
    local dlg_with_icon = InputDialog:new{ input = "abc" }
    check_eq(dlg_with_icon.title_bar_left_icon, "kremote_lan_input", "lan_input_icon=true injects wireless keyboard marker")
    -- 触发长按提示回调不报错并显示说明 Toast
    dlg_with_icon.title_bar_left_icon_hold_callback()
    local top_w = UIManager_obj:getNthTopWidget(1)
    check(top_w and top_w.toast == true, "long-pressing remote input icon shows explanatory toast")
    VoiceInject.clearToast()

    -- 验证 lan_input_swipe = false 时，右滑手势透传给原生 onSwipeTextBox 而不弹远程输入
    prefs.lan_input_swipe = false
    local box_sw = { text = "hello", charpos = 2, addChars = function() end }
    check_eq(InputText.onSwipeTextBox(box_sw, nil, { direction = "east" }), "original swipe",
        "lan_input_swipe=false preserves native east swipe inside InputText")
    prefs.lan_input_swipe = true

    -- 2) 验证 replace 模式下光标 charpos 移动仍可正常写入；密码字段目标失效时绝不进剪贴板
    local rep_dlg = InputDialog:new{ input = "原文" }
    UIManager_obj:show(rep_dlg)
    local rep_box = rep_dlg._input_widget
    rep_box.text, rep_box.charpos = "原文", 1
    rep_box.setText = function(self, t) self.text = t end
    next_ev = nil
    rep_dlg.title_bar_left_icon_tap_callback()
    -- 模拟等待期间光标位置发生了轻微变化，但文字未变
    rep_box.charpos = 3
    next_ev = { state = "received", text = "整段新内容", mode = "replace" }
    run_scheduled()
    check_eq(rep_box.text, "整段新内容", "replace mode succeeds even when cursor charpos shifted")

    -- 普通输入框在等待期间目标文本发生改变后收到文字：弹出剪贴板挽救对话框，确认后写入剪贴板不丢字
    mock_clipboard = "old-clip"
    next_ev = nil
    rep_dlg.title_bar_left_icon_tap_callback()
    rep_box.text = "手动修改过"
    next_ev = { state = "received", text = "长段读书笔记不丢失", mode = "replace" }
    run_scheduled()
    local salvage_dlg = UIManager_obj:getNthTopWidget(1)
    check(salvage_dlg and salvage_dlg.title == "远程输入未自动填入", "non-secret field shift offers clipboard salvage dialog")
    salvage_dlg:accept()
    VoiceInject.clearToast()
    check_eq(mock_clipboard, "长段读书笔记不丢失", "accepting salvage copies received text to clipboard")

    -- 密码框目标内容被篡改后收到密文：绝不提供剪贴板复制、绝不写入剪贴板
    mock_clipboard = "safe-old"
    rep_box.text, rep_box.is_password_type = "old-secret", true
    next_ev = nil
    rep_dlg.title_bar_left_icon_tap_callback()
    rep_box.text = "changed-secret"
    next_ev = { state = "received", text = "sk-do-not-leak", mode = "replace" }
    run_scheduled()
    local err_dlg = UIManager_obj:getNthTopWidget(1)
    check(err_dlg and err_dlg.title == "远程输入", "secret field shows plain error without clipboard salvage")
    err_dlg:onDismissChoice()
    check_eq(mock_clipboard, "safe-old", "secret content never touches clipboard")
    UIManager_obj:close(rep_dlg)
    LanInput.setup(plugin)

    -- 3) UINav 非全屏弹窗包含带 background 的无子元素可点击叶子节点时，按方向键不崩溃
    local leaf_btn = InputContainer:new{
        background = 0xE0,
        dimen = Geom:new{ x = 200, y = 400, w = 180, h = 48 },
        callback = function() end,
    }
    local floating_sheet = InputContainer:new{
        dimen = Geom:new{ x = 100, y = 300, w = 500, h = 400 },
        FrameContainer:new{
            background = 0xFF,
            dimen = Geom:new{ x = 100, y = 300, w = 500, h = 400 },
            leaf_btn,
        },
    }
    UIManager_obj._window_stack = { { widget = floating_sheet } }
    UINav.setEnabled(true)
    local ok_nav, nav_res = pcall(UINav.handleRemoteKey, floating_sheet, "down", "click")
    check(ok_nav and nav_res == true, "UINav handles non-fullscreen popup with opaque interactive leaf without nil global crash")
    UINav.clearPointer()
    UIManager_obj._window_stack = {}

    -- 4) 双实例（书架 FileManager + 阅读器 ReaderUI）共享同一份 LuaSettings，退出时不回滚用户修改
    local LuaSettings = require("luasettings")
    local orig_open = LuaSettings.open
    local disk_file = {}
    LuaSettings.open = function()
        -- 模拟真实 KOReader：每次 LuaSettings:open 从磁盘生成独立内存表，flush() 时整表覆盖回磁盘
        local mem = {}
        for k, v in pairs(disk_file) do mem[k] = v end
        return {
            readSetting = function(_, k) return mem[k] end,
            saveSetting = function(_, k, v) mem[k] = v end,
            flush = function()
                disk_file = {}
                for k, v in pairs(mem) do disk_file[k] = v end
            end,
        }
    end
    local DataStorage = require("datastorage")
    local orig_get_dir = DataStorage.getSettingsDir
    DataStorage.getSettingsDir = function() return "/tmp/kremote_shared_settings_test" end

    local fm_inst = KRemote:new{ backend = mock_backend }
    fm_inst:init()
    check_eq(fm_inst:getPref("ai_font_size"), 21, "FM instance loads default ai_font_size=21")

    local reader_inst = KRemote:new{ backend = mock_backend }
    reader_inst:init()
    reader_inst:setPref("ai_font_size", 26)
    reader_inst:setPref("lan_input_swipe", false)
    reader_inst:onCloseWidget()

    -- 用户退回书架并退出 KOReader，触发底层书架实例 onExit() -> settings:flush()
    fm_inst.backend = { isDaemonRunningFast = function() return false end }
    fm_inst:onExit()
    fm_inst:onCloseWidget()
    check_eq(disk_file.ai_font_size, 26, "FM onExit flush preserves ReaderUI ai_font_size=26 without rollback")
    check_eq(disk_file.lan_input_swipe, false, "FM onExit flush preserves ReaderUI lan_input_swipe=false")

    DataStorage.getSettingsDir = orig_get_dir
    LuaSettings.open = orig_open
end)()

-- ---------------------------------------------------------------------------
-- 国内更新与开源字体多镜像下载源配置、校验与长按交互验证
-- ---------------------------------------------------------------------------
;(function()
    local UpdateSource = require("kremote_lib/update_source")
    local function top() return UIManager_obj:getNthTopWidget(1) end

    local m1, err1 = Backend.normalizeCustomMirror("gh-proxy.org")
    check(m1 == "https://gh-proxy.org/" and err1 == nil, "normalize bare host to https mirror with trailing slash")
    local m2, err2 = Backend.normalizeCustomMirror("http://insecure.example.com")
    check(m2 == nil and err2 ~= nil, "reject plain http mirror")
    local m3, err3 = Backend.normalizeCustomMirror("https://user:pass@mirror.example.com/")
    check(m3 == nil and err3 ~= nil, "reject credentials in mirror URL")

    local p1 = Backend.validateUpdateProxy("socks5://127.0.0.1:1080")
    check_eq(p1, "socks5://127.0.0.1:1080", "accept socks5 proxy")
    local p2 = Backend.validateUpdateProxy("ftp://127.0.0.1:21")
    check_eq(p2, nil, "reject unsupported proxy scheme")

    local tmp_dir = os.tmpname()
    os.remove(tmp_dir)
    os.execute("mkdir -p '" .. tmp_dir .. "'")
    local real_be = Backend:new{ plugin_dir = PLUGIN_DIR, data_dir = tmp_dir }
    check_eq(real_be:getUpdateConfig().source, "auto", "default update source is auto")
    check_eq(real_be:updateSourceLabel(), "自动加速", "default update source label")

    local panel = PanelDialog:new{ backend = real_be }
    UIManager_obj:show(panel)
    panel:paintTo(mock_bb, 0, 0)
    local cells = collectTapCells(panel)
    check(cells.check_update and type(cells.check_update.onHoldKRemoteCell) == "function",
        "check_update pill button supports long-press hold gesture")
    cells.check_update:onHoldKRemoteCell()
    check(top().title == "更新与字体下载源", "long-press check_update opens update source picker")
    check_eq(#top().options, #Backend.UPDATE_SOURCES, "update source picker hides network proxy option when kproxy is not installed")
    top():activateOption(2) -- GHProxy 主线加速
    check_eq(real_be:getUpdateConfig().source, "ghproxy_org", "persisted selected mirror to update.json")
    check_eq(real_be:updateSourceLabel(), "GHProxy 主线", "updated short label for selected mirror")

    real_be:saveUpdateConfig({ source = "direct", custom_mirror = "", proxy_url = "http://127.0.0.1:7890" })
    check_eq(real_be:updateSourceLabel(), "官方直连", "proxy tag hidden in label when kproxy is not installed")

    package.loaded.pluginloader = { enabled_plugins = { { name = "kproxy" } } }
    check_eq(real_be:updateSourceLabel(), "官方直连 + 代理", "label reflects direct route plus proxy when kproxy is installed")
    check(UpdateSource.label(real_be):find("代理", 1, true) ~= nil, "UpdateSource helper matches backend label when kproxy is installed")
    cells.check_update:onHoldKRemoteCell()
    check_eq(#top().options, #Backend.UPDATE_SOURCES + 1, "update source picker shows network proxy option when kproxy is installed")
    top():close()
    package.loaded.pluginloader = nil

    panel:onClose()
    os.execute("rm -rf '" .. tmp_dir .. "'")
end)()

-- ---------------------------------------------------------------------------
-- 回归验证 1：ReaderMenu 顶部菜单纯动作图标（filemanager 返回书架）横向不误触发退出，可安全跨越直达最右侧三道杠（main）
-- ---------------------------------------------------------------------------
;(function()
    local UINav = require("kremote_lib/ui_nav")
    local Geom = require("ui/geometry")
    local reader_inst = (package.loaded["apps/reader/readerui"] and package.loaded["apps/reader/readerui"].instance) or {}
    local exited_book = 0
    local switched_tabs = {}
    local painted_borders = 0
    local item_search = { id = "search_item", onTapSelect = function() return true end }
    local item_main = { id = "main_item", onTapSelect = function() return true end }
    local icon_qs = { id = "icon_qs", dimen = Geom:new{ x = 0, y = 0, w = 80, h = 64 } }
    local icon_search = { id = "icon_search", dimen = Geom:new{ x = 80, y = 0, w = 80, h = 64 } }
    local icon_fm = { id = "icon_fm", dimen = Geom:new{ x = 160, y = 0, w = 80, h = 64 } }
    local icon_main = { id = "icon_main", dimen = Geom:new{ x = 240, y = 0, w = 80, h = 64 } }

    local reader_tm
    reader_tm = {
        cur_tab = 4, -- 上次停在最右侧三道杠 main
        page = 1,
        page_num = 1,
        selected = { x = 4, y = 1 },
        dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 520 },
        bar = {
            dimen = Geom:new{ x = 0, y = 0, w = 1072, h = 64 },
            icon_widgets = { icon_qs, icon_search, icon_fm, icon_main },
        },
        tab_item_table = {
            { icon = "quicksettings", remember = false, panel = function() return {} end },
            { icon = "appbar.search", item_search },
            {
                icon = "appbar.filebrowser",
                remember = false,
                callback = function()
                    exited_book = exited_book + 1
                    UIManager_obj._window_stack = { { widget = reader_inst } }
                end,
            },
            { icon = "appbar.menu", item_main },
        },
        item_table_stack = {},
        layout = {
            { icon_qs, icon_search, icon_fm, icon_main },
            { [4] = item_main },
        },
        moveFocusTo = function(self, x, y)
            self.selected = { x = x, y = y }
            return true
        end,
        switchMenuTab = function(self, next_tab)
            table.insert(switched_tabs, next_tab)
            local tab = self.tab_item_table[next_tab]
            if tab and tab.callback then
                tab.callback()
                return
            end
            self.cur_tab = next_tab
            self.item_table = tab
            if tab and tab.panel then
                self.layout = { self.bar.icon_widgets }
            else
                self.layout = {
                    self.bar.icon_widgets,
                    { [next_tab] = tab[1] },
                }
            end
            self.selected = { x = next_tab, y = 1 }
        end,
        backToUpperMenu = function() end,
        closeMenu = function()
            UIManager_obj._window_stack = { { widget = reader_inst } }
        end,
    }
    for idx, ic in ipairs(reader_tm.bar.icon_widgets) do
        ic.callback = function() reader_tm:switchMenuTab(idx) end
    end

    local container = { reader_tm, paintTo = function() end }
    local test_bb = {
        darkenRect = function() end,
        paintBorder = function() painted_borders = painted_borders + 1 end,
    }

    -- 场景 A：刚唤出顶部菜单（停在最右侧 [4] 三道杠 main，尚未按过方向键），按 ← 向左切标签：
    -- 焦点必须安全停驻在 [3] filemanager 图标并绘制浅色高亮，绝不能直接触发关书退出！
    UIManager_obj._window_stack = { { widget = reader_inst }, { widget = container } }
    check(UINav.handleRemoteKey(container, "left", "click") == true, "TouchMenu Left from rightmost main tab handled")
    check_eq(exited_book, 0, "Left onto action-only filemanager tab MUST NOT exit book automatically")
    check_eq(reader_tm.selected.x, 3, "Focus parked on filemanager icon (x=3)")
    check_eq(reader_tm.cur_tab, 4, "Underlying visible menu body remains on main tab while parked on action icon")
    container:paintTo(test_bb, 0, 0)
    check(painted_borders >= 1, "Parked action-only tab renders subtle tab highlight border")

    -- 继续按 ←：从 [3] filemanager 丝滑跨过切到 [2] search
    check(UINav.handleRemoteKey(container, "left", "click") == true, "Second Left crosses filemanager to search tab")
    check_eq(exited_book, 0, "Crossing filemanager leftward does not exit book")
    check_eq(reader_tm.cur_tab, 2, "Switched cleanly to search tab (2)")
    painted_borders = 0
    container:paintTo(test_bb, 0, 0)
    check_eq(painted_borders, 0, "Parked tab highlight cleared once switched to normal tab")

    -- 场景 B：从 [2] search 按 → 向右前往最右侧 [4] 三道杠 main：
    -- 第 1 下 → 停驻在 [3] filemanager（不退书），第 2 下 → 稳稳抵达并打开 [4] 三道杠 main！
    check(UINav.handleRemoteKey(container, "right", "click") == true, "Right from search parks on filemanager")
    check_eq(exited_book, 0, "Right onto filemanager does not exit book")
    check_eq(reader_tm.selected.x, 3, "Focus parked on filemanager (3) on rightward traversal")
    check(UINav.handleRemoteKey(container, "right", "click") == true, "Second Right reaches rightmost three-bar main menu")
    check_eq(exited_book, 0, "Reaching rightmost three-bar menu never exits book")
    check_eq(reader_tm.cur_tab, 4, "Successfully opened rightmost three-bar main menu (4)")

    -- 场景 C：停在 [3] filemanager 时按 ↓ 进入当前可见子菜单列表；退回顶栏再停到 [3] 按 OK 才真正执行退出书籍返回书架
    check(UINav.handleRemoteKey(container, "left", "click") == true, "Park on filemanager again")
    check(UINav.handleRemoteKey(container, "down", "click") == true, "Down from parked action icon enters visible submenu list")
    check_eq(reader_tm.selected.y, 2, "Entered row 2 of currently open main tab")
    check(UINav.handleRemoteKey(container, "up", "click") == true, "Up returns to top tab bar")
    check(UINav.handleRemoteKey(container, "left", "click") == true, "Park on filemanager for explicit OK")
    check_eq(exited_book, 0, "Still has not exited before explicit OK")
    check(UINav.handleRemoteKey(container, "ok", "click") == true, "Explicit OK on filemanager icon executes callback")
    check_eq(exited_book, 1, "Explicit OK on filemanager exited book to file browser exactly once")
end)()

-- ---------------------------------------------------------------------------
-- 回归验证 2：Kindle 遥控操作防 10 分钟原生 powerd 锁屏保活（事件驱动 + 15s 节流 + 避开 bt/state 与 KeepAlive）
-- ---------------------------------------------------------------------------
;(function()
    local EventServer = require("kremote_lib/event_server")
    local Device_mod = require("device")
    local fake_now = 1000
    local t1_resets = 0
    local powerd_state = "active"
    local orig_is_kindle = Device_mod.isKindle
    local orig_get_powerd = Device_mod.getPowerDevice
    local orig_ps = package.loaded["pluginshare"]

    local mock_powerd = {
        resetT1Timeout = function() t1_resets = t1_resets + 1 end,
        getPowerdState = function() return powerd_state end,
    }
    Device_mod.isKindle = function() return true end
    Device_mod.getPowerDevice = function() return mock_powerd end
    package.loaded["pluginshare"] = { keepalive = false }

    EventServer.stop()
    EventServer.start(function() return { no_input_mode = "ai_chat", voice_commands = true } end)
    EventServer._setClockForTest(function() return fake_now end)
    local cb = tcp_servers[#tcp_servers].receiveCallback
    local dummy_client = { send = function() end, close = function() end }
    UIManager_obj._window_stack = {}

    -- 1) 后台蓝牙连接状态推送绝不喂 t1（保证放下遥控器后能正常休眠）
    local bt_body = '{"connected":true,"address":"47:54:51:4C:B0:77","name":"Chromecast Remote"}'
    cb("POST /koreader/bt/state HTTP/1.0\r\nContent-Length: " .. #bt_body .. "\r\n\r\n" .. bt_body, dummy_client)
    check_eq(t1_resets, 0, "Background BT state push must NOT reset Kindle t1 sleep timer")

    -- 2) 遥控翻页立即喂一次 Kindle powerd:resetT1Timeout()（即使 PW6 isCharging 滞留为 1 也不再 10 分钟黑屏）
    cb("GET /koreader/event/GotoViewRel/1?key=right%3Aclick HTTP/1.0\r\n\r\n", dummy_client)
    check_eq(t1_resets, 1, "Remote page turn resets Kindle t1 sleep timer immediately")

    -- 3) 15 秒内高频按键严格节流，不重复刷 LIPC
    fake_now = 1008
    cb("GET /koreader/event/GotoViewRel/1?key=right%3Aclick HTTP/1.0\r\n\r\n", dummy_client)
    check_eq(t1_resets, 1, "Rapid remote keys within 15s are throttled to avoid LIPC spam")

    -- 4) 超过 15 秒后继续语音/按键/AI 流式回答，再次重置 t1
    fake_now = 1016
    local rec_body = '{"state":"recording","message":"正在录音…"}'
    cb("POST /koreader/voice/state HTTP/1.0\r\nContent-Length: " .. #rec_body .. "\r\n\r\n" .. rec_body, dummy_client)
    check_eq(t1_resets, 2, "Voice recording after 15s interval resets Kindle t1 timer again")

    -- 5) 开启 KeepAlive 或已处于 screenSaver 时严格跳过，避免与 powerd 状态冲突
    fake_now = 1040
    package.loaded["pluginshare"].keepalive = true
    cb("GET /koreader/event/ShowMenu?key=ok%3Aclick HTTP/1.0\r\n\r\n", dummy_client)
    check_eq(t1_resets, 2, "Skips t1 reset when KeepAlive plugin is active")

    package.loaded["pluginshare"].keepalive = false
    powerd_state = "screenSaver"
    cb("GET /koreader/event/ShowMenu?key=ok%3Aclick HTTP/1.0\r\n\r\n", dummy_client)
    check_eq(t1_resets, 2, "Skips t1 reset when Kindle powerd is already in screenSaver")

    EventServer._setClockForTest(nil)
    Device_mod.isKindle = orig_is_kindle
    Device_mod.getPowerDevice = orig_get_powerd
    package.loaded["pluginshare"] = orig_ps
    run_scheduled()
end)()

UIManager_obj._window_stack = {}

print(string.format("All %d Lua UI & layout assertions passed!", passed))
