-- Copyright (c) 2026 rollingshmily
-- SPDX-License-Identifier: AGPL-3.0-only

local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local AIChat = require("kremote_lib/ai_chat")
local Appearance = require("kremote_lib/appearance")
local ChoiceDialog = require("kremote_lib/ui_dialog")
local Backend = require("kremote_lib/backend")
local CursorNav = require("kremote_lib/cursor_nav")
local EventServer = require("kremote_lib/event_server")
local UINav = require("kremote_lib/ui_nav")
local VoiceInject = require("kremote_lib/voice_inject")
local LanInput = require("kremote_lib/lan_input")

local function registerMenuOrderEntry(module_name)
    local ok, order = pcall(require, module_name)
    if not ok or type(order) ~= "table" or type(order.tools) ~= "table" then
        return
    end
    local found = false
    for _, item in ipairs(order.tools) do
        if item == "kremote_reading" then found = true end
    end
    if not found then table.insert(order.tools, 1, "kremote_reading") end
    for _, item in ipairs(order.tools) do
        if item == "kremote" then
            return
        end
    end
    order.tools[#order.tools + 1] = "kremote"
end

registerMenuOrderEntry("ui/elements/filemanager_menu_order")
registerMenuOrderEntry("ui/elements/reader_menu_order")

local function getNetworkMgr()
    local ok, mgr = pcall(require, "ui/network/manager")
    if ok and type(mgr) == "table" then
        return mgr
    end
    return nil
end

local KRemote = WidgetContainer:extend{
    name = "kremote",
    is_doc_only = false,
}

local DEFAULT_PREFS = {
    stop_on_exit = true,
    bt_follow_service = true,
    ui_nav_enabled = true,
    ui_nav_numbers = false,
    no_input_mode = "ai_chat",
    voice_commands = true,
    lan_input_icon = true,
    lan_input_swipe = true,
    lan_input_pin = false,
    lan_input_confirm = false,
    ai_font_size = 21,
    ai_font_face = "",
    ui_font_face = "",
    prefs_version = 2,
}

local shared_settings
local shared_settings_path
local live_instances = {}

local function pushInstance(inst)
    for i = #live_instances, 1, -1 do
        if live_instances[i] == inst then
            table.remove(live_instances, i)
        end
    end
    live_instances[#live_instances + 1] = inst
end

local function removeInstance(inst)
    for i = #live_instances, 1, -1 do
        if live_instances[i] == inst then
            table.remove(live_instances, i)
        end
    end
end

local function activeInstance(fallback)
    return live_instances[#live_instances] or fallback
end

-- Keep old gesture assignments working after the other plugin is disabled.
-- Never claim its action names when it is enabled.
local function hasAssistant()
    local loader = package.loaded.pluginloader
    for _, module in ipairs(loader and loader.enabled_plugins or {}) do
        if module.name == "assistant" then return true end
    end
    return false
end

local reading_actions = {
    { "ai_ask_question", "KRemoteAskText", "打字提问" },
    { "ai_recap", "KRemoteAIRecap", "前情提要" },
    { "ai_xray", "KRemoteAIXRay", "X-Ray" },
    { "ai_quick_note", "KRemoteVoicePrompt", "随手记" },
    { "ai_book_info", "KRemoteBookGuide", "书籍导读与推荐" },
    { "ai_annotations", "KRemoteAIAnnotations", "整理划线与想法" },
    { "ai_summary_using_annotations", "KRemoteBookSummary", "根据划线总结本书" },
}

function KRemote:loadSettings()
    local path = DataStorage:getSettingsDir() .. "/kremote.lua"
    if self.settings and shared_settings_path == path then
        return
    end
    if not shared_settings or shared_settings_path ~= path then
        shared_settings = LuaSettings:open(path)
        shared_settings_path = path
    end
    self.settings = shared_settings
    local changed = false
    if (tonumber(self.settings:readSetting("prefs_version")) or 1) < 2 then
        if self.settings:readSetting("no_input_mode") == "quick_note" or self.settings:readSetting("no_input_mode") == nil then
            self.settings:saveSetting("no_input_mode", "ai_chat")
        end
        self.settings:saveSetting("prefs_version", 2)
        changed = true
    end
    for k, v in pairs(DEFAULT_PREFS) do
        if self.settings:readSetting(k) == nil then
            self.settings:saveSetting(k, v)
            changed = true
        end
    end
    if changed then
        self.settings:flush()
    end
end

function KRemote:getPref(key)
    self:loadSettings()
    return self.settings:readSetting(key)
end

function KRemote:setPref(key, val)
    self:loadSettings()
    self.settings:saveSetting(key, val)
    self.settings:flush()
end

function KRemote:getInjectPrefs()
    return {
        no_input_mode = self:getPref("no_input_mode") or "ai_chat",
        voice_commands = self:getPref("voice_commands") ~= false,
    }
end

local function registerDictionary(dictionary)
    if not dictionary or not dictionary.addToDictButtons then return end
    local function add(kind, label)
        dictionary:addToDictButtons{
            id = "kremote_" .. kind,
            text = label,
            conditional = true,
            row_group = "kremote_reading",
            show_func = function(popup)
                return not popup.is_wiki and type(popup.word) == "string" and popup.word ~= ""
            end,
            callback = function(popup)
                local ctx = CursorNav.getReadingContext()
                ctx.selected_text, ctx.selected_note = popup.word, ""
                ctx.selection, ctx.highlight_index = nil, nil
                AIChat.lookup(ctx, kind)
            end,
        }
    end
    add("define", "AI 释义")
    add("term", "X-Ray")
    add("wiki", "AI 百科")
end

function KRemote:init()
    self:loadSettings()
    Appearance.setInterface(self:getPref("ui_font_face"))
    UINav.setEnabled(self:getPref("ui_nav_enabled") ~= false)
    UINav.setShowTargetNumbers(self:getPref("ui_nav_numbers") == true)
    if logger and type(logger.info) == "function" then
        logger.info("KRemote: initialized", Backend.VERSION, "ui_nav=", tostring(UINav.isEnabled()))
    end
    if not self.backend then
        self.backend = Backend:new()
    end
    pushInstance(self)
    LanInput.setup(function() return activeInstance(self) end)
    AIChat.setup{
        backend = self.backend,
        ensure_wifi = function(fn) return activeInstance(self):ensureWifiReady(fn) end,
        open_settings = function() activeInstance(self):openPanel("ai") end,
        open_appearance = function() activeInstance(self):openAppearance() end,
        quick_note = function(text) VoiceInject.openQuickNoteDialog(text) end,
        show_toast = VoiceInject.showToast,
        append_note_file = VoiceInject.appendNoteFile,
        get_pref = function(k) return activeInstance(self):getPref(k) end,
        set_pref = function(k, v) activeInstance(self):setPref(k, v) end,
    }

    if self.backend:isDaemonRunningFast() then
        local upgrade, suspended
        if self.backend.needsBinaryUpgrade then
            upgrade, suspended = self.backend:needsBinaryUpgrade()
        end
        if upgrade then
            logger.dbg("KRemote: upgrading running daemon binary in /tmp/kremote_run")
            pcall(function() self.backend:restartDaemon() end)
        end
        self:startEventServer()
        -- Recover a surviving daemon if KOReader was restarted while asleep.
        if suspended then self.backend:setSuspended(false) end
    end

    registerDictionary(self.ui and self.ui.dictionary)
    local highlight = self.ui and self.ui.highlight
    if highlight and highlight.addToHighlightDialog then
        highlight:addToHighlightDialog("kremote_reading", function(reader, index)
            return {
                text = "问 AI",
                callback = function()
                    local sel = reader.selected_text
                    if not sel or not sel.text then return end
                    local ctx = CursorNav.getReadingContext()
                    ctx.selected_text, ctx.selection = sel.text, sel
                    ctx.highlight_index, ctx.selected_note = index, sel.note or ""
                    if reader.onClose then reader:onClose() end
                    AIChat.selectionTools(ctx)
                end,
            }
        end)
    end

    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end
end

-- Only show a reminder when explicitly enabled. No book text is sent on open.
function KRemote:onReaderReady()
    local settings = self.ui and self.ui.doc_settings
    if not settings or not self:getPref("recap_reminder") then return end
    local last = tonumber(settings:readSetting("kremote_last_read"))
    local progress = tonumber(settings:readSetting("percent_finished")) or 0
    if not last or os.time() - last < 86400 or progress <= 0 or progress >= 1 then return end
    UIManager:nextTick(function()
        if not self.ui.document then return end
        ChoiceDialog.notice{
            title = "回顾前情？", cancel_selected = true,
            text = "距离上次阅读已超过一天。选择「回顾前情」后，会把已读摘录发给 AI，帮你接上上次读到的地方。",
            ok_text = "回顾前情",
            cancel_text = "继续读",
            ok_callback = function() AIChat.bookRecap() end,
        }
    end)
end

function KRemote:onSaveSettings()
    if self.ui and self.ui.doc_settings and self:getPref("recap_reminder") then
        self.ui.doc_settings:saveSetting("kremote_last_read", os.time())
    end
end

function KRemote:onDispatcherRegisterActions()
    local compat = not hasAssistant()
    for _, a in ipairs(reading_actions) do
        local action = { category = "none", event = a[2], title = "KRemote：" .. a[3], general = true }
        if a[2] == "KRemoteAskText" or a[2] == "KRemoteBookGuide" or a[2] == "KRemoteBookSummary" then
            Dispatcher:registerAction("kremote_" .. a[1], action)
        end
        if compat then
            Dispatcher:registerAction(a[1], {
                category = "none", event = a[2], general = true,
                title = "原手势 · " .. a[3],
            })
        end
    end
    Dispatcher:registerAction("kremote_lan_input", {
        category = "none", event = "KRemoteLanInput",
        title = "KRemote：远程输入当前字段", general = true,
    })
    Dispatcher:registerAction("kremote_open_panel", {
        category = "none",
        event = "KRemoteOpenPanel",
        title = "KRemote：打开控制面板",
        general = true,
    })
    Dispatcher:registerAction("kremote_toggle", {
        category = "none",
        event = "KRemoteToggle",
        title = "KRemote：一键开关蓝牙遥控服务",
        general = true,
    })
    Dispatcher:registerAction("kremote_toggle_cursor", {
        category = "none",
        event = "KRemoteToggleCursor",
        title = "KRemote：开关遥控光标选词",
        reader = true,
    })
    Dispatcher:registerAction("kremote_next_highlight", {
        category = "none",
        event = "KRemoteNextHighlight",
        title = "KRemote：本页下一条想法 / 划线 / AI百科（循环）",
        reader = true,
    })
    Dispatcher:registerAction("kremote_prev_highlight", {
        category = "none",
        event = "KRemotePrevHighlight",
        title = "KRemote：本页上一条想法 / 划线 / AI百科（循环）",
        reader = true,
    })
    Dispatcher:registerAction("kremote_inspect_highlight", {
        category = "none",
        event = "KRemoteInspectHighlight",
        title = "KRemote：打开当前聚焦想法 / AI百科弹窗",
        reader = true,
    })
    Dispatcher:registerAction("kremote_voice_ai", {
        category = "none",
        event = "KRemoteVoiceAI",
        title = "KRemote：打开阅读 AI 工具箱 / 对话",
        general = true,
    })
    Dispatcher:registerAction("kremote_ai_explain_page", {
        category = "none",
        event = "KRemoteAIExplainPage",
        title = "KRemote：AI 总结与解读当前页",
        reader = true,
    })
    Dispatcher:registerAction("kremote_ai_recap", {
        category = "none",
        event = "KRemoteAIRecap",
        title = "KRemote：AI 防剧透前情提要",
        reader = true,
    })
    Dispatcher:registerAction("kremote_ai_xray", {
        category = "none",
        event = "KRemoteAIXRay",
        title = "KRemote：AI 书籍透视 (X-Ray)",
        reader = true,
    })
    Dispatcher:registerAction("kremote_ai_annotations", {
        category = "none",
        event = "KRemoteAIAnnotations",
        title = "KRemote：AI 复盘本书划线与想法",
        reader = true,
    })
    Dispatcher:registerAction("kremote_voice_prompt", {
        category = "none",
        event = "KRemoteVoicePrompt",
        title = "KRemote：打开语音速记窗口",
        general = true,
    })
end

function KRemote:ensureWifiReady(on_ready)
    local mgr = getNetworkMgr()
    if not mgr or type(mgr.isConnected) ~= "function" then
        if on_ready then on_ready() end
        return true
    end
    local ok_check, connected = pcall(mgr.isConnected, mgr)
    if not ok_check or connected then
        if on_ready then on_ready() end
        return true
    end
    ChoiceDialog.notice{
        title = "尚未连接 Wi-Fi", cancel_selected = true,
        text = "连接 Wi-Fi 后，KRemote 会自动继续。",
        ok_text = "打开 Wi-Fi 并继续",
        cancel_text = "取消",
        ok_callback = function()
            if type(mgr.turnOnWifiAndWaitForConnection) == "function" then
                mgr:turnOnWifiAndWaitForConnection(function()
                    if on_ready then on_ready() end
                end)
            else
                ChoiceDialog.notice{ title = "请手动连接 Wi-Fi", text = "打开顶部菜单，进入「网络」连接 Wi-Fi 后再试一次。" }
            end
        end,
    }
    return false
end

function KRemote:addToMainMenu(menu_items)
    menu_items.kremote_reading = {
        text = "阅读 AI",
        sorting_hint = "tools",
        callback = function() AIChat.openToolbox() end,
    }
    menu_items.kremote = {
        text = "KRemote",
        text_func = function()
            if self.backend and self.backend:isDaemonRunningFast() then
                return "KRemote（运行中 · 遥控语音）"
            end
            return "KRemote 遥控语音"
        end,
        sorting_hint = "tools",
        callback = function()
            self:openPanel()
        end,
    }
end

function KRemote:openAppearance()
    return Appearance.show(self)
end

function KRemote:changeAppearance(key, value)
    self:setPref(key, value)
    if key == "ui_font_face" then
        Appearance.setInterface(value)
        local panel = self._active_panel
        if panel and not panel.closed then
            panel:rebuildLayout()
            panel:refreshScreen("ui")
        end
    end
    AIChat.refreshAppearance()
end

function KRemote:openPanel(tab)
    if self._active_panel and not self._active_panel.closed then
        UIManager:close(self._active_panel)
    end
    local ok, panel_or_err = xpcall(function()
        local PanelDialog = require("kremote_lib/panel_dialog")
        local panel = PanelDialog:new{
            active_tab = tab or "devices",
            plugin = self,
            backend = self.backend,
        }
        self._active_panel = panel
        ChoiceDialog.showWindow(panel)
        return panel
    end, debug.traceback)
    if not ok then
        logger.warn("KRemote: failed to open panel:", panel_or_err)
        ChoiceDialog.notice{
            title = "无法打开 KRemote",
            text = tostring(panel_or_err):match("[^\n]+") or "请重新启动 KOReader 后再试。",
        }
        return nil
    end
    return panel_or_err
end

function KRemote:startEventServer()
    local ev_ok = EventServer.start(function() return self:getInjectPrefs() end)
    if not ev_ok and type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(0.6, function()
            if not self._suspended and self.backend and self.backend:isDaemonRunningFast() and not EventServer.isRunning() then
                EventServer.start(function() return self:getInjectPrefs() end)
            end
        end)
    end
end

function KRemote:startService(quiet)
    -- 先启动后台守护进程（内部会先等前一次退出的旧进程完全释放资源），再监听 8766，
    -- 彻底避免 io.popen 子进程继承 8766 监听套接字导致重启服务时 address already in use！
    local ok, out = self.backend:startDaemon()
    if ok then
        self:startEventServer()
        if not quiet then
            VoiceInject.showToast("KRemote 蓝牙服务已启动", 2, "✓")
        end
    else
        EventServer.stop()
        if not quiet then
            ChoiceDialog.notice{ title = "遥控服务启动失败", text = tostring(out) }
        end
    end
    return ok, out
end

function KRemote:stopService(quiet)
    -- 先释放 8766 监听套接字，再停后台守护进程，避免后台收尾子壳继承 8766 端口
    EventServer.stop()
    self.backend:stopDaemon()
    if not quiet then
        local bt_follow = self:getPref("bt_follow_service") ~= false
        VoiceInject.showToast(
            bt_follow and "KRemote 已停止（蓝牙已随服务关闭）" or "KRemote 已停止（原生蓝牙已恢复）",
            2, "○")
    end
end

function KRemote:onKRemoteLanInput()
    return LanInput.open()
end

function KRemote:onKRemoteOpenPanel()
    self:openPanel()
    return true
end

function KRemote:onKRemoteToggle()
    if self.backend:isDaemonRunningFast() then
        self:stopService(false)
    else
        self:startService(false)
    end
    return true
end

function KRemote:onKRemoteVoicePrompt()
    VoiceInject.openQuickNoteDialog("")
    return true
end

function KRemote:onKRemoteAskText()
    AIChat.prompt()
    return true
end

function KRemote:onKRemoteBookGuide()
    AIChat.bookGuide()
    return true
end

function KRemote:onKRemoteBookSummary()
    AIChat.summarizeHighlights()
    return true
end

function KRemote:onKRemoteVoiceAI()
    AIChat.openToolbox()
    return true
end

function KRemote:onKRemoteAIExplainPage()
    AIChat.explainCurrentPage()
    return true
end

function KRemote:onKRemoteAIRecap()
    AIChat.bookRecap()
    return true
end

function KRemote:onKRemoteAIXRay()
    AIChat.bookXRay()
    return true
end

function KRemote:onKRemoteAIAnnotations()
    AIChat.analyzeHighlights()
    return true
end

function KRemote:onKRemoteToggleCursor()
    CursorNav.toggleCursor()
    return true
end

function KRemote:onKRemoteNextHighlight()
    CursorNav.stepHighlight(1)
    return true
end

function KRemote:onKRemotePrevHighlight()
    CursorNav.stepHighlight(-1)
    return true
end

function KRemote:onKRemoteInspectHighlight()
    CursorNav.inspectFocusedHighlight()
    return true
end

-- 注意：切换书籍/退出阅读器时会调用 onCloseWidget，此处绝不能停掉后台蓝牙与 EventServer
function KRemote:onCloseWidget()
    removeInstance(self)
    local cur = live_instances[#live_instances]
    if cur and cur.backend then
        AIChat.setup{ backend = cur.backend }
    end
    LanInput.cancel()
    AIChat.close()
    CursorNav.exit(true)
    UINav.clearPointer()
    if self.settings then
        self.settings:flush()
    end
    if self._active_panel and not self._active_panel.closed then
        UIManager:close(self._active_panel)
    end
    self._active_panel = nil
end

function KRemote:onSuspend()
    LanInput.cancel()
    self._suspended = true
    if EventServer.isRunning() or self.backend:isDaemonRunningFast() then
        self.backend:setSuspended(true)
        EventServer.stop()
    end
end

function KRemote:onResume()
    self._suspended = nil
    if not self.backend:isDaemonRunningFast() then return end
    self:startEventServer()
    if not self.backend:setSuspended(false) and type(UIManager.scheduleIn) == "function" then
        -- The daemon may still be thawing after deep sleep. Never re-arm it after a second suspend.
        local function retryResume(allow_second)
            UIManager:scheduleIn(allow_second and 0.5 or 1.8, function()
                if self._suspended or not EventServer.isRunning() then return end
                if not self.backend:setSuspended(false) and allow_second then
                    retryResume(false)
                end
            end)
        end
        retryResume(true)
    end
end

function KRemote:onExit()
    LanInput.cancel()
    if self.settings then
        self.settings:flush()
    end
    EventServer.stop()
    if self:getPref("stop_on_exit") ~= false then
        if self.backend and self.backend:isDaemonRunningFast() then
            self.backend:stopDaemon()
        end
    end
end

return KRemote
