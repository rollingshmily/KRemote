-- KRemote 遥控器版本鉴别与语音识别实测专窗（墨水屏高对比 Weink 设计语言）
--
-- 功能:
--   1. 自动读取已连接遥控器的 GATT DIS 硬件指纹（VID:PID、HID 版本、型号、固件、软件、厂商、ATVV 采样率）
--      直观鉴别「原装 Google G9N9N (0x0110 / A0 26.2 / A3 26.5 / A0 26.6 / A0 26.7-GLOBAL)」与「兼容/山寨款 (杰理 0x011B / ZTKA-IR57 / GY3LE)」，
--      并明确告知当前硬件支持「按住说话」还是「按住 + 单点免提」。
--   2. 打开窗口期间接管 EventServer 的实时语音状态与识别文本推送（不误触 AI 对话、不误触翻页语音指令），
--      用户可直接按遥控器语音键说话，在窗内实时查看录音状态、录音时长、云端识别耗时与多轮识别文字。
--   3. 支持一键 [测云端连通] 单独校验 ASR 接口与 API Key，方便区分“遥控器麦克风问题”与“网络/密钥问题”。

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

local Refresh = require("kremote_lib/ui_refresh")
local Theme = require("kremote_lib/ui_theme")
local Widgets = require("kremote_lib/ui_widgets")

local M = {}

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

local function rectOutside(pos, rect)
    if not pos or not rect or not rect.x or not rect.y or not rect.w or not rect.h or rect.w <= 0 or rect.h <= 0 then
        return false
    end
    return pos.x < rect.x or pos.x > (rect.x + rect.w) or pos.y < rect.y or pos.y > (rect.y + rect.h)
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

local function wrappedTintText(value, size, bold, color, width, bg)
    if TextBoxWidget then
        return TextBoxWidget:new{
            text = value or "",
            face = Theme.face(size),
            bold = bold == true,
            width = width,
            alignment = "left",
            fgcolor = color or Theme.color.ink,
            bgcolor = bg or Theme.color.tint,
        }
    end
    return Widgets.label(value, size, bold, color, width)
end

