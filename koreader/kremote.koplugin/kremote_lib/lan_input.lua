-- SPDX-License-Identifier: AGPL-3.0-only
-- Each request owns exactly one KOReader field and one short-lived network worker.
local UI = require("ui/uimanager")
local Device = require("device")
local Dialog = require("kremote_lib/ui_dialog")
local Input = require("kremote_lib/voice_inject")
local M = {}
local plugin, active

-- Stage names below are constants. Do not pass incoming events, field
-- metadata, QR URLs or error strings to the log.
local function trace(stage)
    local backend = plugin and plugin.backend
    if backend and backend.logRemoteInput then pcall(backend.logRemoteInput, backend, stage) end
end

local function stop(s, reason)
    if active ~= s then return end
    active = nil
    if s.poll then UI:unschedule(s.poll) end
    if s.worker then
        trace(reason or "用户关闭接收窗口")
        s.worker:close()
        s.worker = nil
    end
    if s.window and not s.window.closed then s.window:close() end
end

function M.cancel()
    if active then stop(active, "阅读器休眠或退出，结束接收") end
end

local function current(s)
    local box = Input.findActiveInputTarget()
    return box == s.box and Input.isEditableInputBox(box)
        and box.text == s.before and box.charpos == s.pos
end

local function errorNotice(text)
    Dialog.notice{ title = "远程输入", text = text }
end

