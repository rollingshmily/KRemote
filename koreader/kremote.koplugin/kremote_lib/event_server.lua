local Event = require("ui/event")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local util = require("util")

local VoiceInject = require("kremote_lib/voice_inject")
local AIChat = require("kremote_lib/ai_chat")
local CursorNav = require("kremote_lib/cursor_nav")
local DispatcherBridge = require("kremote_lib/dispatcher_bridge")
local UINav = require("kremote_lib/ui_nav")

local unpack = table.unpack or unpack

local ok_json, json = pcall(require, "rapidjson")
if not ok_json then
    ok_json, json = pcall(require, "json")
    if not ok_json then
        json = nil
    end
end

local ok_sock, socket = pcall(require, "socket")

local M = {
    HOST = "127.0.0.1",
    PORT = 8766,
}

local server
local get_prefs_fn
local bt_state_listener_fn
local recognizing_reader
local recording_toast
local pending_buffers = {}
local pending_count = 0

local KINDLE_T1_RESET_INTERVAL_S = 15
local last_kindle_t1_reset_at = -1e9
local clock_fn

local function nowMonotonicSeconds()
    if type(clock_fn) == "function" then
        return clock_fn()
    end
    if ok_sock and type(socket) == "table" and type(socket.gettime) == "function" then
        local ok, t = pcall(socket.gettime)
        if ok and type(t) == "number" then
            return t
        end
    end
    return os.time()
end

-- Remote buttons and voice arrive over localhost HTTP rather than /dev/input/event*,
-- so Kindle's stock powerd never sees touchscreen evdev activity. When powerd reports
-- isCharging=1 (while plugged in, or when PW6 sticks isCharging=1 on battery),
-- KOReader's AutoSuspend skips its 4-minute t1 reset task and powerd forcibly enters
-- screensaver after 10 minutes of remote-only use. Event-driven throttled t1 resets
-- keep Kindle awake during active remote interaction without any background timer loop.
local function keepKindleAwakeOnRemoteActivity()
    local ok_dev, Device = pcall(require, "device")
    if not ok_dev or type(Device) ~= "table" or type(Device.isKindle) ~= "function" or not Device:isKindle() then
        return false
    end
    local ok_ps, PluginShare = pcall(require, "pluginshare")
    if ok_ps and type(PluginShare) == "table" and PluginShare.keepalive then
        return false
    end
    local now = nowMonotonicSeconds()
    if (now - last_kindle_t1_reset_at) < KINDLE_T1_RESET_INTERVAL_S then
        return false
    end
    if type(Device.getPowerDevice) ~= "function" then
        return false
    end
    local ok_pd, powerd = pcall(Device.getPowerDevice, Device)
    if not ok_pd or type(powerd) ~= "table" or type(powerd.resetT1Timeout) ~= "function" then
        return false
    end
    if type(powerd.getPowerdState) == "function" then
        local ok_st, st = pcall(powerd.getPowerdState, powerd)
        if ok_st and (st == "screenSaver" or st == "suspended") then
            return false
        end
    end
    last_kindle_t1_reset_at = now
    pcall(powerd.resetT1Timeout, powerd)
    return true
end

local function clearPending(client)
    if client and pending_buffers[client] ~= nil then
        pending_buffers[client] = nil
        pending_count = math.max(0, pending_count - 1)
    end
end

local function savePending(client, buf)
    if not client then
        return
    end
    if pending_buffers[client] == nil then
        if pending_count >= 8 then
            pending_buffers = {}
            pending_count = 0
        end
        pending_count = pending_count + 1
    end
    pending_buffers[client] = buf
end

local function cleanJsonValue(v)
    local tv = type(v)
    if tv == "userdata" or tv == "cdata" or (json and json.null ~= nil and v == json.null) then
        return nil
    end
    if tv == "table" then
        for k, child in pairs(v) do
            local cleaned = cleanJsonValue(child)
            if cleaned == nil then
                v[k] = nil
            else
                v[k] = cleaned
            end
        end
    end
    return v
end

