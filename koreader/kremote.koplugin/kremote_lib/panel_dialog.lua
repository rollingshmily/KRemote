-- KRemote 全屏墨水屏控制面板（借鉴 Weink & KProxy 设计语言）
--
-- 布局结构:
--   1. 顶部品牌栏（KRemote · 遥控与语音 v0.5.0 + [AI 工具] [日志] [关闭 ×]）
--   2. Hero 主状态卡（连接/服务/电量/识别与 AI 引擎状态 + 主开关按钮 + 浅底状态反馈横幅）
--   3. 四分段胶囊导航（遥控设备 | 语音识别 | AI 对话 | 按键映射）
--   4. 自适应高度内容卡片（动态测量剩余高度自动分页，绝不溢出；零空闲后台轮询）
--   5. 底部快捷工具栏（[语音实测] [全刷清残影]）

local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local AIChat = require("kremote_lib/ai_chat")
local Backend = require("kremote_lib/backend")
local ChoiceDialog = require("kremote_lib/ui_dialog")
local DispatcherBridge = require("kremote_lib/dispatcher_bridge")
local EventServer = require("kremote_lib/event_server")
local Refresh = require("kremote_lib/ui_refresh")
local Theme = require("kremote_lib/ui_theme")
local UINav = require("kremote_lib/ui_nav")
local UpdateSource = require("kremote_lib/update_source")
local VoiceInject = require("kremote_lib/voice_inject")
local VoiceTestDialog = require("kremote_lib/voice_test_dialog")
local Widgets = require("kremote_lib/ui_widgets")
local logger = require("logger")

local unpack = table.unpack or unpack

local ok_multi_input, MultiInputDialog = pcall(require, "ui/widget/multiinputdialog")
if not ok_multi_input then MultiInputDialog = nil end

local function asTable(v)
    return type(v) == "table" and v or {}
end

local function asString(v, fallback)
    return (type(v) == "string" and v ~= "") and v or (fallback or "")
end