-- 统一的遥控器硬件版本鉴别逻辑（优先读取守护进程结构化字段，同时在离线/模拟测试下根据 DIS 字段兜底推导）
function M.describeRemote(st, running)
    st = asTable(st)
    if not running then
        return {
            connected = false,
            tier = "service_off",
            badge = "服务未开启",
            headline = "○ KRemote 蓝牙服务尚未开启",
            detail_line = "在主面板点「启动服务」，连接遥控器后可以查看硬件版本。",
            audio_line = "",
            capability_line = "启动服务后，即使没有遥控器，也可以测试语音识别接口。",
            guide_tip = "连接后，按住语音键说话，松开就能看到识别结果。",
            hands_free_supported = false,
        }
    end
    if not st.connected then
        return {
            connected = false,
            tier = "disconnected",
            badge = "未连接遥控器",
            headline = "○ 当前未连接蓝牙遥控器",
            detail_line = "按遥控器任意键重连。首次使用，请到「遥控设备」扫描配对。",
            audio_line = "",
            capability_line = "连接后可查看遥控器版本和支持的语音操作。",
            guide_tip = "也可以点「测云端接口」，检查语音识别服务和密钥。",
            hands_free_supported = false,
        }
    end

    local name = asString(st.device_name, asString(st.device_address, "蓝牙遥控器"))
    local mfg = trimStr(st.device_manufacturer)
    local model = trimStr(st.device_model)
    local fw = trimStr(st.firmware_rev)
    local sw = trimStr(st.software_rev)
    local hw = trimStr(st.hardware_rev)
    local pnp = trimStr(st.pnp_id)
    local hid = trimStr(st.hid_version)
    local tier = trimStr(st.remote_tier)
    local badge = trimStr(st.remote_badge)
    local voice_ready = (st.voice_ready == true)

    local hid_l = hid:lower()
    local model_l = model:lower()
    local fw_l = fw:lower()
    local sw_l = sw:lower()
    local mfg_l = mfg:lower()

    if tier == "" then
        local is_jieli = (hid_l == "0x011b") or (model_l == "hid_mouse") or (mfg_l:find("jieli", 1, true) ~= nil)
            or (pnp:upper() == "18D1:9450" and fw == "0.0.1")
        if is_jieli then
            tier = voice_ready and "compat_hold_only" or "no_voice"
            badge = voice_ready and "兼容款 · 杰理 0x011B" or "兼容款 · 无语音"
        elseif model_l == "ztka-ir57" then
            if fw_l:find("^26%.5") or not voice_ready then
                tier = "no_voice"
                badge = "兼容款 · GY3LE 无语音"
            else
                tier = "compat_hold_only"
                badge = "兼容款 · ZTKA-IR57"
            end
        elseif not voice_ready and st.voice_ready == false then
            tier = "no_voice"
            badge = "普通蓝牙遥控 · 无语音"
        elseif hid_l == "0x0110" or ((model_l == "a0" or model_l == "a3") and (fw_l:find("^26%.") or sw_l:find("^26%.")))
                or (mfg_l:find("google", 1, true) and (hid_l == "0x0110" or fw_l:find("^26%.") or sw_l:find("^26%."))) then
            if sw_l:find("26%.7%-global") or fw_l:find("26%.7%-global") then
                tier = "original_hold_only"
                badge = "原装 G9N9N (26.7-GLOBAL)"
            elseif fw_l:find("^26%.5") or sw_l:find("^26%.5") then
                tier = "original_15s"
                badge = "原装 G9N9N (A3/26.5)"
            elseif fw_l:find("^26%.6") or sw_l:find("^26%.6") then
                tier = "original_266"
                badge = "原装 G9N9N (A0/26.6)"
            else
                local fw_tag = (sw ~= "" and sw_l ~= fw_l) and sw or fw
                tier = "original"
                badge = "原装 G9N9N (" .. (fw_tag ~= "" and ("FW " .. fw_tag) or "0x0110") .. ")"
            end
        else
            tier = "other_atvv"
            badge = "ATVV 语音遥控器"
        end
    end

    local hands_free = st.hands_free_supported
    if hands_free == nil then
        hands_free = (tier == "original" or tier == "original_15s" or tier == "original_266" or tier == "other_atvv")
    end

    local parts = { "名称 " .. name }
    if pnp ~= "" then parts[#parts + 1] = "VID:PID " .. pnp end
    if hid ~= "" then parts[#parts + 1] = "HID " .. hid end
    if model ~= "" then parts[#parts + 1] = "型号 " .. model end
    if fw ~= "" then parts[#parts + 1] = "固件 " .. fw end
    if sw ~= "" and sw_l ~= fw_l then parts[#parts + 1] = "软件 " .. sw end
    if hw ~= "" then parts[#parts + 1] = "硬件 " .. hw end
    if mfg ~= "" then parts[#parts + 1] = "厂商 " .. mfg end
    local detail_line = table.concat(parts, " · ")

    local audio_parts = {}
    local atvv = asTable(st.atvv)
    if voice_ready then
        local sr = tonumber(atvv.sample_rate) or 16000
        local ver = tonumber(atvv.version)
        local ver_s = ver and string.format("v%d.%d", math.floor(ver / 256), ver % 256) or "v1.0"
        audio_parts[#audio_parts + 1] = string.format("语音通道 ATVV %s (%d Hz ADPCM)", ver_s, sr)
    else
        audio_parts[#audio_parts + 1] = "语音通道 未就绪 / 无麦克风流"
    end
    local batt = tonumber(st.battery_level)
    if batt and batt >= 0 then
        audio_parts[#audio_parts + 1] = "电量 " .. tostring(batt) .. "%"
    end
    local audio_line = table.concat(audio_parts, " · ")

    local headline, capability_line, guide_tip
    if tier == "original" then
        headline = "Google G9N9N · 原装款"
        capability_line = "支持按住说话（可超过 60 秒）· 支持单点免提"
        guide_tip = "按住语音键说话，松手结束。也可以轻点开始，再点一次结束。"
    elseif tier == "original_15s" then
        headline = "Google G9N9N · 原装款（A3 / FW 26.5）"
        capability_line = "按住说话最长约 15 秒 · 支持单点免提"
        guide_tip = "说长句时，轻点语音键开始录音，再点一次结束。"
    elseif tier == "original_266" then
        headline = "Google G9N9N · 原装款（A0 / FW 26.6）"
        capability_line = "支持按住说话与单点免提 · 建议实测连续长句音质"
        guide_tip = "该固件在部分系统下存在蓝牙音频掉帧现象，建议说一段长句确认识别是否连贯。"
    elseif tier == "original_hold_only" then
        headline = "Google G9N9N · 原装款（A0 / 26.7-GLOBAL）"
        capability_line = "支持按住说话 · 固件不支持单点免提"
        guide_tip = "该固件批次拒绝主机主动开麦，请按住语音键说话，松手结束。"
    elseif tier == "compat_hold_only" then
        if model_l == "ztka-ir57" then
            headline = "兼容款 · 泰凌微 ZTKA-IR57（8 kHz 窄带）"
        else
            headline = "兼容款 · 珠海杰理（0x011B / hid_mouse）"
        end
        capability_line = "支持按住说话 · 不支持单点免提"
        guide_tip = "让遥控器离嘴约 15–25 厘米。按住语音键说话，说完松手。"
    elseif tier == "no_voice" then
        headline = "按键遥控器 · 无语音输入"
        capability_line = "支持翻页和快捷键，未检测到麦克风音频。"
        guide_tip = "使用语音提问和速记需要带麦克风的兼容遥控器。"
    else
        headline = "遥控器 · " .. (badge ~= "" and badge or "标准 ATVV 蓝牙语音遥控器")
        capability_line = hands_free
            and "支持按住说话 · 支持单点免提"
            or "支持按住说话 · 不支持单点免提"
        guide_tip = "按住语音键说话，松手后在下方查看识别结果。"
    end

    return {
        connected = true,
        tier = tier,
        badge = badge ~= "" and badge or "已连接",
        headline = headline,
        detail_line = detail_line,
        audio_line = audio_line,
        capability_line = capability_line,
        guide_tip = guide_tip,
        hands_free_supported = (hands_free == true),
    }
end

local VoiceTestDialog = FocusManager:extend{
    modal = true,
    plugin = nil,
    backend = nil,
    on_close_cb = nil,
}

function VoiceTestDialog:init()
    self.closed = false
    self.cursor_idx = 1
    self.history = {}
    self.live_state = "idle"
    self.live_msg = ""
    self._api_testing = false
    self._poll_fn = nil

    self:refreshBackendStatus()

    -- 若守护进程里已有上一次识别结果，作为初始参考记录展示
    local st = asTable(self.status)
    local prev_txt = trimStr(st.last_transcript)
    if self.running and prev_txt ~= "" then
        self.history[1] = {
            text = prev_txt,
            asr_ms = tonumber(st.last_asr_ms) or 0,
            dur_ms = 0,
            tag = "上次记录",
        }
    end

    self.key_events = {
        DismissTest = { { "Back" }, { "Esc" } },
    }
    if not Device.isTouchDevice or Device:isTouchDevice() then
        local full_range = Geom:new{ x = 0, y = 0, w = Theme.screenWidth(), h = Theme.screenHeight() }
        self.ges_events = {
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

function VoiceTestDialog:refreshBackendStatus()
    if not self.backend then
        self.running = false
        self.status = nil
        return
    end
    self.running = self.backend:isDaemonRunningFast()
    if self.running then
        self.status = self.backend:getStatus()
    else
        self.status = nil
    end
end

function VoiceTestDialog:stopPoller()
    if self._poll_fn then
        if type(UIManager.unschedule) == "function" then
            pcall(UIManager.unschedule, UIManager, self._poll_fn)
        end
        self._poll_fn = nil
    end
end

function VoiceTestDialog:repaint()
    if self.closed then
        return
    end
    UIManager:setDirty("all", function()
        return "ui", self.dimen
    end)
end

-- EventServer 实时回调：当本窗口位于最顶层时，所有语音状态与识别文本直接在此展示
function VoiceTestDialog:onKRemoteVoiceState(state, msg)
    if self.closed then
        return
    end
    self.live_state = asString(state, "idle")
    self.live_msg = asString(msg, "")
    self:rebuild()
    self:repaint()
end

function VoiceTestDialog:onKRemoteVoiceText(payload)
    if self.closed or type(payload) ~= "table" then
        return
    end
    local txt = trimStr(payload.text)
    local dur_ms = tonumber(payload.duration_ms) or 0
    local asr_ms = tonumber(payload.asr_ms) or 0
    if asr_ms <= 0 and self.backend and self.running then
        local st = self.backend:getStatus()
        if type(st) == "table" then
            self.status = st
            asr_ms = tonumber(st.last_asr_ms) or 0
        end
    end
    self.live_state = "ok"
    if dur_ms > 0 and asr_ms > 0 then
        self.live_msg = string.format("识别成功 · 录音 %.1f 秒 · 录完后等待 %d ms", dur_ms / 1000.0, asr_ms)
    elseif asr_ms > 0 then
        self.live_msg = string.format("识别成功 · 录完后等待 %d ms", asr_ms)
    else
        self.live_msg = "识别成功"
    end
    table.insert(self.history, 1, {
        text = txt ~= "" and txt or "(空白文本)",
        dur_ms = dur_ms,
        asr_ms = asr_ms,
        tag = string.format("#%d", #self.history + 1),
    })
    while #self.history > 3 do
        table.remove(self.history)
    end
    self:rebuild()
    self:repaint()
end

function VoiceTestDialog:onKRemoteBTState()
    if self.closed then
        return
    end
    self:refreshBackendStatus()
    self:rebuild()
    self:repaint()
end

function VoiceTestDialog:onRunAPITest()
    if self._api_testing then
        return
    end
    self:refreshBackendStatus()
    if not self.running then
        self.live_state = "error"
        self.live_msg = "请先返回主面板点击右上角 [启动服务]，再测试云端语音接口"
        self:rebuild()
        self:repaint()
        return
    end

    local function startTest()
        local ok_call, res, err = pcall(function()
            return self.backend:testASR()
        end)
        if not ok_call then
            res, err = nil, res
        end
        if not res or err or res.ok == false then
            self.live_state = "error"
            self.live_msg = "触发接口测试失败: " .. tostring(err or (res and res.error) or "守护进程无响应")
            self:rebuild()
            self:repaint()
            return
        end
        local target_seq = tonumber(res.task_seq) or 0
        self._api_testing = true
        self.live_state = "recognizing"
        self.live_msg = "正在测试语音识别接口和密钥…"
        self:rebuild()
        self:repaint()

        local started_at = os.time()
        local poll_step
        poll_step = function()
            self._poll_fn = nil
            if self.closed or not self._api_testing then
                return
            end
            local st = self.backend:getStatus()
            if type(st) == "table" then
                self.status = st
                local seq = tonumber(st.task_seq) or 0
                local idle = (st.busy_task == nil or st.busy_task == "")
                if idle and seq >= target_seq then
                    self._api_testing = false
                    local ok = (st.task_ok == true)
                    self.live_state = ok and "ok" or "error"
                    self.live_msg = asString(st.task_message, ok and "云端语音接口连通正常" or "云端语音接口测试失败")
                    self:rebuild()
                    self:repaint()
                    return
                end
            end
            if os.time() - started_at > 28 then
                self._api_testing = false
                self.live_state = "error"
                local kproxy_installed = require("kremote_lib/backend").isKProxyInstalled(self.backend)
                self.live_msg = kproxy_installed
                    and "云端接口测试超时，请检查 Kindle Wi-Fi、代理或 API Key"
                    or "云端接口测试超时，请检查 Kindle Wi-Fi 或 API Key"
                self:rebuild()
                self:repaint()
                return
            end
            if type(UIManager.scheduleIn) == "function" then
                self._poll_fn = poll_step
                UIManager:scheduleIn(0.45, poll_step)
            end
        end
        if type(UIManager.scheduleIn) == "function" then
            self._poll_fn = poll_step
            UIManager:scheduleIn(0.45, poll_step)
        end
    end

    if self.plugin and type(self.plugin.ensureWifiReady) == "function" then
        self.plugin:ensureWifiReady(startTest)
    else
        startTest()
    end
end

function VoiceTestDialog:onClearHistory()
    self.history = {}
    self.live_state = "idle"
    self.live_msg = ""
    self:rebuild()
    self:repaint()
end

function VoiceTestDialog:buildStatusBannerText(info)
    local st = self.live_state
    local msg = self.live_msg
    if st == "preparing" then
        return "○ " .. (msg ~= "" and msg or "麦克风准备中…")
    elseif st == "recording" then
        return "● " .. (msg ~= "" and msg or "正在录音… 说完请松开（或再按一次）")
    elseif st == "recognizing" then
        return "◌ " .. (msg ~= "" and msg or "正在上传云端识别语音…")
    elseif st == "ok" then
        return "✓ " .. (msg ~= "" and msg or "识别成功")
    elseif st == "no_speech" then
        return "○ " .. (msg ~= "" and msg or "未识别到有效人声，请靠近麦克风重试")
    elseif st == "error" then
        return "× " .. (msg ~= "" and msg or "识别出错")
    end
    if msg ~= "" then
        return "○ " .. msg
    end
    if not info.connected then
        return info.tier == "service_off" and "○ 等待启动遥控服务" or "○ 等待遥控器连接"
    end
    if info.tier == "no_voice" then
        return "× 当前遥控器无语音麦克风通道"
    end
    if info.hands_free_supported then
        return "● 已就绪 · 按住或轻点语音键开始"
    end
    return "● 已就绪 · 按住语音键开始"
end

function VoiceTestDialog:rebuild()
    local sw = Theme.screenWidth()
    local sh = Theme.screenHeight()
    local compact = (sh < Theme.dp(720))
    local margin = Theme.dp(18)
    local width = math.min(sw - 2 * margin, Theme.dp(500))
    local pad = compact and Theme.dp(14) or Theme.dp(18)
    local border = math.max(2, Theme.dp(1.5))
    local inner = math.max(180, width - 2 * pad - 2 * border)

    local info = M.describeRemote(self.status, self.running)

    local close_top_btn = Widgets.pill_button{
        id = "vtest_top_close",
        text = "关闭 ×",
        size = 12,
        height = Theme.dp(30),
        pad_h = Theme.dp(10),
        callback = function()
            self:onDismissTest()
        end,
    }
    local title_max = math.max(100, inner - close_top_btn:getSize().w - Theme.dp(8))
    local header = Widgets.row_pair(
        inner,
        Widgets.label("遥控器验机与语音实测", compact and 16 or 17, true, Theme.color.ink, title_max),
        close_top_btn,
        "center"
    )

    -- 区块 1：遥控器硬件版本鉴别卡
    local box_pad_h = Theme.dp(10)
    local box_pad_v = compact and Theme.dp(7) or Theme.dp(9)
    local box_b = math.max(1, Theme.dp(1))
    local box_inner = math.max(120, inner - 2 * box_pad_h - 2 * box_b)

    local hw_group = VerticalGroup:new{
        align = "left",
        HorizontalSpan:new{ width = box_inner },
        wrappedTintText(info.headline, compact and 13 or 14, true, Theme.color.ink, box_inner, Theme.color.tint),
        Widgets.vspace(4),
        wrappedTintText(info.detail_line, 11, false, Theme.color.muted, box_inner, Theme.color.tint),
    }
    if info.audio_line ~= "" then
        hw_group[#hw_group + 1] = Widgets.vspace(2)
        hw_group[#hw_group + 1] = wrappedTintText(info.audio_line, 11, false, Theme.color.muted, box_inner, Theme.color.tint)
    end
    hw_group[#hw_group + 1] = Widgets.vspace(5)
    hw_group[#hw_group + 1] = wrappedTintText(info.capability_line, 12, true, Theme.color.ink, box_inner, Theme.color.tint)

    local hw_card = FrameContainer:new{
        width = inner,
        bordersize = box_b,
        color = Theme.color.ink_soft,
        radius = Theme.dp(Theme.RADIUS.control),
        background = Theme.color.tint,
        padding_left = box_pad_h,
        padding_right = box_pad_h,
        padding_top = box_pad_v,
        padding_bottom = box_pad_v,
        margin = 0,
        hw_group,
    }

    -- 区块 2：实时试音状态横幅 + 多轮识别记录框
    local status_str = self:buildStatusBannerText(info)
    local is_active_rec = (self.live_state == "recording" or self.live_state == "recognizing")
    local status_fg = Theme.color.ink
    local status_bg = is_active_rec and Theme.color.focus or Theme.color.paper
    local status_box = FrameContainer:new{
        width = inner,
        bordersize = box_b,
        color = Theme.color.ink_soft,
        radius = Theme.dp(Theme.RADIUS.control),
        background = status_bg,
        padding_left = box_pad_h,
        padding_right = box_pad_h,
        padding_top = compact and Theme.dp(6) or Theme.dp(8),
        padding_bottom = compact and Theme.dp(6) or Theme.dp(8),
        margin = 0,
        VerticalGroup:new{
            align = "left",
            HorizontalSpan:new{ width = box_inner },
            wrappedTintText(status_str, 12, true, status_fg, box_inner, status_bg),
        },
    }

    local result_group = VerticalGroup:new{
        align = "left",
        HorizontalSpan:new{ width = box_inner },
    }
    local max_items = compact and 2 or 3
    if #self.history == 0 then
        result_group[#result_group + 1] = wrappedText(info.guide_tip, 12, false, Theme.color.muted, box_inner)
    else
        local count = math.min(#self.history, max_items)
        for i = 1, count do
            local item = self.history[i]
            if i > 1 then
                result_group[#result_group + 1] = Widgets.vspace(5)
                result_group[#result_group + 1] = Widgets.hairline(box_inner, Theme.color.hair)
                result_group[#result_group + 1] = Widgets.vspace(5)
            end
            local meta_parts = { item.tag or ("#" .. tostring(i)) }
            if (item.dur_ms or 0) > 0 then
                meta_parts[#meta_parts + 1] = string.format("录音 %.1fs", item.dur_ms / 1000.0)
            end
            if (item.asr_ms or 0) > 0 then
                meta_parts[#meta_parts + 1] = string.format("识别 %dms", item.asr_ms)
            end
            result_group[#result_group + 1] = Widgets.label(table.concat(meta_parts, " · "), 11, false, Theme.color.muted, box_inner)
            result_group[#result_group + 1] = Widgets.vspace(2)
            result_group[#result_group + 1] = wrappedText("“" .. tostring(item.text or "") .. "”", i == 1 and 14 or 12, i == 1, Theme.color.ink, box_inner)
        end
    end

    local result_card = Widgets.eink_hair_frame{
        width = inner,
        bordersize = box_b,
        color = Theme.color.hair,
        radius = Theme.dp(Theme.RADIUS.control),
        background = Theme.color.paper,
        padding_left = box_pad_h,
        padding_right = box_pad_h,
        padding_top = box_pad_v,
        padding_bottom = box_pad_v,
        margin = 0,
        result_group,
    }

    -- 区块 3：底部动作按钮行（支持遥控器方向键切换焦点 + OK 确认）
    local gap = Theme.dp(8)
    local btn_h = compact and Theme.dp(34) or Theme.dp(38)
    local w1 = math.floor((inner - gap * 2) * 0.40)
    local w2 = math.floor((inner - gap * 2) * 0.30)
    local w3 = math.max(60, inner - w1 - w2 - gap * 2)

    local btn_defs = {
        {
            id = "vtest_api_ping",
            text = self._api_testing and "测试中…" or "测云端接口",
            width = w1,
            cb = function() self:onRunAPITest() end,
        },
        {
            id = "vtest_clear",
            text = "清空记录",
            width = w2,
            cb = function() self:onClearHistory() end,
        },
        {
            id = "vtest_close",
            text = "完成关闭",
            width = w3,
            cb = function() self:onDismissTest() end,
        },
    }

    local btn_row = HorizontalGroup:new{ align = "center" }
    local focus_row = {}
    for idx, bd in ipairs(btn_defs) do
        if idx > 1 then
            btn_row[#btn_row + 1] = HorizontalSpan:new{ width = gap }
        end
        local focused = (self.cursor_idx == idx)
        local btn = Widgets.pill_button{
            id = bd.id,
            text = bd.text,
            style = focused and "solid" or "default",
            solid_border = true,
            border_color = focused and Theme.color.ink_soft or Theme.color.muted,
            size = 12,
            width = bd.width,
            height = btn_h,
            callback = function()
                self.cursor_idx = idx
                bd.cb()
            end,
        }
        btn_row[#btn_row + 1] = btn
        focus_row[#focus_row + 1] = btn
    end
    self._btn_defs = btn_defs
    self.layout = { focus_row }

    local vgap = compact and 7 or 10
    local body = VerticalGroup:new{
        align = "left",
        HorizontalSpan:new{ width = inner },
        header,
        Widgets.vspace(vgap),
        Widgets.hairline(inner, Theme.color.hair),
        Widgets.vspace(vgap),
        hw_card,
        Widgets.vspace(vgap),
        status_box,
        Widgets.vspace(compact and 5 or 7),
        result_card,
        Widgets.vspace(vgap),
        btn_row,
    }

    local card = FrameContainer:new{
        padding = pad,
        margin = 0,
        bordersize = border,
        color = Theme.color.ink_soft,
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

function VoiceTestDialog:onRemoteKey(btn, gesture)
    if self.closed or gesture == "double" then
        return false
    end
    local total = #(self._btn_defs or {})
    if btn == "left" or btn == "up" then
        if total > 0 then
            self.cursor_idx = ((self.cursor_idx - 2) % total) + 1
            self:rebuild()
            self:repaint()
        end
        return true
    elseif btn == "right" or btn == "down" then
        if total > 0 then
            self.cursor_idx = (self.cursor_idx % total) + 1
            self:rebuild()
            self:repaint()
        end
        return true
    elseif btn == "ok" and gesture == "click" then
        local d = self._btn_defs and self._btn_defs[self.cursor_idx or 1]
        if d and d.cb then
            d.cb()
        end
        return true
    elseif btn == "back" then
        self:onDismissTest()
        return true
    end
    return false
end

function VoiceTestDialog:onTapClose(_, ges)
    if self.closed or not ges or not ges.pos then
        return false
    end
    if rectOutside(ges.pos, self._card and self._card.dimen) then
        self:onDismissTest()
    end
    return true
end

function VoiceTestDialog:onShow()
    UIManager:setDirty(self, function()
        local area = self._card and self._card.dimen
        return "ui", (area and area.w and area.w > 0) and area or self.dimen
    end)
    return true
end

function VoiceTestDialog:onCloseWidget()
    self.closed = true
    self._api_testing = false
    self:stopPoller()
    Refresh.on_close_floating(self._card and self._card.dimen, self.dimen)
end

function VoiceTestDialog:onDismissTest()
    if self.closed then
        return true
    end
    self.closed = true
    self._api_testing = false
    self:stopPoller()
    UIManager:close(self)
    if type(self.on_close_cb) == "function" then
        self.on_close_cb()
    end
    return true
end

function M.show(opts)
    opts = opts or {}
    local dlg = VoiceTestDialog:new(opts)
    UIManager:show(dlg)
    return dlg
end

M.Dialog = VoiceTestDialog
return M