local function decodeJSON(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end
    if json and type(json.decode) == "function" then
        local ok, val = pcall(json.decode, raw)
        if ok then
            val = cleanJsonValue(val)
            if type(val) == "table" then
                return val
            end
        end
    end

    local out = {}
    local len = #raw
    local i = 1
    local function skipWS(pos)
        while pos <= len and raw:sub(pos, pos):match("%s") do
            pos = pos + 1
        end
        return pos
    end
    local function parseString(pos)
        if raw:sub(pos, pos) ~= '"' then
            return nil, pos
        end
        pos = pos + 1
        local chunks = {}
        while pos <= len do
            local ch = raw:sub(pos, pos)
            if ch == '"' then
                return table.concat(chunks), pos + 1
            elseif ch == '\\' then
                pos = pos + 1
                local esc = raw:sub(pos, pos)
                if esc == '"' or esc == '\\' or esc == '/' then
                    chunks[#chunks + 1] = esc
                elseif esc == 'n' then
                    chunks[#chunks + 1] = "\n"
                elseif esc == 'r' then
                    chunks[#chunks + 1] = "\r"
                elseif esc == 't' then
                    chunks[#chunks + 1] = "\t"
                elseif esc ~= '' then
                    chunks[#chunks + 1] = esc
                end
                pos = pos + 1
            else
                chunks[#chunks + 1] = ch
                pos = pos + 1
            end
        end
        return nil, pos
    end

    while i <= len do
        if raw:sub(i, i) == '"' then
            local k, after_k = parseString(i)
            if k then
                local colon = skipWS(after_k)
                if raw:sub(colon, colon) == ':' then
                    local val_pos = skipWS(colon + 1)
                    local vch = raw:sub(val_pos, val_pos)
                    if vch == '"' then
                        local val, after_v = parseString(val_pos)
                        if val ~= nil then
                            out[k] = val
                            i = after_v
                        else
                            i = after_k
                        end
                    elseif raw:sub(val_pos, val_pos + 3) == "true" then
                        out[k] = true
                        i = val_pos + 4
                    elseif raw:sub(val_pos, val_pos + 4) == "false" then
                        out[k] = false
                        i = val_pos + 5
                    else
                        local num_s = raw:match("^(%-?%d+%.?%d*)", val_pos)
                        if num_s then
                            out[k] = tonumber(num_s)
                            i = val_pos + #num_s
                        else
                            i = after_k
                        end
                    end
                else
                    i = after_k
                end
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return next(out) and out or nil
end

local function parseArgs(uri)
    local args, n = {}, 0
    local i, len = 1, #uri
    while i <= len do
        local c = uri:sub(i, i)
        if c == "/" then
            i = i + 1
        elseif c == '"' or c == "'" then
            local close = uri:find(c, i + 1, true) or len + 1
            n = n + 1
            args[n] = uri:sub(i + 1, close - 1)
            i = close + 1
        else
            local stop = uri:find("/", i, true) or len + 1
            local text = uri:sub(i, stop - 1)
            n = n + 1
            if text == "true" then
                args[n] = true
            elseif text == "false" then
                args[n] = false
            elseif text == "nil" then
                args[n] = nil
            else
                args[n] = tonumber(text) or text
            end
            i = stop + 1
        end
    end
    return args, n
end

local function closeNotifications()
    local shown = {}
    local n = 1
    local widget = UIManager:getNthTopWidget(n)
    while widget do
        if getmetatable(widget) == Notification then
            table.insert(shown, widget)
        end
        n = n + 1
        widget = UIManager:getNthTopWidget(n)
    end
    for _, notification in ipairs(shown) do
        UIManager:close(notification)
    end
end

local function getTopNonToastWidget()
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and not w.toast then
            return w
        end
    end
    return nil
end

local function parseKeySlot(raw_key)
    if type(raw_key) ~= "string" or raw_key == "" then
        return nil, nil
    end
    local decoded = raw_key:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
    local btn, ges = decoded:match("^([^:]+):(.+)$")
    return btn, ges
end

local function shouldInterceptModalOrCursor()
    local top = getTopNonToastWidget()
    if top and (type(top.onRemoteKey) == "function" or CursorNav.isWeinkThoughtPopup(top)) then
        return true
    end
    if CursorNav.isActive() then
        return true
    end
    if top and UINav.shouldIntercept(top) then
        return true
    end
    return false
end

local function tryInterceptRemoteKey(btn, gesture)
    if not btn or btn == "" then
        return false
    end
    local top = getTopNonToastWidget()
    if top and type(top.onRemoteKey) == "function" then
        if top:onRemoteKey(btn, gesture or "click") then
            return true
        end
    end
    if top and CursorNav.isWeinkThoughtPopup(top) then
        if CursorNav.handleWeinkPopupKey(top, btn, gesture or "click") then
            return true
        end
    end
    if CursorNav.isActive() and CursorNav.onRemoteKey(btn, gesture or "click") then
        return true
    end
    if top and UINav.handleRemoteKey(top, btn, gesture or "click") then
        return true
    end
    return false
end

local function isMainHostWidget(w)
    if not w then
        return true
    end
    local ReaderUI = package.loaded["apps/reader/readerui"]
    if ReaderUI and w == ReaderUI.instance then
        return true
    end
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager and w == FileManager.instance then
        return true
    end
    return false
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

local function isWidgetInWindowStack(target)
    if not target then
        return false
    end
    if type(UIManager.isWidgetShown) == "function" then
        local ok, shown = pcall(UIManager.isWidgetShown, UIManager, target)
        if ok then
            return shown == true
        end
    end
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        if stack[i] and stack[i].widget == target then
            return true
        end
    end
    return false
end

local function closeTouchMenuSafely(container, menu)
    if menu and type(menu.closeMenu) == "function" then
        pcall(menu.closeMenu, menu)
    end
    -- 兜底防僵尸菜单：若 ReaderMenu.menu_container 曾被意外置空导致 close_callback 空返回，
    -- 强制直接从 UIManager 窗口栈移除该容器，杜绝菜单锁死屏幕！
    if container and isWidgetInWindowStack(container) then
        pcall(UIManager.close, UIManager, container)
    end
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local rui = ReaderUI and ReaderUI.instance
    if rui and type(rui.handleEvent) == "function" then
        pcall(rui.handleEvent, rui, Event:new("CloseConfigMenu"))
    end
    UIManager:setDirty(nil, "ui")
end

local function findOpenMenuContainerOnStack()
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and not w.toast then
            local tm = extractTouchMenu(w)
            if tm then
                return w, tm
            end
        end
    end
    return nil, nil
end

-- 精准向目标窗口派发事件并返回真实消费结果：
-- KOReader 原生 UIManager:sendEvent() 始终返回 nil（不返回 boolean），
-- 若将其返回值当作 handled 判定，会在子窗口消费 Back 并关闭自己后误向刚刚露出的下层窗口补射 Close，造成连杀退出！
local function dispatchEventToTopWidget(target, ev)
    if type(target) == "table" and type(target.handleEvent) == "function" then
        local ok, handled = pcall(target.handleEvent, target, ev)
        if ok and handled then
            return true
        end
        if getTopNonToastWidget() ~= target then
            return true
        end
        if type(target.active_widgets) == "table" then
            for _, aw in ipairs(target.active_widgets) do
                if type(aw) == "table" and type(aw.handleEvent) == "function" then
                    local ok_aw, h_aw = pcall(aw.handleEvent, aw, ev)
                    if ok_aw and h_aw then
                        return true
                    end
                    if getTopNonToastWidget() ~= target then
                        return true
                    end
                end
            end
        end
        return false
    end
    local ok, res = pcall(UIManager.sendEvent, UIManager, ev)
    if ok and res then
        return true
    end
    if target and getTopNonToastWidget() ~= target then
        return true
    end
    return false
end

local function closeSingleWidgetSafely(target)
    if not target or isMainHostWidget(target) then
        return
    end
    if type(target.onClose) == "function" then
        pcall(target.onClose, target)
    elseif type(target.close) == "function" then
        pcall(target.close, target)
    elseif type(target.handleEvent) == "function" then
        pcall(target.handleEvent, target, Event:new("Close"))
    end
    -- 只清理这唯一的 target 本身，绝不向已暴露的下层窗口发送 Close！
    if isWidgetInWindowStack(target) then
        pcall(UIManager.close, UIManager, target)
    end
end

-- ReaderMenu does not suppress reentry. A second press closes the existing
-- menu; opening a menu behind a modal can strand the underlying reader.
local function toggleMainMenu(top, spec)
    local container, menu = findOpenMenuContainerOnStack()
    if menu then
        closeTouchMenuSafely(container, menu)
    elseif top and top.name == "homescreen" and top.covers_fullscreen then
        -- SimpleUI overlays the file manager. Its Menu key uses the tap
        -- handler, which is disabled when touch activation is swipe-only.
        local fm = package.loaded["apps/filemanager/filemanager"]
        local bar = fm and fm.instance and fm.instance.menu
        if type(top.onScreenOpenMenu) == "function" and not (bar and bar.activation_menu == "swipe") then
            top:onScreenOpenMenu()
        elseif bar and type(bar.onShowMenu) == "function" then
            bar:onShowMenu()
        end
    elseif isMainHostWidget(top) then
        if spec then
            DispatcherBridge.executeSpec(spec)
        else
            UIManager:sendEvent(Event:new("ShowMenu"))
        end
    end
end

local function dispatchRemoteAction(args, n, btn, gesture)
    local action = args[1]
    local top = getTopNonToastWidget()

    -- Dedicated KRemote cursor toggle & AI/voice shortcuts execute before modal interception
    if action == "KRemoteToggleCursor" then
        CursorNav.toggleCursor()
        return
    elseif action == "KRemoteVoiceAI" then
        AIChat.ask("")
        return
    elseif action == "KRemoteAIExplainPage" then
        AIChat.explainCurrentPage()
        return
    elseif action == "KRemoteAIRecap" then
        AIChat.bookRecap()
        return
    elseif action == "KRemoteAIXRay" then
        AIChat.bookXRay()
        return
    elseif action == "KRemoteAIAnnotations" then
        AIChat.analyzeHighlights()
        return
    elseif action == "KRemoteVoicePrompt" then
        VoiceInject.openQuickNoteDialog("")
        return
    end

    -- 优先拦截非阅读界面（书架/菜单/SimpleUI/弹窗）、微信想法弹窗与选词光标态的方向键与 OK/返回键，
    -- 确保默认映射在方向上/下的想法切换绝不干扰书架、菜单或弹窗中的上下导航！
    if tryInterceptRemoteKey(btn, gesture) then
        return
    end

    if action == "KRemoteNextHighlight" then
        CursorNav.stepHighlight(1)
        return
    elseif action == "KRemotePrevHighlight" then
        CursorNav.stepHighlight(-1)
        return
    elseif action == "KRemoteInspectHighlight" then
        CursorNav.inspectFocusedHighlight()
        return
    end

    if type(action) == "string" and DispatcherBridge.isDispatcherSpec(action) then
        DispatcherBridge.executeSpec(action)
        return
    end

    if action == "ShowMenu" then
        toggleMainMenu(top)
        return
    end

    if action == "Back" then
        local top_menu = extractTouchMenu(top)
        if top_menu then
            if type(top_menu.item_table_stack) == "table" and #top_menu.item_table_stack > 0 then
                pcall(top_menu.backToUpperMenu, top_menu, true)
                return
            end
            closeTouchMenuSafely(top, top_menu)
            return
        end

        -- 在书籍阅读正文界面（无弹窗/菜单/选词/划线聚焦）按遥控返回键：
        -- 直接关闭当前书籍返回书架（Home），避免 KOReader 默认 ReaderBack 弹出
        -- 「位置历史记录为空」→ 再按弹出「退出 KOReader？」的反直觉体验。
        local ReaderUI = package.loaded["apps/reader/readerui"]
        if ReaderUI and top and top == ReaderUI.instance then
            if top.link and type(top.link.isPageLinkSelected) == "function" then
                local ok_sel, selected = pcall(top.link.isPageLinkSelected, top.link)
                if ok_sel and selected then
                    pcall(top.link.clearSelectedPageLink, top.link, true)
                    return
                end
            end
            UIManager:sendEvent(Event:new("Home"))
            return
        end

        if top then
            -- 对 ConfirmBox 等标准模态弹窗（modal=true 且无自定义 onBack，仅有 onClose）：
            -- 按返回键必须 100% 立即取消并关闭弹窗（绝不因内部 ButtonTable 消费/忽略 Back 导致关不掉！）
            if top.modal == true and type(top.onBack) ~= "function" and type(top.onClose) == "function" and not isMainHostWidget(top) then
                closeSingleWidgetSafely(top)
                return
            end
            -- Weink Home owns its mounted tabs. Sending Back through its tree
            -- lets Profile:onBack close an embedded page still used by Home:paintTo.
            local WeinkHome = package.loaded["weink.ui.home"]
            if WeinkHome and getmetatable(top) == WeinkHome then
                top:onClose()
                return
            end
            local repaint_home = top.covers_fullscreen and top.name == "homescreen"
            local handled = dispatchEventToTopWidget(top, Event:new("Back"))
            if not handled and getTopNonToastWidget() == top and not isMainHostWidget(top) then
                closeSingleWidgetSafely(top)
            end
            if repaint_home and not isWidgetInWindowStack(top) and getTopNonToastWidget() then
                UIManager:setDirty("all", "ui")
            end
        else
            UIManager:sendEvent(Event:new("Back"))
        end
        return
    end

    if action == "GotoViewRel" and n == 2 and type(args[2]) == "number" then
        local delta = args[2]
        if top then
            if type(top.onRemotePageTurn) == "function" then
                top:onRemotePageTurn(delta)
                return
            end
            if CursorNav.isWeinkThoughtPopup(top) then
                CursorNav.handleWeinkPopupKey(top, delta > 0 and "down" or "up", "click")
                return
            end
            if type(top.turnPage) == "function" then
                top:turnPage(delta > 0 and 1 or -1)
                return
            end
        end
        local ReaderUI = package.loaded["apps/reader/readerui"]
        if top and (not ReaderUI or top ~= ReaderUI.instance) and type(top.handleEvent) == "function" then
            local name = delta > 0 and "NextPage" or "PrevPage"
            local all_ok = true
            for _ = 1, math.abs(delta) do
                if not top:handleEvent(Event:new(name)) then
                    all_ok = false
                    break
                end
            end
            if all_ok then
                return
            end
        end
        if CursorNav.getMode and CursorNav.getMode() == "highlight" then
            CursorNav.exit(true)
        end
        UIManager:sendEvent(Event:new("GotoViewRel", delta))
        return
    end

    local id = action
    if n == 2 then id = action .. "/" .. tostring(args[2]) end
    if n <= 2 and DispatcherBridge.executeLegacy(id) then return end
    -- sendEvent returns nil even when the target handled the event.
    UIManager:sendEvent(Event:new(unpack(args, 1, n)))
end

local pending_page_delta = 0
local page_flush_scheduled = false

local function flushPageTurns()
    page_flush_scheduled = false
    local delta = pending_page_delta
    pending_page_delta = 0
    if delta == 0 then
        return
    end
    local ok, err = pcall(function()
        closeNotifications()
        if type(Notification.resetNotifySource) == "function" then
            Notification:resetNotifySource()
        end
        dispatchRemoteAction({ "GotoViewRel", delta }, 2)
    end)
    if not ok and logger and type(logger.err) == "function" then
        logger.err("KRemote: flushPageTurns error:", err)
    end
end

function M.queuePageTurn(delta)
    pending_page_delta = pending_page_delta + delta
    if pending_page_delta > 20 then
        pending_page_delta = 20
    elseif pending_page_delta < -20 then
        pending_page_delta = -20
    end
    if not page_flush_scheduled then
        page_flush_scheduled = true
        UIManager:nextTick(flushPageTurns)
    end
end

function M._pendingPageDelta()
    return pending_page_delta
end

function M.setBTStateListener(fn)
    bt_state_listener_fn = fn
end

local function handleParsedHTTP(header_part, raw_body, client)
    local method, path = header_part:match("^(%u+) (%S+)")
    local code, body = "400 Bad Request", "Bad request"

    if method == "GET" and path then
        local clean_path, query = path:match("^([^?]+)%??(.*)$")
        local raw_key = query and query:match("key=([^&]+)") or nil
        local btn, gesture = parseKeySlot(raw_key)
        local uri = util.urlDecode(clean_path or path):match("^/koreader/event/(.+)$")
        if uri then
            local args, n = parseArgs(uri)
            if n == 2 and args[1] == "GotoViewRel" and type(args[2]) == "number" and not shouldInterceptModalOrCursor() then
                -- Coalesce rapid page turns into ONE render: pressing Down 5x quickly
                -- turns 5 pages with a single e-ink refresh instead of 5 stacked full renders.
                keepKindleAwakeOnRemoteActivity()
                M.queuePageTurn(args[2])
                code, body = "200 OK", "OK"
            elseif n >= 1 and type(args[1]) == "string" then
                keepKindleAwakeOnRemoteActivity()
                UIManager:nextTick(function()
                    local ok, err = pcall(function()
                        closeNotifications()
                        if type(Notification.resetNotifySource) == "function" then
                            Notification:resetNotifySource()
                        end
                        dispatchRemoteAction(args, n, btn, gesture)
                    end)
                    if not ok and logger and type(logger.err) == "function" then
                        logger.err("KRemote: dispatchRemoteAction error:", err)
                    end
                end)
                code, body = "200 OK", "OK"
            end
        end
    elseif method == "POST" and path then
        local clean_path = path:match("^([^?]+)") or path
        local payload = decodeJSON(raw_body)
        if clean_path == "/koreader/voice/state" and payload then
            if payload.state == "preparing" or payload.state == "recording" or payload.state == "recognizing" then
                keepKindleAwakeOnRemoteActivity()
            end
            UIManager:nextTick(function()
                local ok, err = pcall(function()
                    local st = payload.state
                    local msg = type(payload.message) == "string" and payload.message or ""
                    if st ~= "recording" then recording_toast = nil end
                    if st ~= "no_speech" then recognizing_reader = nil end
                    local top = getTopNonToastWidget()
                    if top and type(top.onKRemoteVoiceState) == "function" then
                        VoiceInject.clearToast()
                        top:onKRemoteVoiceState(st, msg)
                        return
                    end
                    if st == "preparing" then
                        VoiceInject.showToast(msg, 3, "○")
                    elseif st == "recording" then
                        recording_toast = VoiceInject.showToast(msg ~= "" and msg or "正在录音…", 0, "●")
                    elseif st == "recognizing" then
                        local reader = package.loaded["apps/reader/readerui"]
                        if reader and reader.instance == getTopNonToastWidget() then
                            recognizing_reader = reader.instance
                        end
                        VoiceInject.showToast(msg ~= "" and msg or "正在识别语音...", 150, "◌")
                    elseif st == "no_speech" then
                        local reader = recognizing_reader
                        recognizing_reader = nil
                        local opts = get_prefs_fn and get_prefs_fn() or {}
                        VoiceInject.clearToast()
                        if reader and reader == getTopNonToastWidget()
                                and (opts.no_input_mode or "ai_chat") == "ai_chat"
                                and not CursorNav.isActive() and not CursorNav.isAwaitingVoiceNote()
                                and AIChat.showEmptyVoiceResult(msg) then
                            return
                        end
                        VoiceInject.showToast(msg .. " 请再按语音键重试。", 8, "○")
                    elseif st == "error" then
                        VoiceInject.showToast(msg ~= "" and msg or "语音识别失败", 3.5, "×")
                    elseif st == "idle" and msg ~= "" then
                        VoiceInject.showToast(msg, 2, "○")
                    else
                        VoiceInject.clearToast()
                    end
                end)
                if not ok then logger.warn("KRemote: voice feedback failed:", err) end
            end)
            code, body = "200 OK", "OK"
        elseif clean_path == "/koreader/voice/text" and payload and type(payload.text) == "string" then
            keepKindleAwakeOnRemoteActivity()
            UIManager:nextTick(function()
                local ok, err = pcall(function()
                    recognizing_reader = nil
                    recording_toast = nil
                    VoiceInject.clearToast()
                    local top = getTopNonToastWidget()
                    if top and type(top.onKRemoteVoiceText) == "function" then
                        top:onKRemoteVoiceText(payload)
                        if type(bt_state_listener_fn) == "function" then
                            bt_state_listener_fn({ voice_text = payload.text })
                        end
                        return
                    end
                    local opts = get_prefs_fn and get_prefs_fn() or {}
                    VoiceInject.injectText(payload.text, opts)
                    if type(bt_state_listener_fn) == "function" then
                        bt_state_listener_fn({ voice_text = payload.text })
                    end
                end)
                if not ok then logger.warn("KRemote: voice text handling failed:", err) end
            end)
            code, body = "200 OK", "OK"
        elseif clean_path == "/koreader/bt/state" and payload then
            UIManager:nextTick(function()
                pcall(function()
                    if payload.connected == false and recording_toast then
                        VoiceInject.clearToast(recording_toast)
                        recording_toast = nil
                    end
                    local top = getTopNonToastWidget()
                    if top and type(top.onKRemoteBTState) == "function" then
                        top:onKRemoteBTState(payload)
                    end
                    if type(bt_state_listener_fn) == "function" then
                        bt_state_listener_fn(payload)
                    end
                end)
            end)
            code, body = "200 OK", "OK"
        elseif clean_path == "/koreader/dispatcher" and payload and type(payload.spec) == "string" then
            keepKindleAwakeOnRemoteActivity()
            local btn, gesture = parseKeySlot(payload.key)
            UIManager:nextTick(function()
                pcall(function()
                    closeNotifications()
                    if type(Notification.resetNotifySource) == "function" then
                        Notification:resetNotifySource()
                    end
                    if tryInterceptRemoteKey(btn, gesture) then return end
                    if DispatcherBridge.catalogId(payload.spec) == "ShowMenu" then
                        return toggleMainMenu(getTopNonToastWidget(), payload.spec)
                    end
                    DispatcherBridge.executeSpec(payload.spec)
                end)
            end)
            code, body = "200 OK", "OK"
        elseif clean_path == "/koreader/ai/event" and payload then
            keepKindleAwakeOnRemoteActivity()
            UIManager:nextTick(function()
                pcall(function()
                    AIChat.onDaemonEvent(payload)
                end)
            end)
            code, body = "200 OK", "OK"
        end
    end

    local resp = string.format(
        "HTTP/1.0 %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
        code, #body, body)
    if server and type(server.send) == "function" then
        pcall(server.send, server, resp, client)
    elseif type(client) == "table" and type(client.send) == "function" then
        pcall(client.send, client, resp)
        if type(client.close) == "function" then
            pcall(client.close, client)
        end
    end
    return Event:new("InputEvent")
end

-- Fallback callback for SimpleTCPServer (used in headless mock tests and non-LuaSocket environments).
-- Handles both full chunked HTTP streams (with \r\n\r\n) AND SimpleTCPServer's header-only strings (without \r\n\r\n).
local function onSimpleTCPRequest(data, client)
    local prev = client and pending_buffers[client] or nil
    local buf = prev and (prev .. tostring(data or "")) or tostring(data or "")

    local sep_s, sep_e = buf:find("\r\n\r\n", 1, true)
    if not sep_s then
        sep_s, sep_e = buf:find("\n\n", 1, true)
    end

    local header_part, raw_body
    if sep_s then
        header_part = buf:sub(1, sep_s - 1)
        raw_body = buf:sub(sep_e + 1)
    elseif not prev and type(client) ~= "string" and buf:match("^\r?\n?%u+ %S+ HTTP/") then
        -- KOReader's stock SimpleTCPServer strips the blank line into a single trailing \r\n and leaves POST body unread on `client`.
        header_part = buf
        raw_body = ""
    else
        if #buf > 65536 then
            clearPending(client)
            if server then
                server:send("HTTP/1.0 400 Bad Request\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBad request", client)
            end
            return Event:new("InputEvent")
        end
        savePending(client, buf)
        return Event:new("InputEvent")
    end

    local content_len = tonumber(header_part:match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
    if content_len and content_len > 0 then
        if content_len > 65536 then
            clearPending(client)
            if server then
                server:send("HTTP/1.0 413 Payload Too Large\r\nContent-Length: 17\r\nConnection: close\r\n\r\nPayload too large", client)
            end
            return Event:new("InputEvent")
        end
        if #raw_body < content_len and type(client) ~= "string" and client and type(client.receive) == "function" then
            local rem = content_len - #raw_body
            local chunk, _, partial = client:receive(rem)
            raw_body = raw_body .. (chunk or partial or "")
        end
        if #raw_body < content_len then
            savePending(client, buf)
            return Event:new("InputEvent")
        end
        raw_body = raw_body:sub(1, content_len)
    end
    clearPending(client)
    return handleParsedHTTP(header_part, raw_body, client)
end

-- Only one partial request is retained. The daemon sends each message in one write.
local NativeHTTPServer = {}
NativeHTTPServer.__index = NativeHTTPServer
NativeHTTPServer.MAX_PER_TICK = 3
M.NativeHTTPServer = NativeHTTPServer

function NativeHTTPServer:new(host, port)
    return setmetatable({ host = host, port = port, sock = nil }, NativeHTTPServer)
end

local function setSocketCloExec(sock)
    if not sock or type(sock.getfd) ~= "function" then
        return
    end
    pcall(function()
        local fd = tonumber(sock:getfd())
        if not fd or fd < 0 then
            return
        end
        local ok_ffi, ffi = pcall(require, "ffi")
        if not ok_ffi or not ffi then
            return
        end
        pcall(ffi.cdef, "int fcntl(int fd, int cmd, ...);")
        local F_GETFD, F_SETFD, FD_CLOEXEC = 1, 2, 1
        local flags = tonumber(ffi.C.fcntl(fd, F_GETFD))
        if flags and flags >= 0 then
            if flags % 2 == 0 then
                ffi.C.fcntl(fd, F_SETFD, ffi.new("int", flags + FD_CLOEXEC))
            end
        else
            ffi.C.fcntl(fd, F_SETFD, ffi.new("int", FD_CLOEXEC))
        end
    end)
end

function NativeHTTPServer:start()
    local srv, err
    -- tcp4 creates the IPv4 fd immediately. With a lazy tcp() socket,
    -- reuseaddr can silently fail before bind, leaving the port in TIME_WAIT.
    local tcp = socket.tcp4 or socket.tcp
    if type(tcp) == "function" then
        srv, err = tcp()
        if srv then
            -- Set this on the listening socket before bind.
            pcall(srv.setoption, srv, "reuseaddr", true)
            local ok, berr = srv:bind(self.host, self.port)
            if not ok then
                pcall(srv.close, srv)
                srv, err = nil, berr
            else
                local lok, lerr = srv:listen(16)
                if not lok then
                    pcall(srv.close, srv)
                    srv, err = nil, lerr
                end
            end
        end
    end
    if not srv then
        srv, err = socket.bind(self.host, self.port)
        if srv then
            setSocketCloExec(srv)
        end
    end
    if not srv then
        return false, tostring(err or "socket.bind failed")
    end
    setSocketCloExec(srv)
    srv:settimeout(0)
    self.sock = srv
    return true
end

function NativeHTTPServer:stop()
    if self.pending then
        self.pending.client:close()
        self.pending = nil
    end
    if self.sock then
        pcall(self.sock.close, self.sock)
        self.sock = nil
    end
end

function NativeHTTPServer:send(data, client)
    if client then
        pcall(client.send, client, data)
        pcall(client.close, client)
    end
end

function NativeHTTPServer:waitEvent()
    if not self.sock then return end
    local req = self.pending
    if not req then
        local client = self.sock:accept()
        if not client then return end
        client:settimeout(0)
        req = { client = client, data = "", deadline = socket.gettime() + 0.3 }
    end
    self.pending = nil
    local client = req.client
    -- Never wait on the UI thread, including when a sender stalls halfway.
    while true do
        local chunk, err, partial = client:receive(8192)
        req.data = req.data .. (chunk or partial or "")
        if not req.header then
            local start, last = req.data:find("\r?\n\r?\n")
            if (start or #req.data) > 8192 then
                client:close()
                return
            end
            if start then
                req.header = req.data:sub(1, start - 1)
                req.data = req.data:sub(last + 1)
                req.size = tonumber(req.header:lower():match("content%-length:%s*(%d+)")) or 0
                if req.size > 65536 then
                    self:send("HTTP/1.0 413 Payload Too Large\r\nConnection: close\r\n\r\n", client)
                    return
                end
            end
        end
        if req.header and #req.data >= req.size then
            return handleParsedHTTP(req.header, req.data:sub(1, req.size), client)
        end
        if not chunk then
            if err == "timeout" and socket.gettime() < req.deadline then
                self.pending = req
            else
                client:close()
            end
            return
        end
    end
end

-- Use a private timer instead of capping the entire UI loop at 50 ms via ZMQ.
-- Poll faster for a short burst after input, then return to 10 checks/second.
local function pollNative()
    local current = server
    if not current then return end
    for i = 1, NativeHTTPServer.MAX_PER_TICK do
        local event = current:waitEvent()
        if not event then break end
        current.active_until = socket.gettime() + 1
        if i == 1 then UIManager.event_hook:execute("InputEvent") end
        UIManager:handleInputEvent(event)
        if current ~= server then return end
    end
    local active = current.active_until and socket.gettime() < current.active_until
    UIManager:scheduleIn(current.pending and 0.01 or active and 0.03 or 0.1, pollNative)
end

function M.start(prefs_callback)
    get_prefs_fn = prefs_callback
    if server then
        return true
    end
    last_kindle_t1_reset_at = -1e9

    if ok_sock and type(socket) == "table" and type(socket.bind) == "function"
            and UIManager.event_hook and UIManager.handleInputEvent then
        local native = NativeHTTPServer:new(M.HOST, M.PORT)
        local ok, err = native:start()
        if ok then
            server = native
            UIManager:scheduleIn(0.03, pollNative)
            logger.dbg("KRemote: native HTTP event server listening on", M.PORT)
            return true
        end
        logger.warn("KRemote: native socket.bind failed, trying SimpleTCPServer:", err)
    end

    local SimpleTCPServer = require("ui/message/simpletcpserver")
    server = SimpleTCPServer:new{
        host = M.HOST,
        port = M.PORT,
        receiveCallback = onSimpleTCPRequest,
    }
    local ok, err = server:start()
    if not ok then
        logger.warn("KRemote: event server start failed:", err)
        server = nil
        return false
    end
    UIManager:insertZMQ(server)
    logger.dbg("KRemote: SimpleTCPServer event server listening on", M.PORT)
    return true
end

function M.stop()
    if recording_toast then VoiceInject.clearToast(recording_toast) end
    recording_toast = nil
    recognizing_reader = nil
    pending_buffers = {}
    pending_count = 0
    pending_page_delta = 0
    last_kindle_t1_reset_at = -1e9
    if not server then
        return
    end
    if getmetatable(server) == NativeHTTPServer then
        UIManager:unschedule(pollNative)
    else
        UIManager:removeZMQ(server)
    end
    server:stop()
    server = nil
end

function M.isRunning()
    return server ~= nil
end

function M._setClockForTest(fn)
    clock_fn = fn
    last_kindle_t1_reset_at = -1e9
end

return M