local function trimStr(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function shortHost(url_str)
    local s = trimStr(url_str)
    local host = s:match("^https?://([^/%?:]+)") or s
    return host ~= "" and host or "未设地址"
end

local function detectAIHandler(endpoint, explicit)
    local h = trimStr(explicit or "")
    if h == "anthropic" or h == "gemini" or h == "openai" then
        return h
    end
    local ep = trimStr(endpoint):lower()
    if ep:find("anthropic%.com") and ep:find("/messages", 1, true) then
        return "anthropic"
    end
    if ep:find("googleapis%.com") and ep:find(":generatecontent", 1, true) then
        return "gemini"
    end
    return "openai"
end

local TAB_ITEMS = {
    { key = "devices", label = "遥控设备" },
    { key = "voice", label = "语音识别" },
    { key = "ai", label = "AI 对话" },
    { key = "keys", label = "按键映射" },
}

local ASRProfiles = require("kremote_lib/asr_profiles")
local VOICE_MODE_ITEMS = {
    { key = "smart_toggle", label = "智能切换" },
    { key = "hold", label = "按住说话" },
    { key = "toggle", label = "点按切换" },
}

local GAIN_ITEMS = {
    { key = 0, label = "0dB" },
    { key = 3, label = "+3dB" },
    { key = 6, label = "+6dB" },
    { key = 9, label = "+9dB" },
    { key = 12, label = "+12dB" },
}

local NO_INPUT_LABELS = {
    ai_chat = "问 AI",
    quick_note = "速记窗",
    search = "书内搜",
    clipboard = "仅复制",
}

local RemoteMap = require("kremote_lib/remote_map")

local KEY_ORDER = {
    { key = "input:click", name = "信源/星号键 · 单击", note = "默认开关遥控光标选词 / 选句" },
    { key = "input:long", name = "信源/星号键 · 长按", note = "默认截取当前屏幕" },
    { key = "mute:click", name = "静音键 · 单击", note = "默认打开章节目录" },
    { key = "mute:long", name = "静音键 · 长按", note = "默认查看书籍简介" },
    { key = "down:click", name = "方向下 · 单击", note = "默认下一条想法/AI百科 · 菜单/选词/弹窗内自动作下键" },
    { key = "up:click", name = "方向上 · 单击", note = "默认上一条想法/AI百科 · 菜单/选词/弹窗内自动作上键" },
    { key = "right:click", name = "方向右 · 单击", note = "默认下一页 · 界面/选词内自动作右键" },
    { key = "left:click", name = "方向左 · 单击", note = "默认上一页 · 界面/选词内自动作左键" },
    { key = "ok:click", name = "OK 键 · 单击", note = "短按 · 选词/弹窗内自动作确认" },
    { key = "ok:long", name = "OK 键 · 长按", note = "默认全刷清除残影" },
    { key = "back:click", name = "返回键 · 单击", note = "返回/退出选词或关闭弹窗" },
    { key = "back:long", name = "返回键 · 长按", note = "长按 500ms 触发" },
    { key = "home:click", name = "主页键 · 单击", note = "默认开关前光" },
    { key = "home:long", name = "主页键 · 长按", note = "长按 500ms 触发" },
    { key = "volume_down:click", name = "音量- · 单击", note = "短按控制" },
    { key = "volume_up:click", name = "音量+ · 单击", note = "短按控制" },
    { key = "volume_down:long", name = "音量- · 长按", note = "默认减少一档暖光" },
    { key = "volume_up:long", name = "音量+ · 长按", note = "默认增加一档暖光" },
    { key = "youtube:click", name = "YouTube 键 · 单击", note = "默认添加或移除本页书签" },
    { key = "youtube:long", name = "YouTube 键 · 长按", note = "长按 500ms 触发" },
    { key = "netflix:click", name = "Netflix 键 · 单击", note = "默认打开章节目录" },
    { key = "netflix:long", name = "Netflix 键 · 长按", note = "长按 500ms 触发" },
    { key = "power:click", name = "电源键 · 单击", note = "默认打开顶部主菜单" },
    { key = "power:long", name = "电源键 · 长按", note = "默认休眠锁屏" },
}

local key_entries = {}
for _, entry in ipairs(KEY_ORDER) do key_entries[entry.key] = entry end

local ACTION_CATEGORIES = {
    {
        title = "翻页与跳转",
        hint = "页码、目录、上一位置",
        items = {
            { title = "上一页", action = "GotoViewRel/-1" },
            { title = "下一页", action = "GotoViewRel/1" },
            { title = "打开章节目录", action = "ShowToc" },
            { title = "跳转到页码或进度", action = "ShowGotoDialog" },
            { title = "返回上一阅读位置", action = "GoBackLink/true" },
        },
    },
    {
        title = "书签与批注",
        hint = "书签、选词、划线、想法",
        items = {
            { title = "添加 / 移除本页书签", action = "ToggleBookmark" },
            { title = "开关遥控光标选词 / 选句", action = "KRemoteToggleCursor" },
            { title = "本页上一条想法 / 划线 / AI百科（循环）", action = "KRemotePrevHighlight" },
            { title = "本页下一条想法 / 划线 / AI百科（循环）", action = "KRemoteNextHighlight" },
            { title = "打开当前聚焦想法 / AI百科弹窗", action = "KRemoteInspectHighlight" },
        },
    },
    {
        title = "AI 阅读",
        hint = "提问、解读本页、前情提要",
        items = {
            { title = "打开 AI 对话", action = "KRemoteVoiceAI" },
            { title = "AI 解读当前页", action = "KRemoteAIExplainPage" },
            { title = "AI 前情提要（防剧透）", action = "KRemoteAIRecap" },
        },
    },
    {
        title = "搜索与翻译",
        hint = "搜全书、查词典、翻译本页",
        items = {
            { title = "书籍全文搜索", action = "ShowFulltextSearchInput" },
            { title = "输入单词查词典", action = "ShowDictionaryLookup" },
            { title = "翻译当前页", action = "TranslateCurrentPage" },
        },
    },
    {
        title = "屏幕与排版",
        hint = "前光、字号、夜间模式",
        items = {
            { title = "切换前光开关", action = "ToggleFrontlight" },
            { title = "前光调亮一档", action = "IncreaseFlIntensity/1" },
            { title = "前光调暗一档", action = "DecreaseFlIntensity/1" },
            { title = "暖光增加一档", action = "IncreaseFlWarmth/1" },
            { title = "暖光减少一档", action = "DecreaseFlWarmth/1" },
            { title = "切换夜间模式", action = "ToggleNightMode" },
            { title = "放大字号（重排文档）", action = "IncreaseFontSize/1" },
            { title = "缩小字号（重排文档）", action = "DecreaseFontSize/1" },
            { title = "清除屏幕残影", action = "FullRefresh" },
        },
    },
    {
        title = "书架与书籍",
        hint = "历史、收藏、书籍信息",
        items = {
            { title = "打开书架", action = "Home" },
            { title = "打开阅读历史列表", action = "ShowHist" },
            { title = "打开收藏夹", action = "ShowColl" },
            { title = "查看当前书籍信息", action = "ShowBookInfo" },
        },
    },
    {
        title = "菜单与设备",
        hint = "返回、录音、休眠、截图",
        items = {
            { title = "阅读中返回", action = "Back" },
            { title = "呼出顶部主菜单", action = "ShowMenu" },
            { title = "单点录音（再按结束）", action = "KRemoteToggleMicrophone" },
            { title = "休眠锁屏", action = "RequestSuspend" },
            { title = "截取当前屏幕", action = "Screenshot" },
        },
    },
}

local actions_by_id = {}
for _, category in ipairs(ACTION_CATEGORIES) do
    for _, item in ipairs(category.items) do
        actions_by_id[item.action] = { title = item.title, category = category }
    end
end

local function findActionTitle(action)
    if not action or action == "" then return "未绑定" end
    if action == "Back" then return "返回 / 关闭弹窗" end
    local item = actions_by_id[DispatcherBridge.catalogId(action)]
    if item then return item.title end
    local spec = DispatcherBridge.bindingForAction(action)
    if DispatcherBridge.isDispatcherSpec(spec) then
        return DispatcherBridge.describeSpec(spec) or "插件/系统动作"
    end
    return action
end

local findPresetInfo = ASRProfiles.find

local function findVoiceModeLabel(id)
    for _, m in ipairs(VOICE_MODE_ITEMS) do
        if m.key == id then
            return m.label
        end
    end
    return "智能切换"
end

local PanelDialog = InputContainer:extend{
    plugin = nil,
    backend = nil,
    active_tab = "devices",
    dev_page = 1,
    dev_per_page = 4,
    ai_page = 1,
    ai_per_page = 4,
    voice_page = 1,
    closed = false,
    key_events = {
        Close = { { "Back" }, { "Esc" } },
    },
}

function PanelDialog:init()
    self.closed = false
    self._busy = false
    self.running = false
    self.status = nil
    self.cfg = nil
    self.scan_devices = {}
    self.feedback_text = nil
    self.feedback_ok = nil

    self.dimen = Geom:new{ x = 0, y = 0, w = Theme.screenWidth(), h = Theme.screenHeight() }
    self.covers_fullscreen = true

    if not Device.isTouchDevice or Device:isTouchDevice() then
        self.ges_events = {
            Swipe = {
                GestureRange:new{
                    ges = "swipe",
                    range = self.dimen,
                },
            },
            TapBlank = {
                GestureRange:new{
                    ges = "tap",
                    range = self.dimen,
                },
            },
        }
    end

    self._bt_listener = function(payload)
        if self.closed then return end
        self:reloadData()
        if type(payload) == "table" and payload.connected == true then
            self:stopAutoConnectWatcher()
            local dname = asString(payload.device_name, asString(payload.device_address, "遥控器"))
            self.feedback_text = "遥控器已自动连接：" .. dname
            self.feedback_ok = true
        end
        self:rebuildLayout()
        self:refreshScreen("ui", false)
    end
    EventServer.setBTStateListener(self._bt_listener)

    self:reloadData()
    self:rebuildLayout()
end

function PanelDialog:isBTFollowEnabled()
    local bt_follow = (not self.plugin) or (self.plugin:getPref("bt_follow_service") ~= false)
    if type(self.cfg) == "table" and self.cfg.restore_stock_bt_on_exit ~= nil then
        bt_follow = not self.cfg.restore_stock_bt_on_exit
    end
    return bt_follow
end

function PanelDialog:isTopmostWindow()
    local top = ChoiceDialog.topWindow()
    return top == nil or top == self
end

function PanelDialog:reloadData()
    local running = self.backend:isDaemonRunningFast()
    self.running = running
    if running then
        local st = self.backend:getStatus()
        if st then
            self.status = st
        else
            self.status = nil
        end
    else
        self.status = nil
    end
    self.cfg = self.backend:getConfig()
end

function PanelDialog:refreshScreen(mode, force_paint)
    if self.closed or not self.dimen then
        return
    end
    if mode == "full" then
        Refresh.manual_full()
    else
        -- Respect Z-order: if a child dialog (ChoiceDialog / MultiInputDialog / ConfirmBox) sits on top,
        -- pass "all" so UIManager repaints the stack in proper order instead of painting PanelDialog over the popup!
        local target = self:isTopmostWindow() and self or "all"
        UIManager:setDirty(target, function()
            return mode or "ui", self.dimen
        end)
    end
    if force_paint and UIManager.forceRePaint then
        pcall(UIManager.forceRePaint, UIManager)
    end
end

function PanelDialog:setBusyMessage(msg)
    self.feedback_text = msg
    self.feedback_ok = nil
    self:rebuildLayout()
    self:refreshScreen("ui", true)
end

function PanelDialog:runAsyncAction(busy_msg, require_wifi, fn)
    if self._busy then
        VoiceInject.showToast("上一步还在进行，请稍候", 2.5, "!")
        return
    end

    local function launch()
        self._busy = true
        self:setBusyMessage(busy_msg)
        UIManager:scheduleIn(0.05, function()
            local ok_call, err = xpcall(fn, debug.traceback)
            self._busy = false
            if not ok_call then
                logger.warn("KRemote: async action error:", err)
                self.feedback_text = "操作异常: " .. tostring(err):match("[^\n]+")
                self.feedback_ok = false
            end
            if not self.closed then
                local ok_ui, ui_err = xpcall(function()
                    self:rebuildLayout()
                    self:refreshScreen("ui", false)
                end, debug.traceback)
                if not ok_ui then
                    logger.warn("KRemote: rebuildLayout error:", ui_err)
                end
            end
        end)
    end

    if require_wifi and self.plugin and self.plugin.ensureWifiReady then
        self.plugin:ensureWifiReady(launch)
    else
        launch()
    end
end

-- ---------------------------------------------------------------------------
-- 零阻塞异步任务 + 状态轮询（v0.1.4）
-- KOReader 是单线程 UI：蓝牙扫描/配对/连接/ASR 全部走 daemon 的 ?async=1（<10ms 返回），
-- 再用 UIManager:scheduleIn 低频轮询 GET /status（0.35s 超时），UI 永远不会卡死。
-- ---------------------------------------------------------------------------
PanelDialog.POLL_BUSY_SEC = 0.45
PanelDialog.POLL_IDLE_SEC = 1.5
PanelDialog.TASK_MAX_SEC = 45

local function statusSignature(st)
    if type(st) ~= "table" then
        return "nil"
    end
    local n_scan = type(st.scan_results) == "table" and #st.scan_results or 0
    local n_paired = type(st.paired_devices) == "table" and #st.paired_devices or 0
    return table.concat({
        tostring(st.bt_ready), tostring(st.connected), tostring(st.device_address or ""),
        tostring(st.battery_level or ""), tostring(st.voice_ready), tostring(st.voice_state or ""),
        tostring(st.last_transcript or ""), tostring(st.last_error or ""), tostring(st.busy_task or ""),
        tostring(st.task_seq or ""), tostring(st.device_model or ""), tostring(st.hid_version or ""),
        tostring(st.remote_badge or ""), tostring(n_scan), tostring(n_paired),
    }, "|")
end
PanelDialog._statusSignature = statusSignature

function PanelDialog:startPolledTask(busy_msg, trigger_fn, opts)
    opts = opts or {}
    if self._task then
        self.feedback_text = "上一步仍在进行，可以取消或稍候"
        self.feedback_ok = nil
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return false
    end
    local ok_call, res, err = pcall(trigger_fn)
    if not ok_call then
        res, err = nil, res
    end
    if not res or err or res.ok == false then
        self.feedback_text = "操作失败: " .. tostring(err or (res and res.error) or "守护进程无响应")
        self.feedback_ok = false
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return false
    end
    self._task = {
        seq = tonumber(res.task_seq) or 0,
        kind = opts.kind,
        reload_config = opts.reload_config,
        started = os.time(),
    }
    self.feedback_text = busy_msg
    self.feedback_ok = nil
    self:rebuildLayout()
    self:refreshScreen("ui", false)
    self:ensureStatusPoller(PanelDialog.POLL_BUSY_SEC)
    return true
end

function PanelDialog:onCancelTask()
    if self.running then
        pcall(self.backend.cancelTask, self.backend)
    end
    self._task = nil
    self.feedback_text = "已取消当前操作"
    self.feedback_ok = nil
    self:rebuildLayout()
    self:refreshScreen("ui", false)
end

function PanelDialog:stopStatusPoller()
    if self._poll_fn then
        if type(UIManager.unschedule) == "function" then
            pcall(UIManager.unschedule, UIManager, self._poll_fn)
        end
        self._poll_fn = nil
    end
end

function PanelDialog:stopAutoConnectWatcher()
    if self._reconn_watch_fn then
        if type(UIManager.unschedule) == "function" then
            pcall(UIManager.unschedule, UIManager, self._reconn_watch_fn)
        end
        self._reconn_watch_fn = nil
    end
end

-- 启动服务后的有界自动重连观察器（最多 ~11 秒，连上/关窗/停服/开任务立即停止，零空闲轮询）
function PanelDialog:startAutoConnectWatcher(max_ticks)
    if self.closed or type(UIManager.scheduleIn) ~= "function" then
        return
    end
    self:stopAutoConnectWatcher()
    local remaining = tonumber(max_ticks) or 12
    local step_fn
    step_fn = function()
        if self._reconn_watch_fn ~= step_fn then
            return
        end
        self._reconn_watch_fn = nil
        if self.closed or self._task ~= nil then
            return
        end
        if not self.backend:isDaemonRunningFast() then
            return
        end
        local prev_sig = statusSignature(self.status)
        self:reloadData()
        local st = asTable(self.status)
        if st.connected then
            local dname = asString(st.device_name, asString(st.device_address, "遥控器"))
            self.feedback_text = "遥控器已自动连接：" .. dname
            self.feedback_ok = true
            self:rebuildLayout()
            self:refreshScreen("ui", false)
            return
        end
        local changed = statusSignature(self.status) ~= prev_sig
        remaining = remaining - 1
        if remaining > 0 then
            if changed then
                self:rebuildLayout()
                self:refreshScreen("ui", false)
            end
            self._reconn_watch_fn = step_fn
            UIManager:scheduleIn(0.9, step_fn)
        else
            if self.feedback_ok == nil then
                self.feedback_text = "服务已就绪，按一下遥控器任意键即可自动唤醒连接"
                self.feedback_ok = true
                changed = true
            end
            if changed then
                self:rebuildLayout()
                self:refreshScreen("ui", false)
            end
        end
    end
    self._reconn_watch_fn = step_fn
    UIManager:scheduleIn(0.8, step_fn)
end

function PanelDialog:ensureStatusPoller(delay)
    if self.closed or type(UIManager.scheduleIn) ~= "function" then
        return
    end
    self:stopStatusPoller()
    local fn
    fn = function()
        if self._poll_fn ~= fn then
            return
        end
        self._poll_fn = nil
        if self.closed then
            return
        end
        local ok, err = xpcall(function() self:pollStatusOnce() end, debug.traceback)
        if not ok then
            logger.warn("KRemote: status poll error:", err)
        end
        -- Zero idle HTTP polling: only continue polling while an explicit async task (_task) is running!
        if not self.closed and self.running and self._task ~= nil then
            self:ensureStatusPoller(PanelDialog.POLL_BUSY_SEC)
        end
    end
    self._poll_fn = fn
    UIManager:scheduleIn(delay or PanelDialog.POLL_BUSY_SEC, fn)
end

function PanelDialog:pollStatusOnce()
    local running = self.backend:isDaemonRunningFast()
    if not running then
        if self.running then
            self.running = false
            self.status = nil
            self._task = nil
            self:rebuildLayout()
            self:refreshScreen("ui", false)
        end
        return
    end
    self.running = true
    local st = self.backend:getStatus()
    if type(st) ~= "table" then
        -- Daemon busy / starting: keep last status, just enforce task timeout.
        if self._task and os.time() - self._task.started > PanelDialog.TASK_MAX_SEC then
            self._task = nil
            self.feedback_text = "操作超时，请重试"
            self.feedback_ok = false
            self:rebuildLayout()
            self:refreshScreen("ui", false)
        end
        return
    end
    local changed = statusSignature(st) ~= statusSignature(self.status)
    self.status = st
    local task = self._task
    if task then
        local seq = tonumber(st.task_seq) or 0
        local idle = (st.busy_task == nil or st.busy_task == "")
        if idle and seq >= task.seq then
            self._task = nil
            if type(st.task_message) == "string" and st.task_message ~= "" then
                self.feedback_text = st.task_message
            end
            self.feedback_ok = st.task_ok == true
            if task.kind == "scan" then
                self.scan_devices = asTable(st.scan_results)
                self.dev_page = 1
            end
            if task.reload_config then
                self.cfg = self.backend:getConfig()
            end
            changed = true
        elseif os.time() - task.started > PanelDialog.TASK_MAX_SEC then
            self._task = nil
            self.feedback_text = "操作超时，请重试"
            self.feedback_ok = false
            changed = true
        elseif type(st.task_message) == "string" and st.task_message ~= "" and st.task_message ~= self.feedback_text then
            self.feedback_text = st.task_message
            changed = true
        end
    end
    if changed then
        self:rebuildLayout()
        self:refreshScreen("ui", false)
    end
end

function PanelDialog:promptInput(title, current, hint, on_save, text_type)
    local dlg
    dlg = ChoiceDialog.editor{
        title = title,
        input = tostring(current or ""),
        text_type = text_type,
        input_hint = hint or "",
        buttons = {
            {
                {
                    text = "取消",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = "保存",
                    is_enter_default = true,
                    callback = function()
                        local val = dlg:getInputText()
                        UIManager:close(dlg)
                        on_save(val)
                    end,
                },
            },
        },
    }
    ChoiceDialog.showWindow(dlg)
    dlg:onShowKeyboard()
end

function PanelDialog:saveConfigField(mutator, ok_msg)
    local next_cfg
    if self.running then
        next_cfg = self.backend:getConfig()
    end
    next_cfg = next_cfg or self.cfg or self.backend:getConfig()
    mutator(next_cfg)
    local _, err = self.backend:saveConfig(next_cfg)
    self.cfg = next_cfg
    if err then
        self.feedback_text = "保存失败: " .. tostring(err)
        self.feedback_ok = false
    else
        self.feedback_text = ok_msg or "配置已保存并立即生效"
        self.feedback_ok = true
    end
    self:rebuildLayout()
    self:refreshScreen("ui", false)
end

-- ---------------------------------------------------------------------------
-- 动作处理
-- ---------------------------------------------------------------------------
function PanelDialog:onToggleService()
    local bt_follow = self:isBTFollowEnabled()
    if self.running then
        local busy_msg = bt_follow
            and "正在停止服务并关闭 Kindle 蓝牙..."
            or "正在停止服务并恢复 Kindle 原生蓝牙..."
        self:runAsyncAction(busy_msg, false, function()
            self:stopStatusPoller()
            self:stopAutoConnectWatcher()
            self._task = nil
            self.plugin:stopService(true)
            self:reloadData()
            self.feedback_text = self:isBTFollowEnabled()
                and "服务已停止，Kindle 蓝牙已同步关闭（不影响 Wi-Fi）"
                or "服务已停止，原生蓝牙已恢复"
            self.feedback_ok = true
        end)
    else
        self:runAsyncAction("正在启动 KRemote 蓝牙与语音服务...", false, function()
            local ok, out = self.plugin:startService(true)
            EventServer.setBTStateListener(self._bt_listener)
            self:reloadData()
            if ok then
                local st = asTable(self.status)
                local paired = asTable(asTable(self.cfg).devices)
                if st.connected then
                    local dname = asString(st.device_name, asString(st.device_address, "遥控器"))
                    self.feedback_text = "服务已启动，遥控器已自动连接：" .. dname
                    self.feedback_ok = true
                elseif #paired > 0 then
                    self.feedback_text = "服务已启动，正在自动重连遥控器（若遥控已休眠，按一下任意键即秒连）"
                    self.feedback_ok = nil
                    self:startAutoConnectWatcher(12)
                else
                    self.feedback_text = "服务已启动，请按住 G9N9N「返回+主页」3 秒后点扫描配对"
                    self.feedback_ok = true
                    self:startAutoConnectWatcher(2)
                end
            else
                self.feedback_text = "启动失败: " .. tostring(out)
                self.feedback_ok = false
            end
        end)
    end
end

function PanelDialog:onScanDevices()
    if not self.running then
        self.feedback_text = "请先点击右上 [启动服务] 再扫描蓝牙遥控器"
        self.feedback_ok = false
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return
    end
    self:startPolledTask("正在扫描 BLE 设备 (5s)... 请同时按住 G9N9N「返回+主页」3 秒", function()
        return self.backend:scan(5000)
    end, { kind = "scan" })
end

function PanelDialog:onPairDevice(dev)
    if not self.running then
        return
    end
    self:startPolledTask("正在连接并配对 " .. (dev.name ~= "" and dev.name or dev.address) .. "...", function()
        return self.backend:pair(dev.address, dev.addr_type, dev.name)
    end)
end

function PanelDialog:onConnectDevice(addr, addr_type)
    if not self.running then
        self.feedback_text = "请先启动服务后再连接遥控器"
        self.feedback_ok = false
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return
    end
    self:startPolledTask("正在重连遥控器... 请按一下遥控器任意键唤醒", function()
        return self.backend:connect(addr or "", addr_type or 0)
    end)
end

function PanelDialog:onDisconnectDevice()
    if not self.running then
        return
    end
    local _, err = self.backend:disconnect()
    self:reloadData()
    self.feedback_text = err and ("断开失败: " .. tostring(err)) or "已断开遥控器连接"
    self.feedback_ok = not err
    self:rebuildLayout()
    self:refreshScreen("ui", false)
end

function PanelDialog:onForgetDevice(addr)
    ChoiceDialog.notice{
        title = "解除遥控器配对？", cancel_selected = true,
        text = "下次使用时，需要同时按住遥控器的「返回」和「主页」键重新配对。",
        ok_text = "解除配对",
        cancel_text = "取消",
        ok_callback = function()
            if self.running then
                self:startPolledTask("正在清除绑定密钥...", function()
                    return self.backend:forget(addr or "")
                end, { reload_config = true })
            else
                self:saveConfigField(function(c)
                    local kept = {}
                    for _, d in ipairs(asTable(c.devices)) do
                        if type(d) == "table" and addr ~= "" and d.address ~= addr then
                            kept[#kept + 1] = d
                        end
                    end
                    c.devices = kept
                end, "已从本地配置移除遥控器")
            end
        end,
    }
end

function PanelDialog:onCheckBT()
    if self.running then
        self.feedback_text = "请先停止服务再运行蓝牙硬件独占自检"
        self.feedback_ok = false
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return
    end
    self:runAsyncAction("正在检查蓝牙硬件…", false, function()
        local ok, raw, parsed = self.backend:checkBT()
        if ok and parsed and parsed.hci_ok then
            local model = (parsed.probe and parsed.probe.model_name) or "Kindle PW6"
            local mac = parsed.local_bt_addr or "--"
            self.feedback_text = string.format("蓝牙自检通过 · %s · MAC %s", model, mac)
            self.feedback_ok = true
        else
            local err = (parsed and parsed.error) or raw
            self.feedback_text = "自检未通过: " .. tostring(err)
            self.feedback_ok = false
        end
    end)
end

function PanelDialog:openVoiceTestDialog()
    if self.running then
        self:reloadData()
    end
    return VoiceTestDialog.show{
        plugin = self.plugin,
        backend = self.backend,
        on_close_cb = function()
            if not self.closed then
                self:reloadData()
                self:rebuildLayout()
                self:refreshScreen("ui", false)
            end
        end,
    }
end

function PanelDialog:onTestAI()
    if not self.running then
        -- A standalone probe should never attach the current book to a test.
        AIChat.ask("请只回复「连接成功」。", { has_doc = false }, true)
        return
    end
    local function go()
        self:startPolledTask("正在测试 AI 连接…", function()
            return self.backend:testAI()
        end)
    end
    if self.plugin and self.plugin.ensureWifiReady then
        self.plugin:ensureWifiReady(go)
    else
        go()
    end
end

function PanelDialog:onShowLogs()
    ChoiceDialog.showText{
        title = "KRemote 运行日志",
        text = self.backend:getLogs(),
    }
end

function PanelDialog:clearSelectedKey()
    if not self.selected_key then
        return false
    end
    self.selected_key = nil
    self:rebuildLayout()
    self:refreshScreen("ui", false)
    return true
end

function PanelDialog:onTapBlank()
    if self.closed then
        return false
    end
    if self.selected_key then
        self:clearSelectedKey()
    end
    return true
end

function PanelDialog:onSwitchTab(next_tab)
    if next_tab == self.active_tab then
        return
    end
    self.selected_key = nil
    self.active_tab = next_tab
    self:rebuildLayout()
    -- The panel covers the screen. Leave ghosting cleanup to exit or manual refresh.
    self:refreshScreen("ui", false)
end

function PanelDialog:onPageDelta(delta)
    if self.active_tab == "devices" then
        local total = #self:mergedDeviceList()
        local total_pages = math.max(1, math.ceil(total / math.max(1, self.dev_per_page)))
        local np = self.dev_page + delta
        if np < 1 or np > total_pages then return false end
        self.dev_page = np
    elseif self.active_tab == "ai" then
        local total = #self:mergedAIChannelList()
        local total_pages = math.max(1, math.ceil(total / math.max(1, self.ai_per_page)))
        local np = self.ai_page + delta
        if np < 1 or np > total_pages then return false end
        self.ai_page = np
    elseif self.active_tab == "keys" then
        local gesture = delta > 0 and "long" or "click"
        if gesture == (self.map_gesture or "click") and not self.selected_key then return false end
        self.map_gesture = gesture
        self.selected_key = nil
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return true
    elseif self.active_tab == "voice" and (self._voice_total_pages or 1) > 1 then
        local np = self.voice_page + delta
        if np < 1 or np > self._voice_total_pages then return false end
        self.voice_page = np
    else
        return false
    end
    self:rebuildLayout()
    self:refreshScreen("ui", false)
    return true
end

function PanelDialog:onRemotePageTurn(delta)
    if self.closed then
        return false
    end
    local dir_name = (tonumber(delta) or 1) > 0 and "下一页" or "上一页"
    local step = (tonumber(delta) or 1) > 0 and 1 or -1
    if self:onPageDelta(step) then
        self.feedback_text = string.format("遥控按键生效：%s", dir_name)
        self.feedback_ok = true
        self:rebuildLayout()
        self:refreshScreen("ui", false)
        return true
    end
    self.feedback_text = string.format("遥控按键已响应：%s（返回书籍即可直接翻书）", dir_name)
    self.feedback_ok = true
    self:rebuildLayout()
    self:refreshScreen("ui", false)
    return true
end

function PanelDialog:onRemoteKey(btn)
    if self.closed then
        return false
    end
    if self.active_tab == "keys" and self._remote_map then
        if btn == "up" or btn == "down" then
            self.selected_key = self._remote_map:nextKey(self.selected_key, btn == "down" and 1 or -1)
            self:rebuildLayout()
            self:refreshScreen("ui", false)
            return true
        elseif btn == "ok" then
            local id = self.selected_key or self._remote_map:nextKey(nil, 1)
            if id == "voice" then
                self:onSwitchTab("voice")
                return true
            end
            local opts = {}
            local key_map = asTable(self.cfg and self.cfg.key_map)
            for _, gesture in ipairs({ "click", "long" }) do
                local entry = key_entries[id .. ":" .. gesture]
                if entry then
                    local action = key_map[entry.key]
                    opts[#opts+1] = {
                        text = (gesture == "click" and "单击　" or "长按　") .. findActionTitle(action),
                        active = gesture == (self.map_gesture or "click"),
                        callback = function() self:editMapKey(id, gesture) end,
                    }
                end
            end
            if #opts == 1 then opts[1].callback() else
                ChoiceDialog.show{ title = key_entries[id .. ":click"].name:match("^(.-) ·"), options = opts }
            end
            return true
        end
    end
    if btn == "down" then
        return self:onRemotePageTurn(1)
    elseif btn == "up" then
        return self:onRemotePageTurn(-1)
    elseif btn == "right" then
        local order = { "devices", "voice", "ai", "keys" }
        for i, k in ipairs(order) do
            if k == self.active_tab then
                self:onSwitchTab(order[i < #order and (i + 1) or 1])
                return true
            end
        end
    elseif btn == "left" then
        local order = { "devices", "voice", "ai", "keys" }
        for i, k in ipairs(order) do
            if k == self.active_tab then
                self:onSwitchTab(order[i > 1 and (i - 1) or #order])
                return true
            end
        end
    elseif btn == "back" then
        self:onClose()
        return true
    end
    return false
end

function PanelDialog:onSwipe(_, ges)
    if self.closed or not ges then
        return false
    end
    if ges.direction == "west" then
        return self:onPageDelta(1)
    elseif ges.direction == "east" then
        return self:onPageDelta(-1)
    end
    return false
end

function PanelDialog:mergedDeviceList()
    local list = {}
    local seen = {}
    local st = asTable(self.status)
    local active_addr = st.connected and asString(st.device_address, nil) or nil
    local cfg = asTable(self.cfg)
    local paired = asTable(cfg.devices)

    for _, d in ipairs(paired) do
        if type(d) == "table" and type(d.address) == "string" and d.address ~= "" then
            local addr = d.address
            seen[addr] = true
            list[#list + 1] = {
                address = addr,
                addr_type = tonumber(d.addr_type) or 0,
                name = asString(d.name, "已配对遥控器"),
                paired = true,
                connected = (active_addr == addr),
                is_g9n9n = true,
            }
        end
    end
    for _, sd in ipairs(asTable(self.scan_devices)) do
        if type(sd) == "table" and type(sd.address) == "string" and sd.address ~= "" and not seen[sd.address] then
            seen[sd.address] = true
            list[#list + 1] = {
                address = sd.address,
                addr_type = tonumber(sd.addr_type) or 0,
                name = asString(sd.name, "(未广播名称)"),
                rssi = tonumber(sd.rssi) or 0,
                paired = false,
                connected = false,
                is_g9n9n = sd.is_g9n9n == true,
            }
        end
    end
    return list
end

-- ---------------------------------------------------------------------------
-- 布局构建（Weink 纸白底 + 1-bit 半色调细线 + Hero 卡 + 自适应内容卡）
-- ---------------------------------------------------------------------------
function PanelDialog:showUpdateSettings(retry_after)
    return UpdateSource.show(self.backend, {
        on_changed = retry_after and function()
            self:checkUpdate()
        end or nil,
    })
end

function PanelDialog:restartKOReader()
    if not self.closed then
        self:onClose()
    end
    EventServer.stop()
    if self.plugin and self.plugin.settings and type(self.plugin.settings.flush) == "function" then
        pcall(function() self.plugin.settings:flush() end)
    end
    local function doRestart()
        if type(UIManager.restartKOReader) == "function" then
            UIManager:restartKOReader()
        elseif type(UIManager.quit) == "function" then
            UIManager:quit(85)
        end
    end
    local ui = (self.plugin and self.plugin.ui)
        or (package.loaded["apps/reader/readerui"] and package.loaded["apps/reader/readerui"].instance)
        or (package.loaded["apps/filemanager/filemanager"] and package.loaded["apps/filemanager/filemanager"].instance)
    if type(ui) == "table" and type(ui.menu) == "table" and type(ui.menu.exitOrRestart) == "function" then
        ui.menu:exitOrRestart(doRestart)
        return
    end
    if type(ui) == "table" and type(ui.onClose) == "function" then
        pcall(ui.onClose, ui)
    end
    doRestart()
end

function PanelDialog:checkUpdate()
    local function installed()
        if not self.closed then
            self:rebuildLayout()
            self:refreshScreen("ui", false)
        end
        ChoiceDialog.notice{
            title = "更新已安装", version = self._updated,
            text = "重启 KOReader 后，新版本就会生效。你的设置已保留。",
            cancel_text = "稍后重启",
            ok_text = "立即重启 KOReader",
            ok_callback = function()
                self:restartKOReader()
            end,
        }
    end
    if self._updated then return installed() end
    if self._update_progress or self.closed then return end
    local function failed(reason, retry)
        local text = tostring(reason)
        local detail
        local is_token_err = text:find("github.token", 1, true) or text:find("GitHub 令牌", 1, true)
        if is_token_err then
            text = "未找到可用的正式版。若是私有仓库，请检查下方文件中的只读令牌是否有效。"
            detail = "settings/kremote/github.token"
        else
            detail = "当前线路：" .. UpdateSource.label(self.backend)
        end
        ChoiceDialog.notice{
            title = retry and "无法检查更新" or "更新未完成",
            version = Backend.VERSION, text = text, detail = detail,
            cancel_text = is_token_err and "关闭" or "下载源",
            cancel_callback = (not is_token_err) and function() self:showUpdateSettings(retry) end or nil,
            ok_text = retry and "重新检查" or "知道了",
            ok_callback = retry and function() self:checkUpdate() end or nil,
        }
    end
    local function run(mode, release)
        if self.closed or self._update_progress then return end
        local trap = require("ui/trapper")
        local checking = mode == "check"
        trap:wrap(function()
            local cmd = self.backend:updateCommand(mode, release)
            local progress = ChoiceDialog.notice{
                busy = true, title = checking and "正在检查更新…" or "正在下载并校验更新…",
            }
            self._update_progress = progress
            local ok, done, raw = pcall(trap.dismissablePopen, trap, cmd, progress)
            self._update_progress = nil
            local cancelled = progress.closed
            progress.dismiss_callback = nil
            progress:close()
            if cancelled or self.closed then return end
            if not ok or not done then return failed("无法启动更新工具，请检查插件是否安装完整。", checking) end
            local valid, info = Backend.safeJsonDecode(raw)
            if not valid or type(info) ~= "table" then return failed("没有收到有效的更新信息。", checking) end
            if info.error then return failed(info.error, checking) end
            if checking then
                if info.version == Backend.VERSION then
                    local route = (type(info.source) == "string" and info.source ~= "") and info.source or UpdateSource.label(self.backend)
                    return ChoiceDialog.notice{
                        title = "已是最新版本", version = Backend.VERSION,
                        text = "你正在使用 KRemote 最新正式版。",
                        detail = "当前线路：" .. route .. " · 长按顶部「检查更新」也可切换下载源",
                        cancel_text = "下载源",
                        cancel_callback = function() self:showUpdateSettings(false) end,
                        ok_text = "知道了",
                    }
                end
                if not info.version or not info.digest then return failed("版本信息不完整。", true) end
                local notes = trimStr(info.notes):gsub("^%- ", "•  "):gsub("\n%- ", "\n•  ")
                local detail = "保留个人设置和上一版插件。" .. (notes:find("重启", 1, true) and "" or "安装后请重启 KOReader。")
                if type(info.source) == "string" and info.source ~= "" then
                    detail = detail .. "\n下载线路：" .. info.source
                end
                ChoiceDialog.notice{
                    title = "发现新版本", version = info.version,
                    text = notes ~= "" and notes or "KRemote 有新版本可用。",
                    detail = detail,
                    cancel_text = "稍后再说", ok_text = "下载并安装", cancel_selected = true,
                    ok_callback = function() run("download", info) end,
                }
                return
            end
            -- Only swap directories after a completed, uncancelled download.
            local pipe = io.popen(self.backend:updateCommand("install", release))
            if not pipe then return failed("无法启动安装工具。") end
            local decoded, result = Backend.safeJsonDecode(pipe:read("*a"))
            pipe:close()
            if not decoded or type(result) ~= "table" then return failed("未收到安装结果，请检查插件目录。") end
            if result.error then return failed(result.error) end
            self._updated = result.version or release.version
            installed()
        end)
    end
    local function check() run("check") end
    if self.plugin and self.plugin.ensureWifiReady then self.plugin:ensureWifiReady(check) else check() end
end

function PanelDialog:buildHeaderBar(content_w)
    local update_label = self._updated
        and (self._updated .. " · 重启生效")
        or (Backend.VERSION .. " · 检查更新")
    local left_col = HorizontalGroup:new{
        align = "center",
        Widgets.label("KRemote", 19, true, Theme.color.ink),
        Widgets.hspace(8),
        Widgets.pill_button{
            id = "check_update", text = update_label,
            size = 11, height = Theme.dp(28), pad_h = Theme.dp(8),
            callback = function()
                self:clearSelectedKey()
                self:checkUpdate()
            end,
            hold_callback = function()
                self:clearSelectedKey()
                self:showUpdateSettings(false)
            end,
        },
    }
    local btn_h = Theme.dp(32)
    local right_col = HorizontalGroup:new{
        align = "center",
        Widgets.pill_button{
            id = "open_ai_chat",
            text = "AI 工具",
            size = 12,
            height = btn_h,
            pad_h = Theme.dp(10),
            callback = function()
                self:clearSelectedKey()
                AIChat.openToolbox()
            end,
        },
        Widgets.hspace(6),
        Widgets.pill_button{
            id = "appearance",
            text = "外观",
            size = 12,
            height = btn_h,
            pad_h = Theme.dp(10),
            callback = function()
                self:clearSelectedKey()
                self.plugin:openAppearance()
            end,
        },
        Widgets.hspace(6),
        Widgets.pill_button{
            id = "logs",
            text = "日志",
            size = 12,
            height = btn_h,
            pad_h = Theme.dp(10),
            callback = function()
                self:clearSelectedKey()
                self:onShowLogs()
            end,
        },
        Widgets.hspace(6),
        Widgets.pill_button{
            id = "close",
            text = "关闭 ×",
            size = 12,
            height = btn_h,
            pad_h = Theme.dp(10),
            callback = function()
                self:onClose()
            end,
        },
    }
    return VerticalGroup:new{
        align = "left",
        Widgets.row_pair(content_w, left_col, right_col, "center"),
        Widgets.vspace(8),
        Widgets.hairline(content_w, Theme.color.hair),
    }
end

function PanelDialog:buildHeroCard(card_w, _, pad_v)
    local hero_border = math.max(2, Theme.dp(1.5))
    local pad_h = Theme.dp(Theme.METRICS.card_pad_h)
    local inner_w = math.max(200, card_w - 2 * pad_h - 2 * hero_border)

    local st = asTable(self.status)
    local running = self.running == true
    local cfg = asTable(self.cfg)
    local asr = asTable(cfg.asr)
    local devs = asTable(cfg.devices)
    local preset = findPresetInfo(asr.preset)

    local hw_info = VoiceTestDialog.describeRemote(st, running)
    local line1
    if running and st.connected then
        local dev_label = asString(st.device_name, asString(st.device_address, "G9N9N"))
        line1 = string.format("● 已连接 · %s", dev_label)
    elseif running then
        line1 = "● 服务运行中 · 等待遥控器唤醒或扫描配对"
    else
        line1 = self:isBTFollowEnabled()
            and "○ 遥控服务已停止 · 蓝牙已关闭"
            or "○ 遥控服务已停止 · 系统蓝牙待命"
    end

    local active_ai = AIChat.resolveActiveProvider(cfg)
    local line2 = string.format("语音 · %s　 AI · %s（%s）",
        preset.full,
        asString(active_ai.source_label, "AI"),
        asString(active_ai.model, "--"))

    local line3
    local last_txt = asString(st.last_transcript)
    if running and st.connected then
        if last_txt ~= "" then
            line3 = string.format("最近识别 (%dms): “%s”", tonumber(st.last_asr_ms) or 0, last_txt)
        else
            line3 = hw_info.capability_line
        end
    elseif running and last_txt ~= "" then
        line3 = string.format("最近识别 (%dms): “%s”", tonumber(st.last_asr_ms) or 0, last_txt)
    elseif #devs > 0 and type(devs[1]) == "table" then
        local first_dev = devs[1]
        line3 = "已配对 · " .. asString(first_dev.name, asString(first_dev.address, "G9N9N"))
    else
        line3 = "同时按住「返回」和「主页」3 秒，等指示灯闪烁"
    end

    local btn_w = Theme.dp(Theme.METRICS.hero_btn_w)
    local btn_h = Theme.dp(Theme.METRICS.hero_btn_h)
    local left_max_w = math.max(120, inner_w - btn_w - Theme.dp(12))

    local info_col = VerticalGroup:new{
        align = "left",
        Widgets.label(line1, 17, true, Theme.color.ink, left_max_w),
        Widgets.vspace(5),
        Widgets.label(line2, 13, true, Theme.color.ink, left_max_w),
        Widgets.vspace(3),
        Widgets.label(line3, 12, false, Theme.color.muted, left_max_w),
    }

    local toggle_btn = Widgets.pill_button{
        id = "toggle_service",
        text = running and "停止服务" or "启动服务",
        style = running and "outline_strong" or "solid",
        size = 15,
        width = btn_w,
        height = btn_h,
        callback = function()
            self.selected_key = nil
            self:onToggleService()
        end,
    }
    local top_row = Widgets.row_pair(inner_w, info_col, toggle_btn, "center")

    -- 浅底状态反馈横幅 + 右侧快捷动作
    local banner_pad_h = Theme.dp(10)
    local banner_pad_v = Theme.dp(8)
    local busy = self._task ~= nil
    local quick_btn = Widgets.pill_button{
        id = "hero_quick_btn",
        text = busy and "取消" or (running and "扫描配对" or "蓝牙自检"),
        size = 12,
        height = Theme.dp(28),
        pad_h = Theme.dp(10),
        solid_border = true,
        border_color = Theme.color.ink,
        callback = function()
            if self._task then
                self:onCancelTask()
            elseif running then
                self:onScanDevices()
            else
                self:onCheckBT()
            end
        end,
    }
    local q_w = quick_btn:getSize().w
    local status_max_w = math.max(100, inner_w - 2 * banner_pad_h - q_w - Theme.dp(12))

    local banner_text = asString(self.feedback_text)
    if banner_text == "" then
        local last_err = asString(st.last_error)
        if running and last_err ~= "" then
            banner_text = "× " .. last_err
        elseif running and st.connected then
            banner_text = "遥控器已就绪，可在「按键映射」中修改操作"
        elseif #devs > 0 then
            banner_text = running and "按遥控器任意键重新连接" or "启动服务后，按遥控器任意键重新连接"
        else
            banner_text = running and "指示灯闪烁时，点「扫描配对」" or "首次配对前，请先启动遥控服务"
        end
    elseif self.feedback_ok == true and not banner_text:match("^✓") then
        banner_text = "✓ " .. banner_text
    elseif self.feedback_ok == false and not banner_text:match("^×") then
        banner_text = "× " .. banner_text
    end

    local status_lbl = Widgets.label(banner_text, 12, self.feedback_ok ~= nil, Theme.color.ink, status_max_w)
    local banner_inner = Widgets.row_pair(inner_w - 2 * banner_pad_h, status_lbl, quick_btn, "center")
    local banner = FrameContainer:new{
        width = inner_w,
        bordersize = 0,
        radius = Theme.dp(Theme.RADIUS.control),
        background = Theme.color.tint,
        padding_top = banner_pad_v,
        padding_bottom = banner_pad_v,
        padding_left = banner_pad_h,
        padding_right = banner_pad_h,
        margin = 0,
        banner_inner,
    }

    local content = VerticalGroup:new{
        align = "left",
        top_row,
        Widgets.vspace(10),
        banner,
    }
    return Widgets.card(card_w, content, {
        hero = true,
        pad_v = pad_v,
    })
end

function PanelDialog:buildTabBar(card_w, compact)
    local h = compact and Theme.dp(34) or Theme.dp(38)
    return Widgets.capsule_selector{
        id_prefix = "tab",
        items = TAB_ITEMS,
        active = self.active_tab,
        width = card_w,
        height = h,
        size = 13,
        on_select = function(key)
            self:onSwitchTab(key)
        end,
    }
end

function PanelDialog:buildPagerControls(page, total_pages, prefix, btn_h)
    if total_pages <= 1 then
        return nil
    end
    return HorizontalGroup:new{
        align = "center",
        Widgets.pill_button{
            id = prefix .. "_prev",
            text = "<",
            size = 12,
            width = Theme.dp(28),
            height = btn_h,
            callback = function()
                self:onPageDelta(-1)
            end,
        },
        Widgets.hspace(4),
        Widgets.label(string.format("%d/%d", page, total_pages), 12, true, Theme.color.ink),
        Widgets.hspace(4),
        Widgets.pill_button{
            id = prefix .. "_next",
            text = ">",
            size = 12,
            width = Theme.dp(28),
            height = btn_h,
            callback = function()
                self:onPageDelta(1)
            end,
        },
    }
end

-- ---------------------------------------------------------------------------
-- Tab 1: 遥控设备
-- ---------------------------------------------------------------------------
function PanelDialog:buildDevicesHeader(inner_w, total_devs, total_pages)
    local btn_h = Theme.dp(30)
    local actions = HorizontalGroup:new{
        align = "center",
        Widgets.pill_button{
            id = "dev_reconnect",
            text = "重连",
            size = 11,
            height = btn_h,
            pad_h = Theme.dp(9),
            callback = function()
                self:onConnectDevice("", 0)
            end,
        },
        Widgets.hspace(5),
        Widgets.pill_button{
            id = "dev_disconnect",
            text = "断开",
            size = 11,
            height = btn_h,
            pad_h = Theme.dp(9),
            callback = function()
                self:onDisconnectDevice()
            end,
        },
        Widgets.hspace(5),
        Widgets.pill_button{
            id = "dev_scan",
            text = "+ 扫描",
            style = "solid",
            size = 11,
            height = btn_h,
            pad_h = Theme.dp(10),
            callback = function()
                self:onScanDevices()
            end,
        },
    }
    local pager = self:buildPagerControls(self.dev_page, total_pages, "dev", btn_h)
    if pager then
        actions[#actions + 1] = Widgets.hspace(5)
        actions[#actions + 1] = pager
    end

    local title_max_w = math.max(Theme.dp(80), inner_w - actions:getSize().w - Theme.dp(8))
    local title_lbl = Widgets.label(string.format("蓝牙遥控器 (%d)", total_devs), 15, true, Theme.color.ink, title_max_w)
    return VerticalGroup:new{
        align = "left",
        Widgets.row_pair(inner_w, title_lbl, actions, "center"),
        Widgets.vspace(8),
        Widgets.hairline(inner_w, Theme.color.hair),
    }
end

function PanelDialog:buildDeviceRow(dev, inner_w, row_h)
    local right_ops = HorizontalGroup:new{ align = "center" }
    if dev.paired then
        if dev.connected then
            right_ops[#right_ops + 1] = Widgets.pill_button{
                id = "dev_disc:" .. dev.address,
                text = "已连接",
                style = "outline_strong",
                size = 11,
                width = Theme.dp(66),
                height = Theme.dp(28),
                callback = function()
                    self:onDisconnectDevice()
                end,
            }
        else
            right_ops[#right_ops + 1] = Widgets.pill_button{
                id = "dev_conn:" .. dev.address,
                text = "连接",
                style = "solid",
                size = 11,
                width = Theme.dp(60),
                height = Theme.dp(28),
                callback = function()
                    self:onConnectDevice(dev.address, dev.addr_type)
                end,
            }
        end
        right_ops[#right_ops + 1] = Widgets.hspace(6)
        right_ops[#right_ops + 1] = Widgets.pill_button{
            id = "dev_forget:" .. dev.address,
            text = "忘",
            size = 11,
            height = Theme.dp(28),
            pad_h = Theme.dp(9),
            callback = function()
                self:onForgetDevice(dev.address)
            end,
        }
    else
        right_ops[#right_ops + 1] = Widgets.pill_button{
            id = "dev_pair:" .. dev.address,
            text = "配对连接",
            style = dev.is_g9n9n and "solid" or "default",
            size = 11,
            height = Theme.dp(28),
            pad_h = Theme.dp(10),
            callback = function()
                self:onPairDevice(dev)
            end,
        }
    end

    local right_w = right_ops:getSize().w
    local left_w = math.max(100, inner_w - right_w - Theme.dp(10))
    local bullet = dev.connected and "◉" or (dev.paired and "●" or "○")
    local rec = (not dev.paired and dev.is_g9n9n) and "  ★推荐 G9N9N" or ""
    local bold = dev.connected or dev.is_g9n9n
    local marker = Widgets.label(bullet, 14, bold, Theme.color.ink)
    local indent = marker:getSize().w + Theme.dp(5)
    local text_w = math.max(1, left_w - indent)
    local sub_tag
    local batt_badge
    if dev.paired then
        if dev.connected then
            local st = asTable(self.status)
            local hw_info = VoiceTestDialog.describeRemote(st, self.running)
            local mode_tag = hw_info.hands_free_supported and "支持单点与按住说话"
                or (st.voice_ready and "仅支持按住说话" or "仅按键无语音")
            local batt_num = tonumber(st.battery_level)
            if batt_num and batt_num >= 0 then
                batt_badge = Widgets.battery_badge(batt_num)
            end
            sub_tag = string.format("已连接 · %s · %s", hw_info.badge, mode_tag)
        else
            sub_tag = "已配对 · 按遥控器任意键唤醒"
        end
    else
        sub_tag = string.format("未配对 · 信号 %d dBm", tonumber(dev.rssi) or 0)
    end

    local badge_gap = Theme.dp(6)
    local badge_w = batt_badge and (badge_gap + batt_badge:getSize().w) or 0
    local title = HorizontalGroup:new{
        align = "center",
        marker,
        Widgets.hspace(5),
        Widgets.label(dev.name .. rec, 14, bold, Theme.color.ink, math.max(1, text_w - badge_w)),
    }
    if batt_badge then
        title[#title + 1] = HorizontalSpan:new{ width = badge_gap }
        title[#title + 1] = batt_badge
    end

    local text_col = VerticalGroup:new{
        align = "left",
        title,
        Widgets.vspace(2),
        HorizontalGroup:new{
            HorizontalSpan:new{ width = indent },
            Widgets.label(sub_tag, 11, false, Theme.color.muted, text_w),
        },
    }

    local left_box = CenterContainer:new{
        dimen = Geom:new{ w = left_w, h = row_h },
        HorizontalGroup:new{
            align = "center",
            text_col,
            HorizontalSpan:new{ width = math.max(0, left_w - text_col:getSize().w) },
        },
    }
    return Widgets.row_pair(inner_w, left_box, right_ops, "center")
end

function PanelDialog:showRemoteInputSettings()
    local dialog
    local function toggle(key, label, default_on)
        local entry = { keep_open = true }
        local function render()
            local val = self.plugin and self.plugin:getPref(key)
            if val == nil then
                entry.active = default_on == true
            else
                entry.active = val == true
            end
            entry.text = label .. (entry.active and "　开" or "　关")
        end
        entry.callback = function()
            if self.plugin then self.plugin:setPref(key, not entry.active) end
            render()
            dialog:rebuild()
            dialog:repaintCard()
        end
        render()
        return entry
    end
    dialog = ChoiceDialog.show{
        title = "远程输入", cancel_text = "完成",
        subtitle = "默认免码，发送后直接填入当前输入框。仅在可信 Wi-Fi 下使用。",
        options = {
            toggle("lan_input_icon", "在输入框标题栏显示图标", true),
            toggle("lan_input_swipe", "输入框内右滑打开远程输入", true),
            toggle("lan_input_pin", "使用 6 位配对码", false),
            toggle("lan_input_confirm", "写入前在阅读器上确认", false),
        },
    }
end

function PanelDialog:buildDevicesFooter(inner_w)
    local stop_on_exit = (not self.plugin) or (self.plugin:getPref("stop_on_exit") ~= false)
    local bt_follow = self:isBTFollowEnabled()
    local ui_nav_on = (not self.plugin) or (self.plugin:getPref("ui_nav_enabled") ~= false)
    local voice_cmds = (not self.plugin) or (self.plugin:getPref("voice_commands") ~= false)
    local no_input = (self.plugin and self.plugin:getPref("no_input_mode")) or "ai_chat"

    local gap = Theme.dp(8)
    local w3a = math.floor((inner_w - gap * 2) / 3)
    local w3b = w3a
    local w3c = math.max(w3a, inner_w - w3a - w3b - gap * 2)
    local th = Theme.dp(32)

    return VerticalGroup:new{
        align = "left",
        Widgets.vspace(6),
        Widgets.hairline(inner_w, Theme.color.hair),
        Widgets.vspace(8),
        HorizontalGroup:new{
            align = "center",
            Widgets.toggle_pill("pref_stop_exit", "退出关服务", stop_on_exit, w3a, th, function()
                if self.plugin then
                    self.plugin:setPref("stop_on_exit", not stop_on_exit)
                end
                self:rebuildLayout()
                self:refreshScreen("ui", false)
            end),
            HorizontalSpan:new{ width = gap },
            Widgets.toggle_pill("pref_bt_follow", "随服关蓝牙", bt_follow, w3b, th, function()
                local next_follow = not bt_follow
                if self.plugin then
                    self.plugin:setPref("bt_follow_service", next_follow)
                end
                local msg
                if next_follow then
                    msg = self.running
                        and "已开启：停止 KRemote 时将自动关闭 Kindle 蓝牙（不影响 Wi-Fi）"
                        or "已开启：已关闭 Kindle 蓝牙（省电模式，不影响 Wi-Fi）"
                else
                    msg = self.running
                        and "已切换：停止 KRemote 后将恢复 Kindle 原生蓝牙"
                        or "已恢复 Kindle 原生蓝牙（供蓝牙耳机 / Audible 使用）"
                end
                self:saveConfigField(function(c)
                    c.restore_stock_bt_on_exit = not next_follow
                end, msg)
                if not self.running and self.backend then
                    if next_follow and type(self.backend.powerOffBTAsync) == "function" then
                        pcall(self.backend.powerOffBTAsync, self.backend)
                    elseif (not next_follow) and type(self.backend.restoreStockBTAsync) == "function" then
                        pcall(self.backend.restoreStockBTAsync, self.backend)
                    end
                end
            end),
            HorizontalSpan:new{ width = gap },
            Widgets.toggle_pill("pref_ui_nav", "界面遥控", ui_nav_on, w3c, th, function()
                local next_nav = not ui_nav_on
                if self.plugin then
                    self.plugin:setPref("ui_nav_enabled", next_nav)
                end
                UINav.setEnabled(next_nav)
                self.feedback_text = next_nav
                    and "已开启界面小圆环遥控：书架/菜单/微信读书/弹窗均可移动圆环指针 + OK 点击"
                    or "已关闭界面遥控：遥控器仅在书籍阅读正文内生效"
                self.feedback_ok = true
                self:rebuildLayout()
                self:refreshScreen("ui", false)
            end),
        },
        Widgets.vspace(6),
        HorizontalGroup:new{
            align = "center",
            Widgets.toggle_pill("pref_voice_cmd", "语音指令", voice_cmds, w3a, th, function()
                if self.plugin then
                    self.plugin:setPref("voice_commands", not voice_cmds)
                end
                self:rebuildLayout()
                self:refreshScreen("ui", false)
            end),
            HorizontalSpan:new{ width = gap },
            Widgets.pill_button{
                id = "pref_no_input",
                text = "无框:" .. (NO_INPUT_LABELS[no_input] or "问 AI") .. " ▾",
                style = "default",
                size = 12,
                width = w3b,
                height = th,
                callback = function()
                    ChoiceDialog.show{
                        title = "无输入框时的语音处理方式",
                        subtitle = "当未打开输入框（且未处于光标语音记想法态）时",
                        options = {
                            {
                                text = "直接向 AI 提问（自动携带书名/本页/选中段落上下文）",
                                active = (no_input == "ai_chat"),
                                callback = function()
                                    if self.plugin then self.plugin:setPref("no_input_mode", "ai_chat") end
                                    self:rebuildLayout()
                                    self:refreshScreen("ui", false)
                                end,
                            },
                            {
                                text = "直接发起当前书籍全文搜索",
                                active = (no_input == "search"),
                                callback = function()
                                    if self.plugin then self.plugin:setPref("no_input_mode", "search") end
                                    self:rebuildLayout()
                                    self:refreshScreen("ui", false)
                                end,
                            },
                            {
                                text = "仅写入剪贴板并顶部提示",
                                active = (no_input == "clipboard"),
                                callback = function()
                                    if self.plugin then self.plugin:setPref("no_input_mode", "clipboard") end
                                    self:rebuildLayout()
                                    self:refreshScreen("ui", false)
                                end,
                            },
                            {
                                text = "弹出传统语音速记窗",
                                active = (no_input == "quick_note"),
                                callback = function()
                                    if self.plugin then self.plugin:setPref("no_input_mode", "quick_note") end
                                    self:rebuildLayout()
                                    self:refreshScreen("ui", false)
                                end,
                            },
                        },
                    }
                end,
            },
            HorizontalSpan:new{ width = gap },
            Widgets.pill_button{
                id = "pref_lan_input", text = "远程输入 ▾", size = 12,
                width = w3c, height = th, style = "default",
                callback = function() self:showRemoteInputSettings() end,
            },
        },
    }
end

function PanelDialog:buildDevicesCard(card_w, inner_w, card_pad_v, avail_h, compact)
    local devs = self:mergedDeviceList()
    local total = #devs
    local footer = self:buildDevicesFooter(inner_w)
    local est_head = self:buildDevicesHeader(inner_w, total, 2)
    local border = math.max(1, Theme.dp(1))
    local chrome_h = 2 * card_pad_v + 2 * border + est_head:getSize().h + footer:getSize().h + Theme.dp(4)
    local row_h = compact and Theme.dp(46) or Theme.dp(Theme.METRICS.row_h)
    local sep_h = math.max(1, Theme.dp(1))
    self.dev_per_page = math.max(1, math.floor((avail_h - chrome_h) / (row_h + sep_h)))

    local total_pages = math.max(1, math.ceil(total / self.dev_per_page))
    if self.dev_page > total_pages then self.dev_page = total_pages end
    if self.dev_page < 1 then self.dev_page = 1 end

    local body = VerticalGroup:new{
        align = "left",
        self:buildDevicesHeader(inner_w, total, total_pages),
    }

    if total == 0 then
        local empty_h = math.max(row_h + Theme.dp(24), avail_h - chrome_h)
        body[#body + 1] = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = empty_h },
            VerticalGroup:new{
                align = "center",
                Widgets.label("暂未绑定遥控器 · 同时按住 G9N9N「返回+主页」3秒进入配对", 13, false, Theme.color.muted, inner_w - Theme.dp(16)),
                Widgets.vspace(10),
                Widgets.pill_button{
                    id = "empty_scan",
                    text = "开始扫描 G9N9N 遥控器",
                    style = "solid",
                    size = 13,
                    callback = function()
                        self:onScanDevices()
                    end,
                },
            },
        }
    else
        local start_i = (self.dev_page - 1) * self.dev_per_page + 1
        local end_i = math.min(total, start_i + self.dev_per_page - 1)
        for i = start_i, end_i do
            if i > start_i then
                body[#body + 1] = Widgets.hairline(inner_w, Theme.color.hair)
            end
            body[#body + 1] = self:buildDeviceRow(devs[i], inner_w, row_h)
        end
    end

    body[#body + 1] = footer
    return Widgets.card(card_w, body, { pad_v = card_pad_v })
end

-- ---------------------------------------------------------------------------
-- Tab 2: 语音识别
-- ---------------------------------------------------------------------------
function PanelDialog:chooseSpeechService()
    local current = asTable(self.cfg.asr)
    local options = {}
    for _, p in ipairs(ASRProfiles.presets) do
        options[#options+1] = {
            text = p.full, active = p.key == ASRProfiles.key(current.preset),
            callback = function()
                self:saveConfigField(function(c) ASRProfiles.select(c, p.key) end, "语音识别已切换到 " .. p.full)
            end,
        }
    end
    ChoiceDialog.show{ title = "选择语音识别服务", subtitle = "豆包、科大讯飞边录边传。百炼和腾讯云可切换模式", options = options }
end

function PanelDialog:chooseBailianModel()
    local current = self.cfg.asr.preset
    local options = {}
    for _, item in ipairs(ASRProfiles.bailianModels) do
        options[#options+1] = {
            text = item.label, active = current == item.key,
            callback = function()
                self:saveConfigField(function(c)
                    if c.asr.preset == current then ASRProfiles.setBailianModel(c.asr, item.key) end
                end, "阿里云百炼 · " .. item.label)
            end,
        }
    end
    ChoiceDialog.show{ title = "阿里云百炼 · 识别模型",
        subtitle = "各模型额度独立。实时会边录边传，切换时自动匹配接口", options = options }
end

function PanelDialog:editSpeechFields(fields, title, cursor, parameters)
    local speech = asTable(self.cfg.asr)
    local id = speech.preset or "siliconflow"
    local options = {}
    if parameters and ASRProfiles.key(id) == "qwen" then
        options[1] = {
            text = "识别模型　" .. ASRProfiles.find(id).label,
            callback = function() self:chooseBailianModel() end,
        }
    end
    for _, f in ipairs(fields) do
        local i = #options + 1
        local name, label, hint, secret = unpack(f)
        local value = tostring(speech[name] or (name == "timeout_s" and 18 or ""))
        local display = secret and "已填写" or value
        if value == "" then display = "未填写" end
        options[i] = {
            text = label .. "　" .. display,
            callback = function()
                self:promptInput(label, value, hint, function(v)
                    v = trimStr(v)
                    if name == "timeout_s" then
                        v = tonumber(v)
                        if not v or v < 1 or v > 150 or v ~= math.floor(v) then
                            VoiceInject.showToast("等待时间请填 1 至 150 的整数", 2, "!")
                            return
                        end
                    elseif name == "endpoint" then
                        local live = ASRProfiles.find(id).endpoint:match("^wss:")
                        if not ((live and v:match("^wss://[^/ ]+")) or (not live and v:match("^https?://[^/ ]+"))) then
                            VoiceInject.showToast(live and "请输入 wss:// 接口地址" or "请输入 http:// 或 https:// 接口地址", 2, "!")
                            return
                        end
                    elseif name == "model" and v == "" then
                        v = ASRProfiles.find(id).model
                    end
                    self:saveConfigField(function(c)
                        if (c.asr.preset or "siliconflow") ~= id then return end
                        if name == "endpoint" then ASRProfiles.setEndpoint(c.asr, v)
                        else c.asr[name] = v end
                    end, label .. " 已保存")
                    if #options > 1 then self:editSpeechFields(fields, title, math.min(i+1, #options), parameters) end
                end, secret and "password" or nil)
            end,
        }
    end
    if parameters and ASRProfiles.key(id) == "tencent" then
        local live = id == "tencent_live"
        options[#options+1] = {
            text = live and "切回自动选择（录完上传）" or "改用实时识别（边录边传）",
            callback = function()
                self:saveConfigField(function(c)
                    if c.asr.preset == id then ASRProfiles.setTencentLive(c.asr, not live) end
                end, live and "腾讯云已切回自动选择" or "腾讯云已启用实时识别")
            end,
        }
    end
    if #options == 1 then return options[1].callback() end
    local notes = {
        tencent = "60 秒内用一句话，超过 60 秒自动用极速版",
        tencent_live = "实时识别会在录音过程中上传语音",
        xfyun = not parameters and "按讯飞「Websocket服务接口认证信息」从上到下填写" or nil,
        wechat = "填 AppID 和 AppSecret，或只填 access_token",
        custom = "支持完整语音转写接口或 /v1 基址",
        doubao_file = "录音将发到自备中转服务，直连请选择豆包流式",
    }
    ChoiceDialog.show{ title = title .. " · " .. ASRProfiles.find(id).full,
        subtitle = notes[id] or "逐项保存，完成后返回", options = options, cursor_idx = cursor }
end

function PanelDialog:showSpeechQuota()
    local info = ASRProfiles.quota(asTable(self.cfg.asr))
    if info.url then
        info.ok_text, info.cancel_text = "控制台二维码", "关闭"
        info.ok_callback = function()
            local ok, qr = pcall(function()
                local side = math.min(Theme.dp(300), math.floor(math.min(Theme.screenWidth(), Theme.screenHeight()) * 0.8))
                return require("ui/widget/qrmessage"):new{ text = info.url, width = side, height = side }
            end)
            if ok then UIManager:show(qr)
            else ChoiceDialog.notice{ title = "控制台地址", text = info.url } end
        end
    end
    ChoiceDialog.notice(info)
end

function PanelDialog:buildVoiceCard(card_w, inner_w, card_pad_v, avail_h, compact)
    local cfg = asTable(self.cfg)
    local asr = asTable(cfg.asr)
    local label_w = Theme.dp(72)
    local seg_w = math.max(150, inner_w - label_w - Theme.dp(8))
    local ctrl_h = compact and Theme.dp(32) or Theme.dp(Theme.METRICS.ctrl_h)
    local gap_v = compact and 6 or 9

    local id = asr.preset or "siliconflow"
    local pre = ASRProfiles.find(id)
    local quota_w = math.min(Theme.dp(82), math.floor(seg_w * 0.36))
    local preset_row = HorizontalGroup:new{
        align = "center",
        CenterContainer:new{
            dimen = Geom:new{ w = label_w, h = ctrl_h },
            Widgets.label("识别服务", 13, true, Theme.color.ink, label_w),
        },
        Widgets.hspace(8),
        Widgets.pill_button{
            id = "choose_asr_service", text = pre.full .. "  ▾", width = seg_w - quota_w - Theme.dp(6),
            size = 12, height = ctrl_h, style = "outline_strong",
            callback = function() self:chooseSpeechService() end,
        },
        Widgets.hspace(6),
        Widgets.pill_button{
            id = "asr_quota", text = "额度说明", width = quota_w,
            size = 12, height = ctrl_h, style = "default",
            callback = function() self:showSpeechQuota() end,
        },
    }

    local hw_info = VoiceTestDialog.describeRemote(self.status, self.running)
    local compat_locked_hold = hw_info.connected and (not hw_info.hands_free_supported) and (asTable(self.status).voice_ready == true)
    local effective_voice_mode = compat_locked_hold and "hold" or (cfg.voice_mode or "smart_toggle")

    local mode_row = HorizontalGroup:new{
        align = "center",
        CenterContainer:new{
            dimen = Geom:new{ w = label_w, h = ctrl_h },
            Widgets.label("语音触发", 13, true, Theme.color.ink, label_w),
        },
        Widgets.hspace(8),
        Widgets.capsule_selector{
            id_prefix = "voice_mode",
            items = VOICE_MODE_ITEMS,
            active = effective_voice_mode,
            width = seg_w,
            height = ctrl_h,
            size = 12,
            on_select = function(key)
                if compat_locked_hold and key ~= "hold" then
                    self.feedback_text = string.format("当前连接的 %s 不支持单点免提，已自动锁定为「按住说话」（原装 0x0110 可用单点）", hw_info.badge)
                    self.feedback_ok = false
                    self:rebuildLayout()
                    self:refreshScreen("ui", false)
                    return
                end
                self:saveConfigField(function(c)
                    c.voice_mode = key
                end, "语音触发模式已切换为: " .. findVoiceModeLabel(key))
            end,
        },
    }

    local gain_val = tonumber(cfg.voice_gain_db) or 6
    local gain_row = HorizontalGroup:new{
        align = "center",
        CenterContainer:new{
            dimen = Geom:new{ w = label_w, h = ctrl_h },
            Widgets.label("拾音增益", 13, true, Theme.color.ink, label_w),
        },
        Widgets.hspace(8),
        Widgets.capsule_selector{
            id_prefix = "voice_gain",
            items = GAIN_ITEMS,
            active = gain_val,
            width = seg_w,
            height = ctrl_h,
            size = 12,
            on_select = function(key)
                self:saveConfigField(function(c)
                    c.voice_gain_db = key
                end, string.format("麦克风增益已调为 +%d dB", key))
            end,
        },
    }

    local function makeSettingRow(id, title, sub, btns)
        local rh = compact and Theme.dp(42) or Theme.dp(48)
        local right_w = btns:getSize().w
        local left_w = math.max(100, inner_w - right_w - Theme.dp(10))
        local col = VerticalGroup:new{
            align = "left",
            Widgets.label(title, 14, true, Theme.color.ink, left_w),
            Widgets.vspace(2),
            Widgets.label(sub, 11, false, Theme.color.muted, left_w),
        }
        return Widgets.row_pair(inner_w, CenterContainer:new{
            dimen = Geom:new{ w = left_w, h = rh },
            HorizontalGroup:new{
                align = "center",
                col,
                HorizontalSpan:new{ width = math.max(0, left_w - col:getSize().w) },
            },
        }, btns, "center")
    end

    local credentials = ASRProfiles.credentials(id)
    local masked = Backend.maskKey(asr.api_key)
    local key_note = masked ~= "" and ("已填写 · " .. masked) or "未填写"
    if id == "custom" and masked == "" then key_note = "局域网免鉴权服务可留空" end
    if #credentials > 1 then
        local names = {}
        for _, f in ipairs(credentials) do
            if trimStr(asr[f[1]]) == "" and not (id=="wechat" and f[1]=="app_id") then
                names[#names+1] = f[2]
            end
        end
        if #names > 0 then key_note = "待填 " .. table.concat(names, "、") end
    end
    local key_row = makeSettingRow(
        "asr_key", "语音服务凭证", key_note,
        Widgets.pill_button{
            id = "edit_api_key",
            text = masked ~= "" and "修改密钥" or "填写密钥",
            style = masked ~= "" and "default" or "solid",
            size = 12, height = Theme.dp(30), pad_h = Theme.dp(12),
            callback = function() self:editSpeechFields(credentials, "语音凭证") end,
        }
    )

    local param_row = makeSettingRow(
        "asr_param",
        "识别参数",
        id == "doubao_file" and (trimStr(asr.upload_url) == "" and "待填录音中转地址" or "已设置录音中转")
            or id == "custom" and (trimStr(asr.endpoint) == "" and "请填写接口 URL 和模型" or asString(asr.model))
            or id == "tencent" and "自动 · 60 秒内用一句话，超出用极速版"
            or id == "tencent_live" and "实时识别 · 边录边传"
            or id == "doubao" and "流式识别 2.0 · 边录边传"
            or id == "xfyun" and "语音听写 · 边录边传"
            or pre.label
            or string.format("%s · 语言 %s", asString(asr.model, pre.model), asString(asr.language,"zh")),
        Widgets.pill_button{
            id = "edit_asr_params",
            text = "修改参数",
            size = 12,
            height = Theme.dp(30),
            pad_h = Theme.dp(12),
            callback = function()
                if id ~= "siliconflow" then
                    return self:editSpeechFields(ASRProfiles.parameters(id), "识别参数", nil, true)
                end
                if MultiInputDialog and type(MultiInputDialog.new) == "function" then
                    local mdlg
                    mdlg = ChoiceDialog.editor{
                        title = "语音识别参数设置",
                        fields = {
                            {
                                description = "识别模型",
                                text = tostring(asr.model or "FunAudioLLM/SenseVoiceSmall"),
                                hint = "FunAudioLLM/SenseVoiceSmall",
                            },
                            {
                                description = "语音识别接口",
                                text = tostring(asr.endpoint or "https://api.siliconflow.cn/v1/audio/transcriptions"),
                                hint = "https://.../v1/audio/transcriptions",
                            },
                            {
                                description = "识别语言（zh / en / auto）",
                                text = tostring(asr.language or "zh"),
                                hint = "zh",
                            },
                        },
                        buttons = {
                            {
                                {
                                    text = "取消",
                                    id = "close",
                                    callback = function() UIManager:close(mdlg) end,
                                },
                                {
                                    text = "保存",
                                    is_enter_default = true,
                                    callback = function()
                                        local f = mdlg:getFields()
                                        UIManager:close(mdlg)
                                        self:saveConfigField(function(c)
                                            c.asr = c.asr or {}
                                            if trimStr(f[1]) ~= "" then c.asr.model = trimStr(f[1]) end
                                            if trimStr(f[2]) ~= "" then ASRProfiles.setEndpoint(c.asr, trimStr(f[2])) end
                                            if trimStr(f[3]) ~= "" then c.asr.language = trimStr(f[3]) end
                                        end, "语音识别模型与接口参数已保存")
                                    end,
                                },
                            },
                        },
                    }
                    -- MultiInputDialog centers the entire form in the space above
                    -- the keyboard but does not scroll it when the form is taller.
                    local available = mdlg[1] and mdlg[1].dimen and mdlg[1].dimen.h
                    if available and mdlg.dialog_frame and mdlg.dialog_frame:getSize().h <= available then
                        ChoiceDialog.showWindow(mdlg)
                        mdlg:onShowKeyboard()
                        return
                    end
                    -- Fall back to editing one field at a time on short screens.
                    if mdlg.free then mdlg:free() end
                end

                ChoiceDialog.show{
                    title = "修改语音识别参数",
                    subtitle = tostring(asr.endpoint or ""),
                    options = {
                        {
                            text = "修改模型名称 (" .. tostring(asr.model or "") .. ")",
                            callback = function()
                                self:promptInput("输入识别模型名称", asr.model or "", "FunAudioLLM/SenseVoiceSmall", function(val)
                                    self:saveConfigField(function(c) c.asr.model = val end, "模型名称已更新")
                                end)
                            end,
                        },
                        {
                            text = "修改接口 URL (" .. tostring(asr.endpoint or "") .. ")",
                            callback = function()
                                self:promptInput("输入 ASR 接口 URL", asr.endpoint or "", "https://.../v1/audio/transcriptions", function(val)
                                    self:saveConfigField(function(c) ASRProfiles.setEndpoint(c.asr, trimStr(val)) end, "接口 URL 已更新")
                                end)
                            end,
                        },
                        {
                            text = "修改识别语言 (" .. tostring(asr.language or "zh") .. ")",
                            callback = function()
                                self:promptInput("识别语言 (zh / en / auto)", asr.language or "zh", "zh", function(val)
                                    self:saveConfigField(function(c) c.asr.language = val end, "识别语言已更新")
                                end)
                            end,
                        },
                    },
                }
            end,
        }
    )

    local kproxy_installed = Backend.isKProxyInstalled(self.backend)
    local proxy_row
    if kproxy_installed then
        local proxy_val = asString(asr.proxy_url)
        local has_kproxy = (proxy_val == "http://127.0.0.1:7890")
        local proxy_sub = (proxy_val ~= "") and ("当前代理: " .. proxy_val) or "当前语音服务直连 Wi-Fi"
        local proxy_btns = HorizontalGroup:new{
            align = "center",
            Widgets.pill_button{
                id = "toggle_kproxy",
                text = has_kproxy and "✓ Kproxy" or "启用 Kproxy",
                style = has_kproxy and "outline_strong" or "default",
                size = 11,
                height = Theme.dp(30),
                pad_h = Theme.dp(10),
                callback = function()
                    self:saveConfigField(function(c)
                        c.asr = c.asr or {}
                        c.asr.proxy_url = has_kproxy and "" or "http://127.0.0.1:7890"
                    end, has_kproxy and "已切回 Wi-Fi 直连" or "已启用 Kproxy 代理 127.0.0.1:7890")
                end,
            },
            Widgets.hspace(6),
            Widgets.pill_button{
                id = "edit_proxy",
                text = "自定义",
                size = 11,
                height = Theme.dp(30),
                pad_h = Theme.dp(10),
                callback = function()
                    self:promptInput("输入 HTTP 代理地址 (留空直连)", asr.proxy_url or "", "http://127.0.0.1:7890", function(val)
                        self:saveConfigField(function(c)
                            c.asr = c.asr or {}
                            c.asr.proxy_url = val
                        end, val ~= "" and ("代理已设为 " .. val) or "已清除代理（直连）")
                    end)
                end,
            },
        }
        proxy_row = makeSettingRow("asr_proxy", "网络代理", proxy_sub, proxy_btns)
    end

    local top_controls = VerticalGroup:new{
        align = "left",
        preset_row,
        Widgets.vspace(gap_v),
        mode_row,
        Widgets.vspace(gap_v),
        gain_row,
    }
    local detail_rows = { key_row, param_row }
    if proxy_row then
        detail_rows[#detail_rows + 1] = proxy_row
    end

    -- 若屏幕高度充足则一页完整展示；紧凑/横屏/小屏则按可用高度自动拆分多页，确保绝不垂直溢出
    local border = math.max(1, Theme.dp(1))
    local full_body = VerticalGroup:new{
        align = "left",
        top_controls,
        Widgets.vspace(gap_v),
        Widgets.hairline(inner_w, Theme.color.hair),
        key_row,
        Widgets.hairline(inner_w, Theme.color.hair),
        param_row,
    }
    if proxy_row then
        full_body[#full_body + 1] = Widgets.hairline(inner_w, Theme.color.hair)
        full_body[#full_body + 1] = proxy_row
    end
    local est_h = full_body:getSize().h + 2 * card_pad_v + 2 * border
    if est_h <= avail_h then
        self._voice_total_pages = 1
        self.voice_page = 1
        return Widgets.card(card_w, full_body, { pad_v = card_pad_v })
    end

    local sample_head = Widgets.row_pair(inner_w,
        Widgets.label("语音识别设置", 14, true, Theme.color.ink),
        self:buildPagerControls(1, 2, "voice", Theme.dp(28)), "center")
    local head_chrome = sample_head:getSize().h + Theme.dp(13) + 2 * card_pad_v + 2 * border
    local row_h_est = (compact and Theme.dp(42) or Theme.dp(48)) + math.max(1, Theme.dp(1))
    local rows_per_detail_page = math.max(1, math.min(#detail_rows, math.floor((avail_h - head_chrome) / row_h_est)))
    local detail_pages = math.ceil(#detail_rows / rows_per_detail_page)
    local total_vpages = 1 + detail_pages

    self._voice_total_pages = total_vpages
    if self.voice_page > total_vpages then self.voice_page = total_vpages end
    if self.voice_page < 1 then self.voice_page = 1 end

    local pager = self:buildPagerControls(self.voice_page, total_vpages, "voice", Theme.dp(28))
    local paged_body = VerticalGroup:new{
        align = "left",
        Widgets.row_pair(inner_w, Widgets.label("语音识别设置", 14, true, Theme.color.ink), pager, "center"),
        Widgets.vspace(6),
        Widgets.hairline(inner_w, Theme.color.hair),
        Widgets.vspace(6),
    }
    if self.voice_page == 1 then
        paged_body[#paged_body + 1] = top_controls
    else
        local dpage = self.voice_page - 1
        local s_idx = (dpage - 1) * rows_per_detail_page + 1
        local e_idx = math.min(#detail_rows, s_idx + rows_per_detail_page - 1)
        for i = s_idx, e_idx do
            if i > s_idx then
                paged_body[#paged_body + 1] = Widgets.hairline(inner_w, Theme.color.hair)
            end
            paged_body[#paged_body + 1] = detail_rows[i]
        end
    end
    return Widgets.card(card_w, paged_body, { pad_v = card_pad_v })
end

-- ---------------------------------------------------------------------------
-- Tab 3: AI 对话（独立扁平化多渠道列表 + 一键切换 + 单屏四栏表单新增/编辑）
-- ---------------------------------------------------------------------------
function PanelDialog:mergedAIChannelList()
    local cfg = asTable(self.cfg)
    local ai_cfg = asTable(cfg.ai)
    local cur_ep = asString(ai_cfg.endpoint, "https://api.siliconflow.cn/v1/chat/completions")
    local cur_model = asString(ai_cfg.model, "Qwen/Qwen2.5-7B-Instruct")
    local cur_preset = asString(ai_cfg.preset, "")
    local profiles = asTable(ai_cfg.profiles)

    local list = {}
    local matched_active = false
    for idx, prof in ipairs(profiles) do
        if type(prof) == "table" and trimStr(prof.name) ~= "" then
            local nm = trimStr(prof.name)
            local ep = asString(prof.endpoint, "")
            local md = asString(prof.model, "")
            local is_active = false
            if not matched_active then
                if cur_preset == nm or (ep == cur_ep and md == cur_model) then
                    is_active = true
                    matched_active = true
                end
            end
            list[#list + 1] = {
                profile_index = idx,
                name = nm,
                handler = asString(prof.handler, "openai"),
                endpoint = ep,
                model = md,
                api_key = asString(prof.api_key, ""),
                active = is_active,
                deletable = true,
            }
        end
    end

    -- 若当前生效配置不在已存渠道列表中，置顶展示在第一行
    if not matched_active then
        local active_info = AIChat.resolveActiveProvider(cfg)
        table.insert(list, 1, {
            profile_index = nil,
            name = asString(active_info.source_label, "当前渠道"),
            handler = asString(active_info.handler, "openai"),
            endpoint = cur_ep,
            model = cur_model,
            api_key = asString(ai_cfg.api_key, ""),
            active = true,
            deletable = false,
        })
    end
    return list
end

function PanelDialog:openAIProfileForm(initial, edit_profile_idx)
    initial = asTable(initial)
    local is_edit = (edit_profile_idx ~= nil) or (initial.active == true and initial.profile_index == nil and trimStr(initial.name) ~= "")
    local init_name = trimStr(initial.name)
    local init_ep = asString(initial.endpoint, "https://api.siliconflow.cn/v1/chat/completions")
    local init_model = asString(initial.model, "Qwen/Qwen2.5-7B-Instruct")
    local init_key = asString(initial.api_key, "")
    local init_handler = asString(initial.handler, "")

    local function applySave(nm, ep, md, key, make_active)
        nm = trimStr(nm)
        ep = trimStr(ep)
        md = trimStr(md)
        key = trimStr(key)
        if nm == "" then
            nm = shortHost(ep)
        end
        local handler = detectAIHandler(ep, init_handler)
        local item = {
            name = nm,
            handler = handler,
            endpoint = ep,
            model = md,
            api_key = key,
        }
        self:saveConfigField(function(c)
            c.ai = c.ai or {}
            local profs = asTable(c.ai.profiles)
            if edit_profile_idx and profs[edit_profile_idx] then
                profs[edit_profile_idx] = item
            else
                local replaced = false
                for i, p in ipairs(profs) do
                    if type(p) == "table" and trimStr(p.name) == nm then
                        profs[i] = item
                        replaced = true
                        break
                    end
                end
                if not replaced then
                    profs[#profs + 1] = item
                end
            end
            c.ai.profiles = profs
            if make_active or initial.active == true then
                c.ai.preset = nm
                c.ai.handler = handler
                c.ai.endpoint = ep
                c.ai.model = md
                c.ai.api_key = key
            end
        end, (make_active or initial.active == true) and ("已保存并启用 AI 渠道: " .. nm) or ("已保存 AI 渠道: " .. nm))
    end

    local fields = {
        { label = "渠道名称", value = init_name, hint = "例如 DeepSeek" },
        { label = "接口地址", value = init_ep, hint = "https://api.example.com/v1" },
        { label = "模型 ID", value = init_model, hint = "例如 deepseek-chat" },
        { label = "API Key", value = init_key, hint = "填写阅读 AI 的 API Key", secret = true },
    }
    local form
    local options = {}
    local function showForm(index)
        form = ChoiceDialog.show{
            title = is_edit and "编辑 AI 渠道" or "新增 AI 渠道",
            options = options,
            cursor_idx = index,
        }
    end
    local function fieldLabel(field)
        local value = field.value
        if field.secret then value = value ~= "" and "已填写" or "未填写"
        elseif value == "" then value = "未填写" end
        return field.label .. "　" .. value
    end
    for i, field in ipairs(fields) do
        options[i] = {
            text = fieldLabel(field),
            callback = function()
                local editor
                local function finishField(confirm)
                    if confirm then
                        field.value = trimStr(editor:getInputText())
                        options[i].text = fieldLabel(field)
                    end
                    UIManager:close(editor)
                    showForm(i)
                end
                editor = ChoiceDialog.editor{
                    title = field.label,
                    input = field.value,
                    input_hint = field.hint,
                    text_type = field.secret and "password" or nil,
                    input_face = Theme.face(16),
                    text_height = Theme.dp(44),
                    width = math.min(Theme.screenWidth() - Theme.dp(48), Theme.dp(460)),
                    condensed = true, is_movable = false,
                    buttons = {{
                        { text = "取消", id = "close",
                          callback = function() finishField(false) end },
                        { text = "确定", is_enter_default = true, callback = function() finishField(true) end },
                    }},
                }
                ChoiceDialog.showWindow(editor)
                editor:onShowKeyboard()
            end,
        }
    end
    local function save(make_active)
        if fields[2].value == "" or fields[3].value == "" then
            VoiceInject.showToast("请填写接口地址和模型 ID", 2.5, "!")
            return
        end
        form:close()
        applySave(fields[1].value, fields[2].value, fields[3].value, fields[4].value, make_active)
    end
    options[5] = { text = "仅保存", keep_open = true, callback = function() save(false) end }
    options[6] = { text = "保存并启用", keep_open = true, callback = function() save(true) end }
    showForm(1)
end

function PanelDialog:openAIPresetTemplates()
    local opts = {}
    for _, pre in ipairs(AIChat.AI_PRESETS) do
        opts[#opts + 1] = {
            text = pre.label,
            callback = function()
                self:openAIProfileForm({
                    name = pre.key == "siliconflow_dsv3" and "硅基流动 DeepSeek" or pre.short,
                    handler = pre.handler,
                    endpoint = pre.endpoint,
                    model = pre.model,
                    api_key = "",
                }, nil)
            end,
        }
    end
    if Backend.isKProxyInstalled(self.backend) then
        opts[#opts+1] = {
            text = "阅读 AI 网络代理 · " .. (trimStr(asTable(self.cfg.ai).proxy_url) == "" and "直连" or "已配置"),
            callback = function()
                self:promptInput("阅读 AI 网络代理（留空直连）", asTable(self.cfg.ai).proxy_url, "http://127.0.0.1:7890", function(v)
                    self:saveConfigField(function(c)
                        c.ai = c.ai or {}
                        c.ai.proxy_url = trimStr(v)
                    end, "阅读 AI 代理已保存")
                end)
            end,
        }
    end
    ChoiceDialog.show{
        title = "从常用 AI 预设模板添加",
        subtitle = "选择模板后单独填写阅读 AI 密钥",
        options = opts,
    }
end

function PanelDialog:onActivateAIChannel(ch)
    self:saveConfigField(function(c)
        c.ai = c.ai or {}
        c.ai.preset = ch.name
        c.ai.handler = detectAIHandler(ch.endpoint, ch.handler)
        c.ai.endpoint = ch.endpoint
        c.ai.model = ch.model
        c.ai.api_key = ch.api_key or ""
    end, string.format("已切换 AI 对话渠道: %s (%s)", ch.name, ch.model))
end

function PanelDialog:onDeleteAIChannel(ch)
    if not ch.profile_index then
        return
    end
    ChoiceDialog.notice{
        title = "删除 AI 渠道？", cancel_selected = true,
        text = string.format("将删除「%s」的设置和密钥。此操作无法撤销。\n\n模型 · %s", ch.name, ch.model),
        ok_text = "删除",
        cancel_text = "取消",
        ok_callback = function()
            self:saveConfigField(function(c)
                c.ai = c.ai or {}
                local kept = {}
                for idx, p in ipairs(asTable(c.ai.profiles)) do
                    if idx ~= ch.profile_index then
                        kept[#kept + 1] = p
                    end
                end
                c.ai.profiles = kept
                if ch.active then
                    if #kept > 0 and type(kept[1]) == "table" then
                        local first = kept[1]
                        c.ai.preset = asString(first.name, "custom")
                        c.ai.handler = detectAIHandler(first.endpoint, first.handler)
                        c.ai.endpoint = asString(first.endpoint)
                        c.ai.model = asString(first.model)
                        c.ai.api_key = asString(first.api_key, "")
                    else
                        c.ai.preset = "siliconflow"
                        c.ai.handler = "openai"
                        c.ai.endpoint = "https://api.siliconflow.cn/v1/chat/completions"
                        c.ai.model = "Qwen/Qwen2.5-7B-Instruct"
                        c.ai.api_key = ""
                    end
                end
            end, "已删除 AI 渠道: " .. ch.name)
        end,
    }
end

function PanelDialog:buildAIHeader(inner_w, total_channels, total_pages)
    local btn_h = Theme.dp(30)
    local actions = HorizontalGroup:new{
        align = "center",
        Widgets.pill_button{
            id = "ai_test_conn",
            text = "测连通",
            size = 11,
            height = btn_h,
            pad_h = Theme.dp(8),
            callback = function()
                self:onTestAI()
            end,
        },
        Widgets.hspace(5),
        Widgets.pill_button{
            id = "ai_presets",
            text = "预设",
            size = 11,
            height = btn_h,
            pad_h = Theme.dp(8),
            callback = function()
                self:openAIPresetTemplates()
            end,
        },
        Widgets.hspace(5),
        Widgets.pill_button{
            id = "ai_add_channel",
            text = "+ 新增",
            style = "solid",
            size = 11,
            height = btn_h,
            pad_h = Theme.dp(9),
            callback = function()
                self:openAIProfileForm({
                    name = "",
                    handler = "openai",
                    endpoint = "",
                    model = "",
                    api_key = "",
                }, nil)
            end,
        },
    }
    local pager = self:buildPagerControls(self.ai_page, total_pages, "ai", btn_h)
    if pager then
        actions[#actions + 1] = Widgets.hspace(5)
        actions[#actions + 1] = pager
    end
    local title_max_w = math.max(Theme.dp(72), inner_w - actions:getSize().w - Theme.dp(8))
    local title_lbl = Widgets.label(string.format("AI 对话渠道 (%d)", total_channels), 15, true, Theme.color.ink, title_max_w)
    return VerticalGroup:new{
        align = "left",
        Widgets.row_pair(inner_w, title_lbl, actions, "center"),
        Widgets.vspace(8),
        Widgets.hairline(inner_w, Theme.color.hair),
    }
end

function PanelDialog:buildAIChannelRow(ch, idx_tag, inner_w, row_h)
    local right_ops = HorizontalGroup:new{ align = "center" }
    local bh = Theme.dp(28)
    if ch.active then
        right_ops[#right_ops + 1] = Widgets.pill_button{
            id = "ai_use:" .. idx_tag,
            text = "使用中",
            style = "outline_strong",
            size = 11,
            height = bh,
            pad_h = Theme.dp(8),
            callback = function()
                self:onTestAI()
            end,
        }
    else
        right_ops[#right_ops + 1] = Widgets.pill_button{
            id = "ai_use:" .. idx_tag,
            text = "启用",
            style = "solid",
            size = 11,
            height = bh,
            pad_h = Theme.dp(10),
            callback = function()
                self:onActivateAIChannel(ch)
            end,
        }
    end
    right_ops[#right_ops + 1] = Widgets.hspace(5)
    right_ops[#right_ops + 1] = Widgets.pill_button{
        id = "ai_edit:" .. idx_tag,
        text = "编辑",
        size = 11,
        height = bh,
        pad_h = Theme.dp(8),
        callback = function()
            self:openAIProfileForm(ch, ch.profile_index)
        end,
    }
    if ch.deletable and ch.profile_index then
        right_ops[#right_ops + 1] = Widgets.hspace(5)
        right_ops[#right_ops + 1] = Widgets.pill_button{
            id = "ai_del:" .. idx_tag,
            text = "删",
            size = 11,
            height = bh,
            pad_h = Theme.dp(8),
            callback = function()
                self:onDeleteAIChannel(ch)
            end,
        }
    end

    local left_w = math.max(96, inner_w - right_ops:getSize().w - Theme.dp(10))
    local bullet = ch.active and "◉" or "○"
    local line1 = string.format("%s %s · %s", bullet, asString(ch.name, "AI"), asString(ch.model, "--"))
    local masked = Backend.maskKey(ch.api_key)
    local key_note = (masked ~= "" and masked or "未填密钥")
    local line2 = string.format("   %s · %s", shortHost(ch.endpoint), key_note)

    local col = VerticalGroup:new{
        align = "left",
        Widgets.label(line1, 14, ch.active == true, Theme.color.ink, left_w),
        Widgets.vspace(2),
        Widgets.label(line2, 11, false, Theme.color.muted, left_w),
    }
    local left_box = CenterContainer:new{
        dimen = Geom:new{ w = left_w, h = row_h },
        HorizontalGroup:new{
            align = "center",
            col,
            HorizontalSpan:new{ width = math.max(0, left_w - col:getSize().w) },
        },
    }
    return Widgets.row_pair(inner_w, left_box, right_ops, "center")
end

function PanelDialog:buildAICard(card_w, inner_w, card_pad_v, avail_h, compact)
    local channels = self:mergedAIChannelList()
    local total = #channels
    local est_head = self:buildAIHeader(inner_w, total, 2)
    local border = math.max(1, Theme.dp(1))
    local chrome_h = 2 * card_pad_v + 2 * border + est_head:getSize().h + Theme.dp(4)
    local row_h = compact and Theme.dp(44) or Theme.dp(Theme.METRICS.row_h)
    local sep_h = math.max(1, Theme.dp(1))
    self.ai_per_page = math.max(1, math.floor((avail_h - chrome_h) / (row_h + sep_h)))

    local total_pages = math.max(1, math.ceil(total / self.ai_per_page))
    if self.ai_page > total_pages then self.ai_page = total_pages end
    if self.ai_page < 1 then self.ai_page = 1 end

    local body = VerticalGroup:new{
        align = "left",
        self:buildAIHeader(inner_w, total, total_pages),
    }
    local start_i = (self.ai_page - 1) * self.ai_per_page + 1
    local end_i = math.min(total, start_i + self.ai_per_page - 1)
    for i = start_i, end_i do
        if i > start_i then
            body[#body + 1] = Widgets.hairline(inner_w, Theme.color.hair)
        end
        local ch = channels[i]
        body[#body + 1] = self:buildAIChannelRow(ch, tostring(ch.profile_index or ("cur" .. i)), inner_w, row_h)
    end
    return Widgets.card(card_w, body, { pad_v = card_pad_v })
end

-- ---------------------------------------------------------------------------
-- Tab 4: 按键映射（四大高频分类 55+ 快捷操作 + KOReader/第三方插件全量手势库）
-- ---------------------------------------------------------------------------
function PanelDialog:buildKeysHeader(inner_w)
    local btn_h = Theme.dp(30)
    local title_lbl = Widgets.capsule_selector{
        width = math.min(inner_w, Theme.dp(130)), height = btn_h,
        items = {{ key = "click", label = "单击" }, { key = "long", label = "长按" }},
        active = self.map_gesture or "click", size = 12, id_prefix = "map_gesture",
        on_select = function(gesture) self:onPageDelta(gesture == "long" and 1 or -1) end,
    }
    return VerticalGroup:new{
        align = "left",
        title_lbl,
        Widgets.vspace(8),
        Widgets.hairline(inner_w, Theme.color.hair),
    }
end

function PanelDialog:openKeyActionPicker(entry, cur_action)
    local function bind(action)
        self.selected_key = nil
        self:saveConfigField(function(c)
            c.key_map = c.key_map or {}
            c.key_map[entry.key] = action ~= "" and action or nil
        end, entry.name .. " · " .. findActionTitle(action))
    end

    local options = {}
    local function showCategories(index)
        ChoiceDialog.showCategories{
            title = entry.name,
            subtitle = "当前绑定　" .. findActionTitle(cur_action),
            options = options,
            cursor_idx = index,
            on_unbind = cur_action and cur_action ~= "" and function() bind("") end or nil,
            on_cancel = function() self:clearSelectedKey() end,
        }
    end

    local current_id = DispatcherBridge.catalogId(cur_action)
    local current = actions_by_id[current_id]
    local current_spec = DispatcherBridge.bindingForAction(cur_action)
    for index, category in ipairs(ACTION_CATEGORIES) do
        options[index] = {
            text = category.title,
            hint = category.hint,
            active = current and current.category == category,
            callback = function()
                local items = {}
                local subtitle = entry.name
                for _, item in ipairs(category.items) do
                    local available
                    if item.action == "KRemoteToggleMicrophone" then
                        -- Direct single-tap mic toggle is supported only on genuine ATVV v1.0 remotes (e.g. 0x0110).
                        -- Compatible/clone 0x011B / ZTKA-IR57 remotes only support physical hold-to-talk.
                        local st = asTable(self.status)
                        local hw_info = VoiceTestDialog.describeRemote(st, st.connected == true)
                        available = entry.key:match(":click$") and entry.key ~= "voice:click"
                            and ((st.connected and hw_info.hands_free_supported) or (not st.connected))
                        if available and not st.connected then
                            subtitle = entry.name .. " · 单点录音仅适用于原装 0x0110 遥控器"
                        end
                    else
                        available = DispatcherBridge.isActionAvailable(item.action)
                    end
                    if available then
                        items[#items + 1] = {
                            text = item.title,
                            active = item.action == current_id,
                            callback = function() bind(DispatcherBridge.bindingForAction(item.action)) end,
                        }
                    end
                end
                ChoiceDialog.show{
                    title = category.title,
                    subtitle = subtitle,
                    options = items,
                    cancel_text = "返回分类",
                    on_cancel = function() showCategories(index) end,
                }
            end,
        }
    end

    local extended = #options + 1
    options[extended] = {
        text = "扩展动作",
        hint = "全部动作、插件、组合",
        active = not current and DispatcherBridge.isDispatcherSpec(current_spec),
        callback = function()
            local function goBack() showCategories(extended) end
            if not DispatcherBridge.openPicker(entry.name, current_spec, bind, goBack) then
                goBack()
                VoiceInject.showToast("无法加载 KOReader 动作库", 2.5, "!")
            end
        end,
    }
    showCategories()

end

function PanelDialog:editMapKey(id, gesture)
    self.selected_key, self.map_gesture = id, gesture
    self:rebuildLayout()
    self:refreshScreen("ui", false)
    local entry = key_entries[id .. ":" .. gesture]
    self:openKeyActionPicker(entry, asTable(self.cfg and self.cfg.key_map)[entry.key])
end

function PanelDialog:buildKeysCard(card_w, inner_w, card_pad_v, avail_h)
    local header = self:buildKeysHeader(inner_w)
    local height = avail_h - header:getSize().h - 2*card_pad_v - 2*Theme.dp(1)
    local key_map = asTable(self.cfg and self.cfg.key_map)
    local gesture = self.map_gesture or "click"
    local diagram = RemoteMap(inner_w, height, self.selected_key, function(id)
        if id == "voice" then
            return "语音识别设置", function() self:onSwitchTab("voice") end, "voice"
        end
        local entry = key_entries[id .. ":" .. gesture]
        if not entry then return nil end
        local action = key_map[entry.key]
        return findActionTitle(action), function() self:editMapKey(id, gesture) end, gesture
    end)
    self._remote_map = diagram
    return Widgets.card(card_w, VerticalGroup:new{ align = "left", header, diagram }, { pad_v = card_pad_v })
end

function PanelDialog:buildBottomBar()
    local btn_h = Theme.dp(34)
    local pad_h = Theme.dp(12)
    return HorizontalGroup:new{
        align = "center",
        Widgets.pill_button{
            id = "bot_test_asr",
            text = "语音实测",
            size = 12,
            height = btn_h,
            pad_h = pad_h,
            callback = function()
                self:clearSelectedKey()
                self:openVoiceTestDialog()
            end,
        },
        Widgets.hspace(8),
        Widgets.pill_button{
            id = "bot_full_refresh",
            text = "全刷清残影",
            size = 12,
            height = btn_h,
            pad_h = pad_h,
            callback = function()
                if self.selected_key then
                    self.selected_key = nil
                    self:rebuildLayout()
                end
                self:refreshScreen("full", false)
            end,
        },
    }
end

function PanelDialog:rebuildLayout()
    local sw = Theme.screenWidth()
    local sh = Theme.screenHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }

    local compact = (sh < Theme.dp(700))
    local margin = Theme.dp(Theme.METRICS.margin)
    local top_pad_dp = compact and 10 or 14
    local bottom_pad_dp = compact and 10 or 14
    local gap_dp = compact and 8 or Theme.METRICS.gutter
    local gap = Theme.dp(gap_dp)
    local card_w = math.max(240, sw - 2 * margin)
    local card_pad_h = Theme.dp(Theme.METRICS.card_pad_h)
    local card_pad_v = compact and Theme.dp(10) or Theme.dp(Theme.METRICS.card_pad_v)
    local card_border = math.max(1, Theme.dp(1))
    local inner_w = math.max(200, card_w - 2 * card_pad_h - 2 * card_border)

    local header_bar = self:buildHeaderBar(card_w)
    local hero_card = self:buildHeroCard(card_w, inner_w, card_pad_v)
    local tab_bar = self:buildTabBar(card_w, compact)
    local bottom_bar = self:buildBottomBar()

    local fixed_h = Theme.dp(top_pad_dp)
        + Theme.dp(bottom_pad_dp)
        + header_bar:getSize().h
        + hero_card:getSize().h
        + tab_bar:getSize().h
        + bottom_bar:getSize().h
        + gap * 4

    local avail_h = math.max(Theme.dp(140), sh - fixed_h)

    local show_hero = self.active_tab ~= "keys" or avail_h >= Theme.dp(385)
    if not show_hero then
        fixed_h = fixed_h - hero_card:getSize().h - gap
        avail_h = sh - fixed_h
    end
    local main_card
    if self.active_tab == "voice" then
        main_card = self:buildVoiceCard(card_w, inner_w, card_pad_v, avail_h, compact)
    elseif self.active_tab == "ai" then
        main_card = self:buildAICard(card_w, inner_w, card_pad_v, avail_h, compact)
    elseif self.active_tab == "keys" then
        main_card = self:buildKeysCard(card_w, inner_w, card_pad_v, avail_h, compact)
    else
        main_card = self:buildDevicesCard(card_w, inner_w, card_pad_v, avail_h, compact)
    end

    local base_h = fixed_h + main_card:getSize().h
    local filler_px = math.max(gap, sh - base_h + gap)

    local stack = VerticalGroup:new{
        align = "center",
        Widgets.vspace(top_pad_dp),
        header_bar,
        Widgets.vspace(gap_dp),
        tab_bar,
        Widgets.vspace(gap_dp),
        main_card,
        VerticalSpan:new{ width = filler_px },
        bottom_bar,
        Widgets.vspace(bottom_pad_dp),
    }

    if show_hero then
        table.insert(stack, 4, hero_card)
        table.insert(stack, 5, Widgets.vspace(gap_dp))
    end

    local padded_row = HorizontalGroup:new{
        align = "top",
        HorizontalSpan:new{ width = margin },
        stack,
        HorizontalSpan:new{ width = margin },
    }

    self[1] = FrameContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
        width = sw,
        height = sh,
        bordersize = 0,
        margin = 0,
        padding = 0,
        background = Theme.color.paper,
        padded_row,
    }

    self._layout_metrics = {
        screen_w = sw,
        screen_h = sh,
        content_h = stack:getSize().h,
        card_w = card_w,
        inner_w = inner_w,
        main_card_w = main_card:getSize().w,
        main_card_h = main_card:getSize().h,
        hero_card_w = hero_card:getSize().w,
        tab = self.active_tab,
        dev_per_page = self.dev_per_page,
        ai_per_page = self.ai_per_page,
        avail_h = avail_h,
    }
end

function PanelDialog:onShow()
    Refresh.on_show(self, { weight = "heavy" })
    return true
end

function PanelDialog:onClose()
    self.closed = true
    self:stopStatusPoller()
    self:stopAutoConnectWatcher()
    EventServer.setBTStateListener(nil)
    UIManager:close(self)
    Refresh.on_close(self, { exit_plugin = true, from_weight = "heavy" })
    return true
end

function PanelDialog:onCloseWidget()
    self.closed = true
    if self._update_progress then self._update_progress:onDismissChoice() end
    self:stopStatusPoller()
    self:stopAutoConnectWatcher()
    EventServer.setBTStateListener(nil)
end

return PanelDialog
