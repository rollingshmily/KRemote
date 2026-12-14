-- 语音状态胶囊浮层 & 文本注入（VirtualKeyboard / InputDialog / 语音速记 / 语音指令）

local Device = require("device")
local Event = require("ui/event")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InputContainer = require("ui/widget/container/inputcontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local logger = require("logger")

local Refresh = require("kremote_lib/ui_refresh")
local Theme = require("kremote_lib/ui_theme")
local Widgets = require("kremote_lib/ui_widgets")
local AIChat = require("kremote_lib/ai_chat")
local ChoiceDialog = require("kremote_lib/ui_dialog")
local CursorNav = require("kremote_lib/cursor_nav")

local unpack = table.unpack or unpack

local M = {}

local active_toast
local toast_gen = 0

local function buildCapsuleToast(msg, badge)
    local sw = Theme.screenWidth()
    local sh = Theme.screenHeight()
    local max_w = math.min(sw - Theme.dp(48), Theme.dp(460))
    local border = math.max(2, Theme.dp(1.5))
    local pad_h = Theme.dp(16)
    local pad_v = Theme.dp(9)

    local prefix = (badge and badge ~= "") and (badge .. "  ") or ""
    local lbl = Widgets.label(prefix .. tostring(msg or ""), 13, true, Theme.color.ink,
        math.max(80, max_w - 2 * pad_h - 2 * border))

    local pill = FrameContainer:new{
        bordersize = border,
        radius = Theme.dp(20),
        color = Theme.color.ink,
        background = Theme.color.paper,
        padding_top = pad_v,
        padding_bottom = pad_v,
        padding_left = pad_h,
        padding_right = pad_h,
        margin = 0,
        HorizontalGroup:new{
            align = "center",
            lbl,
        },
    }

    local toast = InputContainer:new{
        toast = true,
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        _pill = pill,
    }
    toast[1] = TopContainer:new{
        dimen = toast.dimen,
        VerticalGroup:new{
            align = "center",
            Widgets.vspace(22),
            pill,
        },
    }
    function toast:onShow()
        UIManager:setDirty(self, function()
            local area = self._pill and self._pill.dimen
            return "ui", (area and area.w and area.w > 0) and area or self.dimen
        end)
        return true
    end
    function toast:onCloseWidget()
        Refresh.on_close_floating(self._pill and self._pill.dimen, self.dimen)
    end
    return toast
end

function M.clearToast(expected)
    if expected and expected ~= active_toast then return end
    toast_gen = toast_gen + 1
    if active_toast then
        UIManager:close(active_toast)
        active_toast = nil
    end
end

function M.showToast(msg, timeout, badge)
    if not msg or msg == "" then
        return
    end
    M.clearToast()
    local my_gen = toast_gen
    active_toast = buildCapsuleToast(msg, badge)
    UIManager:show(active_toast)

    local dur = timeout or 2.5
    if dur > 0 and type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(dur, function()
            if toast_gen == my_gen and active_toast then
                UIManager:close(active_toast)
                active_toast = nil
            end
        end)
    end
    return active_toast
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function iterTopDownWidgets()
    if type(UIManager.topdown_widgets_iter) == "function" then
        return UIManager:topdown_widgets_iter()
    end
    local stack = UIManager._window_stack or {}
    local idx = #stack + 1
    return function()
        idx = idx - 1
        while idx >= 1 do
            local entry = stack[idx]
            if entry and entry.widget then
                return entry.widget
            end
            idx = idx - 1
        end
    end
end

local function isCallable(fn)
    if type(fn) == "function" then
        return true
    end
    if type(fn) == "table" then
        local mt = getmetatable(fn)
        return type(mt) == "table" and isCallable(mt.__call)
    end
    return false
end

local function containsWidget(root, target, max_depth)
    if root == target then
        return true
    end
    if type(root) ~= "table" or (max_depth or 0) <= 0 then
        return false
    end
    for i = 1, #root do
        if containsWidget(root[i], target, max_depth - 1) then
            return true
        end
    end
    return false
end

local function isEditableInputBox(box)
    if type(box) ~= "table" or box.readonly == true or box.for_measurement_only == true then
        return false
    end
    if not isCallable(box.addChars) then
        return false
    end
    if isCallable(box.isTextEditable) then
        local ok, editable = pcall(function()
            return box:isTextEditable(false)
        end)
        if ok and editable == false then
            return false
        end
    end
    return true
end

local function findEmbeddedInputBox(node, max_depth)
    if type(node) ~= "table" or (max_depth or 0) <= 0 then
        return nil
    end
    for i = 1, #node do
        local child = node[i]
        if type(child) == "table" then
            if isEditableInputBox(child) and child.focused ~= false then
                return child
            end
            local found = findEmbeddedInputBox(child, max_depth - 1)
            if found then
                return found
            end
        end
    end
    return nil
end

-- Locate any open editable input target on screen.
-- NOTE: KOReader IMEs (including `pinyinime.koplugin` and built-in CJK keyboards) wrap
-- `inputbox.addChars` via `util.wrapMethod`, turning `addChars` from a `function` into a
-- callable `table` (`WrappedFunction_mt` with `__call` and `:raw_method_call`).
-- Using `isCallable` instead of `type(...) == "function"` ensures active input boxes are
-- always recognized even when Pinyin / CJK IME is attached.
local function findActiveInputTarget()
    for widget in iterTopDownWidgets() do
        if type(widget) == "table" and not widget.toast and not widget.invisible and widget.readonly ~= true then
            -- 1. VirtualKeyboard / PhysicalKeyboard modal on top of an InputDialog
            if isEditableInputBox(widget.inputbox) then
                return widget.inputbox, (widget.inputbox.parent or widget)
            end
            -- 2. MultiInputDialog (`input_fields` + `focused_field_idx`)
            if type(widget.input_fields) == "table" and #widget.input_fields > 0 then
                local idx = tonumber(widget.focused_field_idx) or 1
                local focused_box = widget.input_fields[idx]
                if isEditableInputBox(focused_box) and (#widget == 0 or containsWidget(widget, focused_box, 10)) then
                    return focused_box, widget
                end
                for _, field_box in ipairs(widget.input_fields) do
                    if field_box.focused and isEditableInputBox(field_box)
                            and (#widget == 0 or containsWidget(widget, field_box, 10)) then
                        return field_box, widget
                    end
                end
            end
            -- 3. InputDialog (`_input_widget`), guarding against FormDialog subclasses that detach `_input_widget`
            if isEditableInputBox(widget._input_widget) then
                if #widget == 0 or containsWidget(widget, widget._input_widget, 10) then
                    return widget._input_widget, widget
                end
            end
            -- 4. Direct InputText or custom third-party dialog embedding an InputText in its widget tree
            if isEditableInputBox(widget) then
                return widget, (widget.parent or widget)
            end
            local embedded = findEmbeddedInputBox(widget, 6)
            if embedded then
                return embedded, (embedded.parent or widget)
            end
        end
    end
    return nil, nil
end

local function insertCommittedText(inputbox, owner, text)
    -- If an IME wrapper (`pinyinime.koplugin` or KOReader `zh_keyboard`/`ja_keyboard`) is attached,
    -- `onSwitchingKeyboardLayout` triggers its `finishAndResetContext` / `separate` callback to flush
    -- any uncommitted pinyin/stroke preedit cleanly, and `addChars:raw_method_call(text)` commits
    -- the voice transcript directly into `InputText` without re-interpreting single letters as pinyin.
    if type(inputbox.addChars) == "table" and type(inputbox.addChars.raw_method_call) == "function" then
        if isCallable(inputbox.onSwitchingKeyboardLayout) then
            pcall(function()
                inputbox:onSwitchingKeyboardLayout()
            end)
        end
        inputbox.addChars:raw_method_call(text)
    else
        inputbox:addChars(text)
    end
    local dirty_target = owner or inputbox.parent or inputbox
    UIManager:setDirty(dirty_target, "ui")
    if inputbox.parent and inputbox.parent ~= dirty_target then
        UIManager:setDirty(inputbox.parent, "ui")
    end
end

-- LAN edits must target the original field only, never the voice-command
-- dispatcher, quick note or system clipboard fallback.
M.findActiveInputTarget = findActiveInputTarget
M.insertCommittedText = insertCommittedText
M.isEditableInputBox = isEditableInputBox

local function copyToClipboard(text)
    if Device and Device.input and type(Device.input.setClipboardText) == "function" then
        local ok = pcall(Device.input.setClipboardText, text)
        if ok then
            return true
        end
    end
    return false
end

M.copyToClipboard = copyToClipboard

local function appendNoteFile(text)
    local reader_ui = package.loaded["apps/reader/readerui"]
    local book_title = "全局速记"
    local page_info = ""
    if reader_ui and reader_ui.instance then
        local ui = reader_ui.instance
        if ui.doc_props and ui.doc_props.title then
            book_title = tostring(ui.doc_props.title)
        end
        if ui.view and ui.view.state and ui.view.state.page then
            page_info = " (p." .. tostring(ui.view.state.page) .. ")"
        end
        if ui.bookmark and type(ui.bookmark.addBookmark) == "function" then
            pcall(function()
                ui.bookmark:addBookmark(text)
            end)
        end
    end

    local path = "/mnt/us/koreader/kremote_notes.md"
    local f = io.open(path, "a")
    if not f then
        path = "/tmp/kremote_notes.md"
        f = io.open(path, "a")
    end
    if f then
        local ts = os.date("%Y-%m-%d %H:%M:%S")
        f:write(string.format("- [%s] 《%s》%s: %s\n", ts, book_title, page_info, text))
        f:close()
        return true, path
    end
    return false, nil
end

M.appendNoteFile = appendNoteFile

CursorNav.setHooks{
    show_toast = function(msg, timeout, badge) M.showToast(msg, timeout, badge) end,
    clear_toast = function() M.clearToast() end,
    on_ask_ai = function(q, ctx) AIChat.ask(q, ctx) end,
}

local function triggerBookSearch(text)
    local reader_ui = package.loaded["apps/reader/readerui"]
    if reader_ui and reader_ui.instance then
        local ui = reader_ui.instance
        if ui.search and type(ui.search.onShowSearchDialog) == "function" then
            ui.search:onShowSearchDialog(text)
            return true
        end
        UIManager:sendEvent(Event:new("ShowSearchDialog", text))
        return true
    end
    return false
end

local function matchVoiceCommand(text)
    local t = trim(text):gsub("[。！？.!?,，、]+$", "")
    if t == "" or #t > 48 then
        return false
    end
    local exact = {
        ["下一页"] = { "GotoViewRel", 1 },
        ["翻页"] = { "GotoViewRel", 1 },
        ["往后翻"] = { "GotoViewRel", 1 },
        ["上一页"] = { "GotoViewRel", -1 },
        ["往前翻"] = { "GotoViewRel", -1 },
        ["打开目录"] = { "ShowToc" },
        ["目录"] = { "ShowToc" },
        ["添加书签"] = { "ToggleBookmark" },
        ["书签"] = { "ToggleBookmark" },
        ["全刷"] = { "FullRefresh" },
        ["刷新屏幕"] = { "FullRefresh" },
        ["夜间模式"] = { "ToggleNightMode" },
        ["打开菜单"] = { "ShowMenu" },
    }
    local cmd = exact[t]
    if cmd then
        UIManager:sendEvent(Event:new(unpack(cmd)))
        M.showToast("语音指令: " .. t, 1.8, "✓")
        return true
    end
    if t == "光标选词" or t == "开启选词" or t == "开始选词" then
        CursorNav.toggleCursor()
        return true
    elseif t == "关闭选词" or t == "退出选词" then
        CursorNav.exit(false)
        return true
    elseif t == "下一条划线" or t == "查看划线" or t == "查看批注" or t == "查看想法" then
        CursorNav.stepHighlight(1)
        return true
    elseif t == "上一条划线" then
        CursorNav.stepHighlight(-1)
        return true
    end
    local page_num = t:match("跳转到第(%d+)页") or t:match("第(%d+)页")
    if page_num then
        local n = tonumber(page_num)
        if n and n > 0 then
            UIManager:sendEvent(Event:new("GotoPage", n))
            M.showToast("跳转到第 " .. tostring(n) .. " 页", 1.8, "✓")
            return true
        end
    end
    return false
end

function M.openQuickNoteDialog(initial_text)
    local dlg
    dlg = ChoiceDialog.editor{
        title = "随手记",
        allow_newline = true,
        input = initial_text or "",
        input_hint = "写下你的想法，也可以按语音键输入",
        buttons = {
            {
                {
                    text = "关闭",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = "复制",
                    callback = function()
                        local val = trim(dlg:getInputText())
                        UIManager:close(dlg)
                        if val ~= "" then
                            copyToClipboard(val)
                            M.showToast("已复制到剪贴板", 2, "✓")
                        end
                    end,
                },
                {
                    text = "书内搜索",
                    callback = function()
                        local val = trim(dlg:getInputText())
                        UIManager:close(dlg)
                        if val ~= "" then
                            if not triggerBookSearch(val) then
                                M.showToast("仅在阅读书籍时支持书内搜索", 2.5, "○")
                            end
                        end
                    end,
                },
                {
                    text = "保存笔记",
                    is_enter_default = true,
                    callback = function()
                        local val = trim(dlg:getInputText())
                        UIManager:close(dlg)
                        if val ~= "" then
                            local ok, path = appendNoteFile(val)
                            if ok then
                                M.showToast("已保存笔记", 2.2, "✓")
                                logger.dbg("KRemote note saved:", path)
                            else
                                M.showToast("保存笔记失败", 2.5, "×")
                            end
                        end
                    end,
                },
            },
        },
    }
    ChoiceDialog.showWindow(dlg)
    dlg:onShowKeyboard()
end

function M.injectText(text, opts)
    opts = opts or {}
    text = trim(text)
    if text == "" then
        return false
    end

    -- 1. 当前屏幕有打开的可编辑输入框（含 pinyinime / CJK 输入法包装器）：
    --    特判：如果该输入框正是 AI 对话窗的「追问小弹窗」，按遥控器语音键说话时自动拼合文本、关闭小弹窗并直接发起多轮追问！
    local inputbox, owner = findActiveInputTarget()
    if inputbox then
        local followup_viewer = owner and owner._kremote_ai_followup_viewer
        if not followup_viewer and inputbox.parent and inputbox.parent._kremote_ai_followup_viewer then
            followup_viewer = inputbox.parent._kremote_ai_followup_viewer
            owner = inputbox.parent
        end
        if followup_viewer and not followup_viewer.closed then
            local prefix = ""
            if owner and type(owner.getInputText) == "function" then
                local ok_p, cur = pcall(owner.getInputText, owner)
                if ok_p and type(cur) == "string" then
                    prefix = trim(cur)
                end
            end
            local combined = (prefix ~= "") and (prefix .. " " .. text) or text
            followup_viewer:closeFollowupDialog()
            followup_viewer:sendFollowup(combined)
            return true
        end

        local ok, err = pcall(insertCommittedText, inputbox, owner, text)
        if ok then
            logger.dbg("KRemote: injected voice text into active inputbox")
            M.showToast("语音已输入", 1.5, "✓")
            return true
        else
            logger.warn("KRemote: addChars failed:", err)
        end
    end

    -- 2. 处于遥控器「光标选词」「本页划线聚焦」或「微信读书想法弹窗」：
    --    微信读书划线/弹窗下按语音键直接打开微信读书评论；光标选词下说「记笔记：…」存批注、否则问 AI
    if CursorNav.isActive() or CursorNav.isAwaitingVoiceNote()
            or (type(CursorNav.getTopWeinkThoughtPopup) == "function" and CursorNav.getTopWeinkThoughtPopup() ~= nil) then
        if CursorNav.consumeVoiceTranscript(text) then
            return true
        end
    end

    -- 3. AI 对话窗已打开：直接在当前多轮会话中继续语音追问
    if AIChat.isViewerOpen() then
        AIChat.ask(text)
        return true
    end

    -- 4. 精确短语音控制口令（如“下一页”、“打开目录”、“光标选词”、“查看批注”）
    if opts.voice_commands ~= false and matchVoiceCommand(text) then
        return true
    end

    -- 5. 普通阅读态下显式说“记笔记：…”直接记入读书笔记，无需打开速记弹窗
    local spoken_note = text:match("^记笔记[:：，,%s]*(.+)$") or text:match("^记想法[:：，,%s]*(.+)$")
    if spoken_note and spoken_note ~= "" then
        local ok = appendNoteFile(spoken_note)
        M.showToast(ok and "已记入读书笔记" or "保存笔记失败", 2.2, ok and "✓" or "×")
        return true
    end

    -- 6. 无输入框默认行为：AI 语音对话（自动携带当前书籍信息与本页正文上下文）
    local mode = opts.no_input_mode or "ai_chat"
    if mode == "ai_chat" then
        AIChat.ask(text)
        return true
    elseif mode == "clipboard" then
        copyToClipboard(text)
        M.showToast("已复制: " .. text, 2.8, "✓")
        return true
    elseif mode == "search" then
        if triggerBookSearch(text) then
            return true
        end
        M.openQuickNoteDialog(text)
        return true
    else
        M.openQuickNoteDialog(text)
        return true
    end
end

return M