local function apply(s, text, replace)
    if not current(s) then return errorNotice("输入框或光标已改变，本次内容未写入。") end
    local box = s.box
    if replace and box.setText then
        if box.onSwitchingKeyboardLayout then pcall(function() box:onSwitchingKeyboardLayout() end) end
        box.is_text_edited = true
        box.charpos = nil
        box:setText(text, true)
        if box.moveCursorToCharPos and box.charlist then box:moveCursorToCharPos(#box.charlist+1) end
        UI:setDirty(box.parent or box, "ui")
    elseif not replace then
        Input.insertCommittedText(box, box.parent, text)
    else
        errorNotice("当前输入框不支持整段替换，请使用插入模式。")
    end
end

local function confirm(s, event)
    if not current(s) then return errorNotice("输入目标已改变，收到的内容已丢弃。") end
    local text = event.text
    local replace = event.mode == "replace" or s.secret
    local _, size = text:gsub("[^\128-\191]", "")
    local summary = s.secret and "私密内容已隐藏。请确认是你刚才发送的内容。" or text
    if not s.secret and #text > 480 then
        local cut = 481
        while text:byte(cut) >= 128 and text:byte(cut) < 192 do cut = cut - 1 end
        summary = text:sub(1,cut-1) .. "…"
    end
    active = s
    s.window = Dialog.notice{
        title = "收到 " .. size .. " 个字符", text = summary,
        detail = replace and "替换当前输入框的全部内容，仍需自行保存。" or "插入当前光标处，保留原文。",
        ok_text = replace and "确认替换" or "插入文字", cancel_text = "丢弃",
        cancel_selected = replace and (s.before or "") ~= "",
        on_close = function() stop(s) end,
        ok_callback = function() apply(s, text, replace) end,
    }
end

local function waitForInput(s)
    if not current(s) then trace("启动前输入框已改变") return end
    trace("准备启动接收进程")
    s.confirm = plugin.getPref and plugin:getPref("lan_input_confirm") == true or false
    local worker, err = plugin.backend:startRemoteInput{
        confirm = s.confirm,
        require_pin = plugin.getPref and plugin:getPref("lan_input_pin") == true or false,
        kindle = Device.isKindle and Device:isKindle() or false,
        secret = s.secret, numeric = s.box.input_type == "number",
        single = not not s.box.enter_callback,
    }
    if not worker then trace("接收进程启动失败") return errorNotice(err) end
    active, s.worker = s, worker
    s.window = Dialog.notice{ busy=true, title="正在开启远程输入…", on_close=function() stop(s) end }
    s.poll = function()
        if active ~= s then return end
        if s.window.closed then return stop(s, "接收窗口关闭") end
        if Dialog.topWindow() ~= s.window then return stop(s, "接收窗口被遮挡") end
        if not current(s) then return stop(s, "输入框或光标改变") end
        local event = worker:poll()
        if event then
            if event.state == "streaming" and event.paired then
                s.window.on_close = nil
                s.window:close()
                s.window = Dialog.notice{
                    title = "设备已连接",
                    text = s.confirm and "请在手机或电脑上输入并发送，收到后会请你确认。"
                        or "请在手机或电脑上输入并发送，文字会直接填入当前输入框。",
                    ok_text = "取消接收", on_close = function() stop(s) end,
                }
            elseif event.state == "streaming" and event.url then
                local coded = event.pin and event.pin ~= ""
                trace("已取得监听地址，显示配对窗口")
                s.window.on_close = nil
                s.window:close()
                s.window = Dialog.notice{
                    title = "远程输入", version = "5 分钟有效",
                    text = coded and "手机扫码直连，或在电脑浏览器打开下方地址并输入配对码。"
                        or "手机扫码或在电脑浏览器打开下方地址即可输入。免码直连仅适合可信 Wi-Fi。",
                    qr_fallback = coded and "请在浏览器打开下方地址，输入配对码。"
                        or "请在同一可信 Wi-Fi 下打开下方地址即可输入。",
                    detail = coded and (event.url .. "\n配对码　" .. event.pin:sub(1,3) .. " " .. event.pin:sub(4)) or event.url,
                    qr_text = event.qr, ok_text = "取消接收",
                    on_close = function() stop(s) end,
                }
            else
                stop(s, event.state == "received" and (s.confirm and "等待确认" or "直接填入") or "进程异常或会话已结束")
                if event.state == "received" and type(event.text) == "string" and event.text ~= "" then
                    if s.confirm then return confirm(s, event) end
                    return apply(s, event.text, event.mode == "replace" or s.secret)
                end
                return errorNotice(event.error or "连接已结束，请重新打开远程输入。")
            end
        end
        UI:scheduleIn(0.35, s.poll)
    end
    UI:scheduleIn(0.1, s.poll)
end

function M.open(expected)
    if active then return true end
    local box = Input.findActiveInputTarget()
    if not plugin or not box or (expected and box ~= expected) then
        errorNotice("请先点选要填写的输入框，再点标题栏的 Wi-Fi 图标，或从输入框内向右滑动。")
        return true
    end
    local s = { box=box, before=box.text, pos=box.charpos,
        secret=not not (box.is_password_type or box.text_type=="password") }
    trace("打开远程输入，检查 Wi-Fi")
    plugin:ensureWifiReady(function() if not active then waitForInput(s) end end)
    return true
end

-- Keep the original button rows and title actions untouched. Re-resolve the
-- focused field on every tap, including after keyboard rotation or field changes.
function M.setup(instance)
    plugin = instance
    local InputDialog = require("ui/widget/inputdialog")
    if not InputDialog._kremote_lan_init then
        local init = InputDialog.init
        InputDialog._kremote_lan_init = init
        function InputDialog:init(...)
            if not self.readonly and not self.title_bar_left_icon then
                self.title_bar_left_icon = "wifi"
                self.title_bar_left_icon_tap_callback = function()
                    local fields = self.input_fields
                    local box = fields and fields[self.focused_field_idx or 1] or self._input_widget
                    if box then M.open(box) end
                end
                self._kremote_lan_button = self.title_bar_left_icon_tap_callback
            end
            return init(self, ...)
        end
    end
    local ok, InputText = pcall(require, "ui/widget/inputtext")
    if ok and not InputText._kremote_lan_swipe then
        local swipe = InputText.onSwipeTextBox
        InputText._kremote_lan_swipe = true
        function InputText:onSwipeTextBox(arg, ges)
            if ges and ges.direction == "east" and not self.do_select and Input.isEditableInputBox(self) then
                if self.parent and self.parent.onSwitchFocus and not self.focused then self.parent:onSwitchFocus(self) end
                return M.open(self)
            end
            if swipe then return swipe(self, arg, ges) end
            return false
        end
    end
end

return M
