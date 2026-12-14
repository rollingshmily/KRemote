-- SPDX-License-Identifier: AGPL-3.0-only
-- Each request owns exactly one KOReader field and one short-lived network worker.
local UI = require("ui/uimanager")
local Device = require("device")
local Dialog = require("kremote_lib/ui_dialog")
local Input = require("kremote_lib/voice_inject")
local ok_image, ImageWidget = pcall(require, "ui/widget/imagewidget")
if not ok_image then ImageWidget = nil end

local asset_dir = debug.getinfo(1, "S").source:match("^@(.*/)") or "plugins/kremote.koplugin/kremote_lib/"
local ICON_FILE = asset_dir .. "lan_input.svg"
local HOLD_TIP = "远程输入：手机扫码或电脑网页向此框打字"

local M = { ICON_FILE = ICON_FILE }
local plugin, active

local function getPlugin()
    return type(plugin) == "function" and plugin() or plugin
end

local function prefEnabled(key, default_val)
    local p = getPlugin()
    if not p or type(p.getPref) ~= "function" then return default_val end
    local v = p:getPref(key)
    if v == nil then return default_val end
    return v == true
end

-- Stage names below are constants. Do not pass incoming events, field
-- metadata, QR URLs or error strings to the log.
local function trace(stage)
    local p = getPlugin()
    local backend = p and p.backend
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

local function sameFieldText(s)
    local box = Input.findActiveInputTarget()
    return box == s.box and Input.isEditableInputBox(box) and box.text == s.before
end

local function current(s, ignore_cursor)
    return sameFieldText(s) and (ignore_cursor or s.box.charpos == s.pos)
end

local function errorNotice(text)
    Dialog.notice{ title = "远程输入", text = text }
end

local function salvageOrError(s, reason, text)
    if s.secret or type(text) ~= "string" or text == "" or type(Input.copyToClipboard) ~= "function" then
        return errorNotice(reason)
    end
    Dialog.notice{
        title = "远程输入未自动填入",
        text = reason .. "\n你可以将刚收到的内容复制到剪贴板，再手动粘贴。",
        ok_text = "复制到剪贴板",
        cancel_text = "丢弃",
        ok_callback = function()
            if Input.copyToClipboard(text) then
                Input.showToast("已复制到剪贴板", 2.2, "✓")
            else
                errorNotice("复制到剪贴板失败，请重试。")
            end
        end,
    }
end

local function apply(s, text, replace)
    if not current(s, replace) then
        return salvageOrError(s, "输入框或光标已改变，本次内容未自动写入。", text)
    end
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
        salvageOrError(s, "当前输入框不支持整段替换，请使用插入模式。", text)
    end
end

local function confirm(s, event)
    local text = event.text
    local replace = event.mode == "replace" or s.secret
    if not current(s, replace) then
        return salvageOrError(s, "输入目标已改变，未直接填入原输入框。", text)
    end
    local _, size = text:gsub("[^\128-\191]", "")
    local summary = s.secret and "私密内容已隐藏。请确认是你刚才发送的内容。" or text
    if not s.secret and #text > 480 then
        local cut = 481
        while cut > 1 and text:byte(cut) >= 128 and text:byte(cut) < 192 do cut = cut - 1 end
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
    local p = getPlugin()
    if not p or not sameFieldText(s) then trace("启动前输入框已改变") return end
    s.pos = s.box.charpos
    trace("准备启动接收进程")
    s.confirm = prefEnabled("lan_input_confirm", false)
    local worker, err = p.backend:startRemoteInput{
        confirm = s.confirm,
        require_pin = prefEnabled("lan_input_pin", false),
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
        local event = worker:poll()
        if not (event and event.state == "received") and not sameFieldText(s) then
            return stop(s, "输入框已改变")
        end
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
    local p = getPlugin()
    local box = Input.findActiveInputTarget()
    if not p or not box or (expected and box ~= expected) then
        errorNotice("请先点选要填写的输入框，再点标题栏的远程输入图标，或从输入框内向右滑动。")
        return true
    end
    local s = { box=box, before=box.text, pos=box.charpos,
        secret=not not (box.is_password_type or box.text_type=="password") }
    trace("打开远程输入，检查 Wi-Fi")
    p:ensureWifiReady(function() if not active then waitForInput(s) end end)
    return true
end

local function styleTitleBarLeftButton(tb, hold_cb)
    if type(tb) ~= "table" then return end
    tb.left_icon_hold_callback = hold_cb
    local btn = tb.left_button
    if type(btn) ~= "table" then return end
    btn.hold_callback = hold_cb
    if ImageWidget and btn.image then
        local old_img = btn.image
        local sz = (type(old_img.getSize) == "function" and old_img:getSize()) or {}
        local w = tonumber(btn.width) or tonumber(old_img.width) or tonumber(sz.w) or 24
        local h = tonumber(btn.height) or tonumber(old_img.height) or tonumber(sz.h) or w
        local ok, custom_img = pcall(ImageWidget.new, ImageWidget, {
            file = ICON_FILE,
            is_icon = true,
            width = w,
            height = h,
        })
        if ok and custom_img then
            btn.image = custom_img
            if type(btn.horizontal_group) == "table" then
                for i, child in ipairs(btn.horizontal_group) do
                    if child == old_img then
                        btn.horizontal_group[i] = custom_img
                        break
                    end
                end
            end
            if type(old_img.free) == "function" then
                pcall(old_img.free, old_img)
            end
        end
    end
end

local function attachCustomTitleBarIcon(dlg)
    local tb = dlg and dlg.title_bar
    if type(tb) ~= "table" then return end
    local hold_cb = dlg.title_bar_left_icon_hold_callback
    styleTitleBarLeftButton(tb, hold_cb)
    if type(tb.init) == "function" and not tb._kremote_lan_tb_wrapped then
        local orig_tb_init = tb.init
        tb._kremote_lan_tb_wrapped = true
        tb.init = function(self_tb, ...)
            local r = orig_tb_init(self_tb, ...)
            styleTitleBarLeftButton(self_tb, hold_cb)
            return r
        end
    end
end

-- Keep the original button rows and title actions untouched. Re-resolve the
-- focused field on every tap, including after keyboard rotation or field changes.
function M.setup(instance)
    plugin = instance
    local InputDialog = require("ui/widget/inputdialog")
    if not InputDialog._kremote_lan_init then
        InputDialog._kremote_lan_init = InputDialog.init
        function InputDialog:init(...)
            local inject_icon = false
            if not self.readonly and not self.title_bar_left_icon and prefEnabled("lan_input_icon", true) then
                inject_icon = true
                self.title_bar_left_icon = "kremote_lan_input"
                self.title_bar_left_icon_tap_callback = function()
                    local fields = self.input_fields
                    local box = fields and fields[self.focused_field_idx or 1] or self._input_widget
                    if box then M.open(box) end
                end
                self.title_bar_left_icon_hold_callback = function()
                    Input.showToast(HOLD_TIP, 2.5, "○")
                end
                self._kremote_lan_button = self.title_bar_left_icon_tap_callback
            end
            local res = InputDialog._kremote_lan_init(self, ...)
            if inject_icon then
                attachCustomTitleBarIcon(self)
            end
            return res
        end
    end
    local ok, InputText = pcall(require, "ui/widget/inputtext")
    if ok and not InputText._kremote_lan_swipe then
        local swipe = InputText.onSwipeTextBox
        InputText._kremote_lan_swipe = true
        function InputText:onSwipeTextBox(arg, ges)
            if ges and ges.direction == "east" and not self.do_select
                    and prefEnabled("lan_input_swipe", true) and Input.isEditableInputBox(self) then
                if self.parent and self.parent.onSwitchFocus and not self.focused then self.parent:onSwitchFocus(self) end
                return M.open(self)
            end
            if swipe then return swipe(self, arg, ges) end
            return false
        end
    end
end

return M
