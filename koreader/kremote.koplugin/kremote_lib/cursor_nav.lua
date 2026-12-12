-- 遥控器光标选词 & 本页划线/想法（批注）免触屏导航引擎
-- 支持流式文档（EPUB/MOBI/AZW3/TXT/FB2）与版式文档（PDF/DjVu），全程支持遥控方向键 + OK + 返回 + 语音键联动。

local Event = require("ui/event")
local Geom = require("ui/geometry")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
if not ok_bb then Blitbuffer = nil end

local ChoiceDialog = require("kremote_lib/ui_dialog")
local Theme = require("kremote_lib/ui_theme")

local M = {}

local state = {
    mode = nil,             -- nil | "cursor" | "fine_cursor" | "highlight"
    await_voice_note = false,
    sentences = {},         -- ordered sentence items on current page
    anchor_idx = 1,
    end_idx = 1,
    fine_side = "end",      -- "start" | "end"
    fine_sel = nil,         -- { text, pos0, pos1, page, pboxes, sboxes, start_wi, end_wi }
    pdf_words = {},         -- flattened words on current PDF page for fine adjustment
    highlights = {},        -- { { index = anno_idx, item = anno, source = ... } } on current page
    hl_cursor = 1,
    last_hl_page_sig = nil, -- remembers highlight cursor across Weink native thought_popup open/close
    last_hl_cursor = 0,
    ai_ask_handler = nil,   -- function(question, ctx_override) injected by ai_chat / voice_inject
    toast_fn = nil,         -- function(msg, timeout, badge)
    clear_toast_fn = nil,
}

function M.setHooks(hooks)
    hooks = hooks or {}
    if hooks.on_ask_ai then
        state.ai_ask_handler = hooks.on_ask_ai
    end
    if hooks.show_toast then
        state.toast_fn = hooks.show_toast
    end
    if hooks.clear_toast then
        state.clear_toast_fn = hooks.clear_toast
    end
end

local function showToast(msg, timeout, badge)
    if state.toast_fn then
        state.toast_fn(msg, timeout, badge)
    end
end

local function clearToast()
    if state.clear_toast_fn then
        state.clear_toast_fn()
    end
end

local function cleanText(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function utf8Preview(s, max_chars)
    s = cleanText(s)
    max_chars = max_chars or 24
    local count = 0
    local i = 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        local step = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        count = count + 1
        if count > max_chars then
            return s:sub(1, i - 1) .. "…"
        end
        i = i + step
    end
    return s
end

local ReadingContext = require("kremote_lib/reading_context")

local function getReaderUI()
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local ui = ReaderUI and ReaderUI.instance
    if not ui or not ui.document or not ui.view then
        return nil
    end
    if type(UIManager.isWidgetShown) == "function" and not UIManager:isWidgetShown(ui) then
        return nil
    end
    return ui
end

-- ---------------------------------------------------------------------------
-- 微信读书 (weink.koplugin) 运行时探测与原生想法弹窗联动（完全可选，未安装时零开销）
-- ---------------------------------------------------------------------------
local function findWeinkPlugin(ui)
    if type(ui) ~= "table" then
        return nil
    end
    if type(ui.weink) == "table" then
        return ui.weink
    end
    for _, child in ipairs(ui) do
        if type(child) == "table" and child.name == "weink" then
            return child
        end
    end
    return nil
end

function M.isWeinkThoughtPopup(w)
    if type(w) ~= "table" or w._pages == nil then
        return false
    end
    return type(w.changePage) == "function"
        or (type(w._scroll_container) == "table" and type(w._scroll_container.scrollToPage) == "function")
end

function M.isWeinkDictPopup(w)
    if not M.isWeinkThoughtPopup(w) then
        return false
    end
    return w.items == nil and (w.blocks ~= nil or w.word ~= nil or type(w.reopen) == "function")
end

function M.getMode()
    return state.mode
end

function M.getTopWeinkThoughtPopup()
    local stack = UIManager._window_stack or {}
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and not w.toast then
            if M.isWeinkThoughtPopup(w) then
                return w
            end
            return nil
        end
    end
    return nil
end

function M.closeTopWeinkThoughtPopup()
    local w = M.getTopWeinkThoughtPopup()
    if not w then
        return false
    end
    pcall(function()
        if type(w.onClose) == "function" then
            w:onClose()
        else
            UIManager:close(w)
        end
    end)
    return true
end

function M.handleWeinkPopupKey(w, btn, gesture)
    if not M.isWeinkThoughtPopup(w) then
        return false
    end
    if btn == "down" or btn == "right" then
        if type(w.changePage) == "function" then
            pcall(w.changePage, w, 1)
        elseif w._scroll_container and type(w._scroll_container.scrollToPage) == "function" then
            pcall(w._scroll_container.scrollToPage, w._scroll_container, 1)
        end
        return true
    elseif btn == "up" or btn == "left" then
        if type(w.changePage) == "function" then
            pcall(w.changePage, w, -1)
        elseif w._scroll_container and type(w._scroll_container.scrollToPage) == "function" then
            pcall(w._scroll_container.scrollToPage, w._scroll_container, -1)
        end
        return true
    elseif btn == "back" or (btn == "ok" and (not gesture or gesture == "click")) then
        pcall(function()
            if type(w.onClose) == "function" then
                w:onClose()
            else
                UIManager:close(w)
            end
        end)
        return true
    end
    return false
end

local WEINK_PLACEHOLDER_THOUGHTS = {
    ["No thoughts were returned for this underline."] = true,
    ["该划线暂无公开想法。"] = true,
}

local function summarizeWeinkThoughts(items)
    if type(items) ~= "table" or #items == 0 then
        return "", "", 0
    end
    local lines = {}
    local first_preview = ""
    local real_count = 0
    for _, it in ipairs(items) do
        if type(it) == "table" then
            local content = cleanText(it.content or "")
            local author = cleanText(it.author or "")
            if content ~= "" and not WEINK_PLACEHOLDER_THOUGHTS[content] then
                real_count = real_count + 1
                if first_preview == "" then
                    first_preview = (author ~= "" and author ~= "WeRead" and author ~= "微信读书")
                        and (author .. ": " .. content)
                        or content
                end
                if #lines < 10 then
                    local meta = (author ~= "" and author or "书友")
                    local likes = tonumber(it.likes_count) or 0
                    if likes > 0 then
                        meta = string.format("%s · %d赞", meta, likes)
                    end
                    lines[#lines + 1] = string.format("【%s】%s", meta, content)
                end
            end
        end
    end
    return table.concat(lines, "\n"), first_preview, real_count
end

function M.isActive()
    return state.mode ~= nil
end

function M.getMode()
    return state.mode
end

function M.isAwaitingVoiceNote()
    return state.await_voice_note == true
end

local function clearRenderedSelection(ui)
    ui = ui or getReaderUI()
    if not ui then
        return
    end
    if ui.view and type(ui.view.view_modules) == "table" then
        ui.view.view_modules.kremote_cursor = nil
    end
    if ui.view and ui.view.highlight and type(ui.view.highlight.temp) == "table" then
        ui.view.highlight.temp = {}
    end
    if ui.highlight then
        if type(ui.highlight.clear) == "function" then
            pcall(ui.highlight.clear, ui.highlight)
        else
            ui.highlight.selected_text = nil
        end
    end
    UIManager:setDirty(ui.dialog or ui, "ui")
end

function M.exit(silent)
    local was_active = state.mode ~= nil or state.await_voice_note
    state.mode = nil
    state.await_voice_note = false
    state.sentences = {}
    state.fine_sel = nil
    state.pdf_words = {}
    state.highlights = {}
    if was_active then
        clearRenderedSelection()
        if not silent then
            showToast("已退出选词/批注浏览，恢复正常翻页", 1.5, "○")
        else
            clearToast()
        end
    end
end

-- ---------------------------------------------------------------------------
-- 提取当前屏幕可见正文 & 书籍上下文（供 AI 对话自动注入）
-- ---------------------------------------------------------------------------
function M.getCurrentPageText(max_bytes)
    max_bytes = max_bytes or 4800
    local ui = getReaderUI()
    if not ui or not ui.document then
        return ""
    end
    local doc = ui.document
    local txt = ""
    if ui.rolling then
        local sw = ui.screen_w or Theme.screenWidth()
        local sh = ui.screen_h or Theme.screenHeight()
        local ok, res = pcall(doc.getTextFromPositions, doc,
            { x = 4, y = 4 }, { x = math.max(8, sw - 4), y = math.max(8, sh - 4) }, true)
        if ok and type(res) == "table" and type(res.text) == "string" then
            txt = res.text
        end
    else
        local ok_p, page = pcall(ui.getCurrentPage, ui)
        if ok_p and page and type(doc.getTextBoxes) == "function" then
            local ok_b, boxes = pcall(doc.getTextBoxes, doc, page)
            if ok_b and type(boxes) == "table" then
                local lines = {}
                for _, line in ipairs(boxes) do
                    if type(line) == "table" then
                        local words = {}
                        for _, w in ipairs(line) do
                            if type(w) == "table" and type(w.word) == "string" then
                                words[#words + 1] = w.word
                            end
                        end
                        if #words > 0 then
                            lines[#lines + 1] = table.concat(words, " ")
                        end
                    end
                end
                txt = table.concat(lines, "\n")
            end
        end
    end
    txt = (txt or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if #txt > max_bytes then
        txt = ReadingContext.limit(txt, max_bytes)
    end
    return txt
end

local function currentCursorSelection()
    if state.mode == "fine_cursor" and state.fine_sel then
        return state.fine_sel
    end
    if state.mode == "cursor" and #state.sentences > 0 then
        local a = math.max(1, math.min(#state.sentences, state.anchor_idx))
        local b = math.max(a, math.min(#state.sentences, state.end_idx))
        if a == b then
            return state.sentences[a]
        end
        local first = state.sentences[a]
        local last = state.sentences[b]
        local ui = getReaderUI()
        if ui and ui.rolling and first.pos0 and last.pos1 then
            local ok, combined = pcall(ui.document.getTextFromXPointers, ui.document, first.pos0, last.pos1)
            local sboxes = nil
            if type(ui.document.getScreenBoxesFromPositions) == "function" then
                local ok_sb, sb = pcall(ui.document.getScreenBoxesFromPositions, ui.document, first.pos0, last.pos1, true)
                if ok_sb then sboxes = sb end
            end
            local merged_text = (ok and type(combined) == "string" and combined ~= "") and combined or nil
            if not merged_text then
                local parts = {}
                for i = a, b do parts[#parts + 1] = state.sentences[i].text end
                merged_text = table.concat(parts, "")
            end
            return {
                text = merged_text,
                pos0 = first.pos0,
                pos1 = last.pos1,
                sboxes = sboxes,
            }
        else
            local parts, pboxes = {}, {}
            for i = a, b do
                parts[#parts + 1] = state.sentences[i].text
                for _, pb in ipairs(state.sentences[i].pboxes or {}) do
                    pboxes[#pboxes + 1] = pb
                end
            end
            return {
                text = table.concat(parts, " "),
                page = first.page,
                pos0 = first.pos0,
                pos1 = last.pos1,
                pboxes = pboxes,
                sboxes = pboxes,
            }
        end
    end
    return nil
end

function M.getPreviousPages()
    return ReadingContext.previousPages(getReaderUI())
end

function M.getReadingContext()
    local ui = getReaderUI()
    local ctx = {
        has_doc = ui ~= nil,
        title = "",
        author = "",
        progress_pct = nil,
        page_text = "",
        selected_text = "",
        selected_note = "",
        highlight_index = nil,
        selection = nil,
    }
    if not ui then
        return ctx
    end
    local props = ui.doc_props
    if not props and ui.document and type(ui.document.getProps) == "function" then
        local ok, p = pcall(ui.document.getProps, ui.document)
        if ok then props = p end
    end
    if type(props) == "table" then
        ctx.title = tostring(props.display_title or props.title or "")
        ctx.author = tostring(props.authors or props.author or "")
    end
    if ui.document and type(ui.document.getPageCount) == "function" and type(ui.getCurrentPage) == "function" then
        local ok1, cur = pcall(ui.getCurrentPage, ui)
        local ok2, total = pcall(ui.document.getPageCount, ui.document)
        if ok1 and ok2 and tonumber(cur) and tonumber(total) and total > 0 then
            ctx.progress_pct = math.floor((cur / total) * 1000) / 10
        end
    end

    if state.mode == "highlight" and #state.highlights > 0 then
        local entry = state.highlights[state.hl_cursor]
        if entry and entry.item then
            ctx.selected_text = tostring(entry.item.text or "")
            ctx.selected_note = tostring(entry.item.note or "")
            ctx.highlight_index = entry.index
            if not entry.index and entry.item.pos0 and entry.item.pos1 then
                ctx.selection = entry.item
            end
        end
    else
        local weink_popup = M.getTopWeinkThoughtPopup()
        if weink_popup and type(weink_popup.items) == "table" and #weink_popup.items > 0 then
            local first_it = weink_popup.items[1]
            ctx.selected_text = cleanText(first_it and first_it.abstract or "")
            ctx.selected_note = (summarizeWeinkThoughts(weink_popup.items))
            M.closeTopWeinkThoughtPopup()
        else
            local sel = currentCursorSelection()
            if sel and type(sel.text) == "string" and sel.text ~= "" then
                ctx.selected_text = sel.text
                ctx.selection = sel
            elseif ui.highlight and type(ui.highlight.selected_text) == "table"
                    and type(ui.highlight.selected_text.text) == "string" then
                ctx.selected_text = ui.highlight.selected_text.text
                ctx.selection = ui.highlight.selected_text
            end
        end
    end

    if ui.toc and ui.toc.getTocTitleByPage and ui.getCurrentPage then
        local ok, chapter = pcall(function() return ui.toc:getTocTitleByPage(ui:getCurrentPage()) end)
        if ok then ctx.chapter = cleanText(chapter) end
    end
    ctx.page_text = M.getCurrentPageText(4500)
    return ctx
end

-- ---------------------------------------------------------------------------
-- 静默保存划线 / 批注想法（完全免触屏，不弹软键盘）
-- ---------------------------------------------------------------------------
function M.saveSelectionAsHighlight(sel_override)
    local ui = getReaderUI()
    if not ui or not ui.highlight or not ui.annotation then
        return nil, "当前不在书籍阅读界面"
    end
    local sel = sel_override or currentCursorSelection()
    if not sel or not sel.pos0 or not sel.pos1 or cleanText(sel.text) == "" then
        return nil, "未选中有效文字"
    end
    local previous_selection = ui.highlight.selected_text
    ui.highlight.selected_text = {
        text = sel.text,
        pos0 = sel.pos0,
        pos1 = sel.pos1,
        pboxes = sel.pboxes,
        sboxes = sel.sboxes,
        ext = sel.ext,
    }
    local ok, idx = pcall(ui.highlight.saveHighlight, ui.highlight, false)
    ui.highlight.selected_text = previous_selection
    if not ok or not idx then
        return nil, "保存划线失败"
    end
    return idx, nil
end

function M.attachNoteToHighlight(index, note_text, append_mode)
    local ui = getReaderUI()
    if not ui or not ui.annotation or type(ui.annotation.annotations) ~= "table" then
        return false, "当前不在书籍阅读界面"
    end
    local anno = ui.annotation.annotations[index]
    if not anno then
        return false, "未找到目标划线"
    end
    note_text = (note_text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if note_text == "" then
        return false, "批注内容为空"
    end
    local had_note = type(anno.note) == "string" and anno.note ~= ""
    if had_note and append_mode ~= false then
        anno.note = anno.note .. "\n\n" .. note_text
    else
        anno.note = note_text
    end
    if ui.highlight and type(ui.highlight.writePdfAnnotation) == "function" then
        pcall(ui.highlight.writePdfAnnotation, ui.highlight, "content", anno, anno.note)
    end
    if not had_note then
        ui:handleEvent(Event:new("AnnotationsModified", { anno, nb_highlights_added = -1, nb_notes_added = 1 }))
    elseif type(ui.annotation.onAnnotationsModified) == "function" then
        pcall(ui.annotation.onAnnotationsModified, ui.annotation, { anno })
    else
        ui:handleEvent(Event:new("AnnotationsModified", { anno }))
    end
    UIManager:setDirty(ui.dialog or ui, "ui")
    return true, nil
end

function M.saveNoteForCurrentContext(note_text, ctx_override)
    local ctx = ctx_override or M.getReadingContext()
    if not ctx.has_doc then
        return false, "当前不在书籍阅读界面"
    end
    local idx = ctx.highlight_index
    if not idx then
        local sel = ctx.selection or currentCursorSelection()
        if not sel then
            return false, "当前未选中文字或划线"
        end
        local err
        idx, err = M.saveSelectionAsHighlight(sel)
        if not idx then
            return false, err
        end
    end
    local ok, err = M.attachNoteToHighlight(idx, note_text, true)
    if not ok then
        return false, err
    end
    return true, idx
end

-- ---------------------------------------------------------------------------
-- 自然语义与标点断句引擎（按句号/问号/叹号/分号/省略号，以及长句的自然逗号/冒号/破折号节奏切分）
-- ---------------------------------------------------------------------------
local OPEN_BRACKETS = {
    ["（"] = true, ["("] = true, ["《"] = true, ["〈"] = true, ["【"] = true, ["["] = true,
}
local CLOSE_BRACKETS = {
    ["）"] = true, [")"] = true, ["》"] = true, ["〉"] = true, ["】"] = true, ["]"] = true,
}
local CLOSING_TRAILERS = {
    ["”"] = true, ["’"] = true, ['"'] = true, ["'"] = true,
    ["）"] = true, [")"] = true, ["】"] = true, ["]"] = true, ["》"] = true, ["〉"] = true,
}
local PRIMARY_SENT_ENDS = {
    ["。"] = true, ["！"] = true, ["？"] = true, ["；"] = true,
    ["!"] = true, ["?"] = true, [";"] = true, ["…"] = true,
}
local SECONDARY_CLAUSE_PAUSES = {
    ["，"] = true, ["："] = true, ["—"] = true,
}

local function isWhitespaceRune(r)
    return r == " " or r == "\t" or r == "\r" or r == "\n" or r == "　" or r == "\194\160"
end

local function isAsciiDigit(r)
    return type(r) == "string" and #r == 1 and r >= "0" and r <= "9"
end

local function isAsciiAlnum(r)
    if type(r) ~= "string" or #r ~= 1 then
        return false
    end
    return (r >= "0" and r <= "9") or (r >= "A" and r <= "Z") or (r >= "a" and r <= "z")
end

local function utf8ToRunes(s)
    local runes = {}
    if type(s) ~= "string" or s == "" then
        return runes
    end
    local i, len = 1, #s
    while i <= len do
        local b = s:byte(i)
        local step = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        runes[#runes + 1] = s:sub(i, i + step - 1)
        i = i + step
    end
    return runes
end

local function countNonWhitespaceRunes(s)
    if type(s) ~= "string" or s == "" then
        return 0
    end
    local count = 0
    local i, len = 1, #s
    while i <= len do
        local b = s:byte(i)
        local step = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        local r = s:sub(i, i + step - 1)
        if not isWhitespaceRune(r) then
            count = count + 1
        end
        i = i + step
    end
    return count
end

local ENGLISH_ABBREVS = {
    mr = true, mrs = true, ms = true, dr = true, prof = true, sr = true, jr = true,
    st = true, vs = true, etc = true, fig = true, no = true, vol = true, ch = true,
    inc = true, ltd = true, co = true, corp = true, ed = true, cf = true, al = true,
}

local function isPrimaryTerminatorAt(runes, idx, vis_in_clause)
    local r = runes[idx]
    if not r then
        return false
    end
    if PRIMARY_SENT_ENDS[r] then
        return true
    end
    if r == "." then
        -- "..." 省略号视为断句点
        if runes[idx + 1] == "." then
            return true
        end
        -- 排除小数 3.14、列表序号 1. 、域名/缩写 cpa.sinohunk.com / U.S. / Dr. / Mr.
        local prev_r = runes[idx - 1]
        local next_r = runes[idx + 1]
        if isAsciiDigit(prev_r) and (isAsciiDigit(next_r) or (vis_in_clause or 0) <= 4) then
            return false
        end
        if isAsciiAlnum(next_r) then
            return false
        end
        if prev_r and #prev_r == 1 and prev_r >= "A" and prev_r <= "Z"
                and (not runes[idx - 2] or not isAsciiAlnum(runes[idx - 2])) then
            return false
        end
        -- 检查常见英文称谓/术语缩写（Dr. / Mr. / Fig. / etc.）
        local w_start = idx - 1
        while w_start >= 1 and idx - w_start <= 6 and isAsciiAlnum(runes[w_start]) do
            w_start = w_start - 1
        end
        local word_before = table.concat(runes, "", w_start + 1, idx - 1):lower()
        if ENGLISH_ABBREVS[word_before] then
            return false
        end
        return true
    end
    return false
end

local function isSecondaryPauseAt(runes, idx)
    local r = runes[idx]
    if not r then
        return false
    end
    if SECONDARY_CLAUSE_PAUSES[r] then
        return true
    end
    if r == "," or r == ":" then
        local prev_r = runes[idx - 1]
        local next_r = runes[idx + 1]
        -- 排除千分位 10,000、时间 03:15、URL https://
        if isAsciiDigit(prev_r) and isAsciiDigit(next_r) then
            return false
        end
        if r == ":" and next_r == "/" then
            return false
        end
        return true
    end
    return false
end

local function runeVisualWeight(r)
    if type(r) ~= "string" or r == "" or isWhitespaceRune(r) then
        return 0
    end
    -- 中文/全角字符占 1 个视觉宽度，英文字母与数字按 0.5 视觉宽度折算，避免英文长词或中英混排误断句
    return (r:byte(1) < 0x80) and 0.5 or 1.0
end

-- 将一段或多段文本按自然阅读呼吸节奏切分为有序分句列表（纯函数，可直接供单元测试验证）
function M.splitTextIntoNaturalClauses(text)
    local out = {}
    if type(text) ~= "string" or text == "" then
        return out
    end
    local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")

    -- 自然分句阈值（按中文等价视觉字宽计）：短句保持完整不碎跳，长复合句在 >=14 字宽的自然逗号/冒号/破折号处断句，且不留 <8 字孤立短尾
    local MIN_CLAUSE_WEIGHT = 14
    local MIN_TAIL_WEIGHT = 8
    local MAX_UNPUNCTUATED_WEIGHT = 68

    for para in (normalized .. "\n"):gmatch("(.-)\n") do
        local runes = utf8ToRunes(para)
        local n = #runes
        -- 去掉段落首尾空白
        local first_i = 1
        while first_i <= n and isWhitespaceRune(runes[first_i]) do
            first_i = first_i + 1
        end
        local last_i = n
        while last_i >= first_i and isWhitespaceRune(runes[last_i]) do
            last_i = last_i - 1
        end

        if first_i <= last_i then
            -- 预计算每个位置距离下一个主句末标点（。！？；…）或段尾还有多少视觉字宽，避免切出两三字的碎尾巴
            local vis_to_primary = {}
            local acc_tail = 0
            for k = last_i, first_i, -1 do
                vis_to_primary[k] = acc_tail
                local rk = runes[k]
                if PRIMARY_SENT_ENDS[rk] or (rk == "." and not isAsciiAlnum(runes[k + 1]) and not isAsciiDigit(runes[k - 1])) then
                    acc_tail = 0
                else
                    acc_tail = acc_tail + runeVisualWeight(rk)
                end
            end

            local para_clauses = {}
            local c_start = first_i
            local vis_count = 0
            local vis_weight = 0
            local bracket_depth = 0
            local i = first_i

            local function emitSlice(s_idx, e_idx)
                while s_idx <= e_idx and isWhitespaceRune(runes[s_idx]) do
                    s_idx = s_idx + 1
                end
                while e_idx >= s_idx and isWhitespaceRune(runes[e_idx]) do
                    e_idx = e_idx - 1
                end
                if s_idx <= e_idx then
                    para_clauses[#para_clauses + 1] = table.concat(runes, "", s_idx, e_idx)
                end
            end

            while i <= last_i do
                local r = runes[i]
                if not isWhitespaceRune(r) then
                    vis_count = vis_count + 1
                    vis_weight = vis_weight + runeVisualWeight(r)
                end
                if OPEN_BRACKETS[r] then
                    bracket_depth = bracket_depth + 1
                elseif CLOSE_BRACKETS[r] and bracket_depth > 0 then
                    bracket_depth = bracket_depth - 1
                end

                local broke = false
                if bracket_depth == 0 and isPrimaryTerminatorAt(runes, i, vis_count) then
                    -- 吸收连续省略号/句点/感叹问号组合（…… / ... / ？！）及紧随的后引号/后括号
                    while i < last_i and (runes[i + 1] == r or runes[i + 1] == "…" or runes[i + 1] == "！" or runes[i + 1] == "？" or runes[i + 1] == "!" or runes[i + 1] == "?") do
                        i = i + 1
                        vis_count = vis_count + 1
                        vis_weight = vis_weight + runeVisualWeight(runes[i])
                    end
                    while i < last_i and CLOSING_TRAILERS[runes[i + 1]] do
                        i = i + 1
                        vis_count = vis_count + 1
                        vis_weight = vis_weight + runeVisualWeight(runes[i])
                        if CLOSE_BRACKETS[runes[i]] and bracket_depth > 0 then
                            bracket_depth = bracket_depth - 1
                        end
                    end
                    if vis_count >= 2 or i == last_i then
                        emitSlice(c_start, i)
                        c_start = i + 1
                        while c_start <= last_i and isWhitespaceRune(runes[c_start]) do
                            c_start = c_start + 1
                        end
                        i = c_start
                        vis_count = 0
                        vis_weight = 0
                        broke = true
                    end
                elseif bracket_depth == 0 and isSecondaryPauseAt(runes, i) then
                    -- 吸收连续破折号 —— 以及紧贴逗号后的反引号（如 “是个工作狂人，”他的弟子说）
                    while i < last_i and runes[i + 1] == "—" do
                        i = i + 1
                        vis_count = vis_count + 1
                        vis_weight = vis_weight + runeVisualWeight(runes[i])
                    end
                    while i < last_i and (runes[i + 1] == "”" or runes[i + 1] == "’" or runes[i + 1] == '"') do
                        i = i + 1
                        vis_count = vis_count + 1
                        vis_weight = vis_weight + runeVisualWeight(runes[i])
                    end
                    local tail_vis = vis_to_primary[i] or 0
                    if vis_weight >= MIN_CLAUSE_WEIGHT and tail_vis >= MIN_TAIL_WEIGHT then
                        emitSlice(c_start, i)
                        c_start = i + 1
                        while c_start <= last_i and isWhitespaceRune(runes[c_start]) do
                            c_start = c_start + 1
                        end
                        i = c_start
                        vis_count = 0
                        vis_weight = 0
                        broke = true
                    end
                elseif bracket_depth == 0 and vis_weight >= MAX_UNPUNCTUATED_WEIGHT and isWhitespaceRune(r)
                        and (vis_to_primary[i] or 0) >= MIN_TAIL_WEIGHT then
                    emitSlice(c_start, i - 1)
                    c_start = i + 1
                    while c_start <= last_i and isWhitespaceRune(runes[c_start]) do
                        c_start = c_start + 1
                    end
                    i = c_start
                    vis_count = 0
                    vis_weight = 0
                    broke = true
                end

                if not broke then
                    i = i + 1
                end
            end

            if c_start <= last_i then
                -- 若段尾残余不足 4 个字符且前一句不是句末终结符，并入上一分句避免生硬碎尾
                if #para_clauses > 0 and vis_count > 0 and vis_count < 4 then
                    local prev = para_clauses[#para_clauses]
                    if not prev:match("[。！？；…!?;][”’）)】》\"']*$") then
                        para_clauses[#para_clauses] = prev .. table.concat(runes, "", c_start, last_i)
                    else
                        emitSlice(c_start, last_i)
                    end
                else
                    emitSlice(c_start, last_i)
                end
            end

            for _, cl in ipairs(para_clauses) do
                out[#out + 1] = cl
            end
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- 页面句子扫描 & 渲染（流式 EPUB 精确 XPointer 自然断句 + 版式 PDF 自然断句）
-- ---------------------------------------------------------------------------
local function buildRollingSentencesByXPointerWalk(ui)
    local doc = ui.document
    if type(doc.getTextFromPositions) ~= "function"
            or type(doc.getNextVisibleChar) ~= "function"
            or type(doc.getTextFromXPointers) ~= "function" then
        return nil
    end

    local sw = ui.screen_w or Theme.screenWidth()
    local sh = ui.screen_h or Theme.screenHeight()
    local y_top = 4
    if type(doc.getHeaderHeight) == "function" then
        local ok_hh, hh = pcall(doc.getHeaderHeight, doc)
        if ok_hh and tonumber(hh) and tonumber(hh) > 0 and tonumber(hh) < sh * 0.15 then
            y_top = math.max(4, math.floor(tonumber(hh) + 2))
        end
    end
    local y_bot = math.max(y_top + 20, sh - 4)
    local footer = ui.view and ui.view.footer
    if footer and footer.dimen and tonumber(footer.dimen.h)
            and footer.dimen.h > 0 and footer.dimen.h < sh * 0.15 then
        local fh_ok = (footer.settings and footer.settings.disabled) and 0 or tonumber(footer.dimen.h)
        if fh_ok > 0 then
            y_bot = math.max(y_top + 20, sh - math.floor(fh_ok) - 2)
        end
    end

    local ok_rng, page_range = pcall(doc.getTextFromPositions, doc,
        { x = 4, y = y_top }, { x = math.max(8, sw - 4), y = y_bot }, true)
    if not ok_rng or type(page_range) ~= "table"
            or type(page_range.text) ~= "string"
            or not page_range.pos0 or not page_range.pos1 then
        ok_rng, page_range = pcall(doc.getTextFromPositions, doc,
            { x = 4, y = 4 }, { x = math.max(8, sw - 4), y = math.max(8, sh - 4) }, true)
    end
    if not ok_rng or type(page_range) ~= "table"
            or type(page_range.text) ~= "string"
            or cleanText(page_range.text) == ""
            or not page_range.pos0 or not page_range.pos1 then
        return nil
    end

    local clauses = M.splitTextIntoNaturalClauses(page_range.text)
    if #clauses == 0 then
        return nil
    end

    local list = {}
    local cur_pos0 = page_range.pos0
    local page_end = page_range.pos1
    local can_cmp = type(doc.compareXPointers) == "function"

    for idx, clause_txt in ipairs(clauses) do
        -- 跳过分句前导空白/段落换行，使高亮框精准贴合该句首字
        for _ = 1, 14 do
            if can_cmp then
                local ok_c, cmp = pcall(doc.compareXPointers, doc, cur_pos0, page_end)
                if ok_c and type(cmp) == "number" and cmp <= 0 then
                    break
                end
            end
            local ok_n, nx = pcall(doc.getNextVisibleChar, doc, cur_pos0)
            if not ok_n or not nx or nx == cur_pos0 then
                break
            end
            local ok_t, ch = pcall(doc.getTextFromXPointers, doc, cur_pos0, nx)
            if not ok_t or type(ch) ~= "string" or countNonWhitespaceRunes(ch) > 0 then
                break
            end
            cur_pos0 = nx
        end

        if can_cmp then
            local ok_c, cmp = pcall(doc.compareXPointers, doc, cur_pos0, page_end)
            if ok_c and type(cmp) == "number" and cmp <= 0 then
                break
            end
        end

        local target_runes = countNonWhitespaceRunes(clause_txt)
        if target_runes > 0 then
            local xp = cur_pos0
            for _ = 1, target_runes do
                local ok_n, nx = pcall(doc.getNextVisibleChar, doc, xp)
                if not ok_n or not nx or nx == xp then
                    break
                end
                xp = nx
                if idx == #clauses and can_cmp then
                    local ok_c, cmp = pcall(doc.compareXPointers, doc, xp, page_end)
                    if ok_c and type(cmp) == "number" and cmp <= 0 then
                        xp = page_end
                        break
                    end
                end
            end

            -- 校准边界：处理句内英文空格或特殊排版字符，使可见非空白字符数与目标分句严格对齐
            local ok_g, got = pcall(doc.getTextFromXPointers, doc, cur_pos0, xp)
            local got_txt = (ok_g and type(got) == "string") and got or ""
            local got_runes = countNonWhitespaceRunes(got_txt)

            if got_runes < target_runes then
                for _ = 1, 20 do
                    if can_cmp then
                        local ok_c, cmp = pcall(doc.compareXPointers, doc, xp, page_end)
                        if ok_c and type(cmp) == "number" and cmp <= 0 then
                            break
                        end
                    end
                    local ok_n, nx = pcall(doc.getNextVisibleChar, doc, xp)
                    if not ok_n or not nx or nx == xp then
                        break
                    end
                    xp = nx
                    local ok_g2, got2 = pcall(doc.getTextFromXPointers, doc, cur_pos0, xp)
                    if ok_g2 and type(got2) == "string" then
                        got_txt = got2
                        got_runes = countNonWhitespaceRunes(got_txt)
                        if got_runes >= target_runes then
                            break
                        end
                    end
                end
            elseif got_runes > target_runes and type(doc.getPrevVisibleChar) == "function" then
                for _ = 1, 12 do
                    local ok_p, px = pcall(doc.getPrevVisibleChar, doc, xp)
                    if not ok_p or not px or px == xp then
                        break
                    end
                    if can_cmp then
                        local ok_c, cmp = pcall(doc.compareXPointers, doc, cur_pos0, px)
                        if not ok_c or cmp ~= 1 then
                            break
                        end
                    end
                    local ok_g2, got2 = pcall(doc.getTextFromXPointers, doc, cur_pos0, px)
                    if not ok_g2 or type(got2) ~= "string" then
                        break
                    end
                    local r2 = countNonWhitespaceRunes(got2)
                    if r2 < target_runes then
                        break
                    end
                    xp = px
                    got_txt = got2
                    if r2 == target_runes then
                        break
                    end
                end
            end

            local final_txt = cleanText(got_txt ~= "" and got_txt or clause_txt)
            if final_txt ~= "" and xp ~= cur_pos0 then
                list[#list + 1] = {
                    text = final_txt,
                    pos0 = cur_pos0,
                    pos1 = xp,
                }
                cur_pos0 = xp
            else
                break
            end
        end
    end

    if type(doc.clearSelection) == "function" then
        pcall(doc.clearSelection, doc)
    end
    return #list > 0 and list or nil
end

local function buildRollingSentences(ui)
    local walked = buildRollingSentencesByXPointerWalk(ui)
    if walked and #walked > 0 then
        return walked
    end

    -- 兼容回退路径（无 getNextVisibleChar 的精简测试桩或特殊流式引擎）：
    -- 使用 28 行 × 4 列全覆盖扫描，绝不跳过同一行后半段的短句
    local doc = ui.document
    local sw = ui.screen_w or Theme.screenWidth()
    local sh = ui.screen_h or Theme.screenHeight()
    local seen = {}
    local list = {}
    local cols = { 0.14, 0.38, 0.62, 0.84 }
    local rows = 28
    local last_seg_p0, last_seg_p1 = nil, nil
    for r = 1, rows do
        local y = math.floor(sh * (0.05 + (r - 1) * (0.88 / math.max(1, rows - 1))))
        for _, cx in ipairs(cols) do
            local x = math.floor(sw * cx)
            local word
            if type(doc.getWordFromPosition) == "function" then
                local ok, w = pcall(doc.getWordFromPosition, doc, { x = x, y = y }, true)
                if ok then word = w end
            end
            if (not word or not word.pos0) and type(doc.getNearestWordFromPosition) == "function" then
                local ok, w = pcall(doc.getNearestWordFromPosition, doc, { x = x, y = y }, 0)
                if ok then word = w end
            end
            local p0 = word and (word.pos0 or word.pos)
            local p1 = word and (word.pos1 or word.pos or p0)
            if p0 then
                local seg = nil
                if type(doc.extendXPointersToSentenceSegment) == "function" then
                    local ok_ext, ext = pcall(doc.extendXPointersToSentenceSegment, doc, p0, p1)
                    if ok_ext and type(ext) == "table" and ext.pos0 and ext.pos1 and cleanText(ext.text) ~= "" then
                        seg = { text = ext.text, pos0 = ext.pos0, pos1 = ext.pos1 }
                    end
                end
                if not seg then
                    local txt = cleanText(word.word or word.text or "")
                    if txt ~= "" then
                        seg = { text = txt, pos0 = p0, pos1 = p1 }
                    end
                end
                if seg and not (seg.pos0 == last_seg_p0 and seg.pos1 == last_seg_p1) then
                    last_seg_p0, last_seg_p1 = seg.pos0, seg.pos1
                    local key = tostring(seg.pos0) .. "|" .. tostring(seg.pos1)
                    if not seen[key] then
                        seen[key] = true
                        list[#list + 1] = seg
                    end
                end
            end
        end
    end

    if #list > 1 and type(doc.compareXPointers) == "function" then
        table.sort(list, function(a, b)
            local ok, cmp = pcall(doc.compareXPointers, doc, a.pos0, b.pos0)
            if ok and type(cmp) == "number" then
                return cmp > 0
            end
            return false
        end)
        local dedup = { list[1] }
        for i = 2, #list do
            local prev = dedup[#dedup]
            local cur = list[i]
            if cleanText(cur.text) ~= cleanText(prev.text) then
                dedup[#dedup + 1] = cur
            end
        end
        list = dedup
    end
    return list
end

local function buildPagingSentences(ui)
    local doc = ui.document
    local ok_p, page = pcall(ui.getCurrentPage, ui)
    if not ok_p or not page or type(doc.getTextBoxes) ~= "function" then
        return {}, {}
    end
    local ok_b, boxes = pcall(doc.getTextBoxes, doc, page)
    if not ok_b or type(boxes) ~= "table" then
        return {}, {}
    end

    local flat_words = {}
    for _, line in ipairs(boxes) do
        if type(line) == "table" then
            for _, w in ipairs(line) do
                if type(w) == "table" and cleanText(w.word) ~= "" and w.x0 and w.y0 and w.x1 and w.y1 then
                    flat_words[#flat_words + 1] = {
                        word = w.word,
                        page = page,
                        rect = Geom:new{ x = w.x0, y = w.y0, w = w.x1 - w.x0, h = w.y1 - w.y0 },
                        pos0 = { x = w.x0, y = w.y0, page = page },
                        pos1 = { x = w.x1, y = w.y1, page = page },
                    }
                end
            end
        end
    end
    if #flat_words == 0 then
        return {}, {}
    end

    local sentences = {}
    local cur_words, cur_boxes = {}, {}
    local cur_runes = 0
    local bracket_depth = 0
    local start_wi = 1

    local function joinWordsSmart(words)
        local buf = {}
        for i, w in ipairs(words) do
            if i > 1 then
                local prev = words[i - 1]
                -- 中文字符间不强插多余空格，英文/数字单词间保留空格
                local prev_ascii = prev:byte(#prev) and prev:byte(#prev) < 0x80
                local cur_ascii = w:byte(1) and w:byte(1) < 0x80
                if prev_ascii and cur_ascii then
                    buf[#buf + 1] = " "
                end
            end
            buf[#buf + 1] = w
        end
        return table.concat(buf)
    end

    local function flush(end_wi)
        if #cur_words == 0 then return end
        sentences[#sentences + 1] = {
            text = joinWordsSmart(cur_words),
            page = page,
            pos0 = flat_words[start_wi].pos0,
            pos1 = flat_words[end_wi].pos1,
            pboxes = cur_boxes,
            sboxes = cur_boxes,
            start_wi = start_wi,
            end_wi = end_wi,
        }
        cur_words, cur_boxes = {}, {}
        cur_runes = 0
        start_wi = end_wi + 1
    end

    for idx, fw in ipairs(flat_words) do
        local w = fw.word
        cur_words[#cur_words + 1] = w
        cur_boxes[#cur_boxes + 1] = fw.rect
        local wrunes = utf8ToRunes(w)
        for _, r in ipairs(wrunes) do
            if not isWhitespaceRune(r) then
                cur_runes = cur_runes + 1
            end
            if OPEN_BRACKETS[r] then
                bracket_depth = bracket_depth + 1
            elseif CLOSE_BRACKETS[r] and bracket_depth > 0 then
                bracket_depth = bracket_depth - 1
            end
        end

        local ends_primary = w:match("[。！？；…!?;][”’）)】》\"']*$") ~= nil
            or (w:match("%.[”’)\"']*$") ~= nil and not w:match("^%d+%.$") and not w:match("^[A-Z]%.$"))
        local ends_clause = w:match("[，,：:—][”’\"']*$") ~= nil

        if bracket_depth == 0 and ends_primary and cur_runes >= 2 then
            flush(idx)
        elseif bracket_depth == 0 and ends_clause and cur_runes >= 14 and idx < #flat_words then
            flush(idx)
        elseif bracket_depth == 0 and cur_runes >= 56 then
            flush(idx)
        end
    end
    flush(#flat_words)
    return sentences, flat_words
end

local function attachCursorViewOverlay(ui, screen_boxes)
    if not ui or not ui.view or type(ui.view.view_modules) ~= "table" then
        return
    end
    if type(screen_boxes) ~= "table" or #screen_boxes == 0 then
        ui.view.view_modules.kremote_cursor = nil
        return
    end
    local bar_w = math.max(3, Theme.dp(3))
    local line_h = math.max(2, Theme.dp(2))
    local ink = (Blitbuffer and Blitbuffer.COLOR_BLACK) or Theme.color.ink
    ui.view.view_modules.kremote_cursor = {
        paintTo = function(_, bb, ox, oy)
            if not bb or type(bb.paintRect) ~= "function" then
                return
            end
            ox = ox or 0
            oy = oy or 0
            for i = 1, #screen_boxes do
                local b = screen_boxes[i]
                if b and b.x and b.y and b.w and b.h and b.w > 0 and b.h > 0 then
                    local bx = math.max(0, math.floor(ox + b.x))
                    local by = math.max(0, math.floor(oy + b.y))
                    local bw = math.floor(b.w)
                    local bh = math.floor(b.h)
                    if i == 1 then
                        bb:paintRect(math.max(0, bx - bar_w - 2), by, bar_w, bh, ink)
                    end
                    bb:paintRect(bx, by + bh - 1, bw, line_h, ink)
                end
            end
        end,
    }
end

local function paintSelectionOnPage(ui, sel)
    if not ui or not sel then
        return
    end
    clearRenderedSelection(ui)
    if ui.rolling then
        local sboxes = sel.sboxes
        if not sboxes and sel.pos0 and sel.pos1 and type(ui.document.getScreenBoxesFromPositions) == "function" then
            local ok_sb, sb = pcall(ui.document.getScreenBoxesFromPositions, ui.document, sel.pos0, sel.pos1, true)
            if ok_sb then sboxes = sb end
        end
        if not sel.skip_native_draw and sel.pos0 and sel.pos1 and sel.pos0 ~= sel.pos1
                and type(ui.document.getTextFromXPointers) == "function" then
            pcall(ui.document.getTextFromXPointers, ui.document, sel.pos0, sel.pos1, true)
        elseif sel.pos0 and sel.pos0 == sel.pos1 and type(ui.document.highlightXPointer) == "function" then
            pcall(ui.document.highlightXPointer, ui.document, sel.pos0)
        end
        attachCursorViewOverlay(ui, sboxes)
        if ui.highlight then
            ui.highlight.selected_text = {
                text = sel.text,
                pos0 = sel.pos0,
                pos1 = sel.pos1,
                sboxes = sboxes,
            }
        end
    else
        local page = sel.page or (sel.pos0 and sel.pos0.page)
        local pboxes = sel.pboxes or sel.sboxes or {}
        if page and ui.view and ui.view.highlight then
            ui.view.highlight.temp[page] = pboxes
        end
        if page and ui.view and type(ui.view.pageToScreenTransform) == "function" then
            local scr_boxes = {}
            for _, pb in ipairs(pboxes) do
                local ok_tr, r = pcall(ui.view.pageToScreenTransform, ui.view, page, pb)
                if ok_tr and r then scr_boxes[#scr_boxes + 1] = r end
            end
            attachCursorViewOverlay(ui, scr_boxes)
        end
        if ui.highlight then
            ui.highlight.selected_text = {
                text = sel.text,
                pos0 = sel.pos0,
                pos1 = sel.pos1,
                pboxes = sel.pboxes,
                sboxes = sel.sboxes or sel.pboxes,
            }
        end
    end
    UIManager:setDirty(ui.dialog or ui, "ui")
end

local function announceCursorSelection()
    local ui = getReaderUI()
    local sel = currentCursorSelection()
    if not ui or not sel then
        return
    end
    paintSelectionOnPage(ui, sel)
    if state.mode == "fine_cursor" then
        local side_lbl = state.fine_side == "start" and "调起点" or "调终点"
        showToast(string.format("精调(%s · ↑↓切换): “%s” · OK确认", side_lbl, utf8Preview(sel.text, 18)), 10, "⌖")
    else
        local span_lbl = state.end_idx > state.anchor_idx
            and string.format("%d-%d/%d句", state.anchor_idx, state.end_idx, #state.sentences)
            or string.format("%d/%d句", state.anchor_idx, #state.sentences)
        showToast(string.format("选词[%s]: “%s” · 语音=问AI / OK=菜单", span_lbl, utf8Preview(sel.text, 18)), 10, "⌖")
    end
end

function M.enterCursor(select_last)
    local ui = getReaderUI()
    if not ui then
        showToast("请先打开一本书籍再使用光标选词", 2.5, "○")
        return false
    end
    local sentences, pdf_words
    if ui.rolling then
        sentences = buildRollingSentences(ui)
        pdf_words = {}
    else
        sentences, pdf_words = buildPagingSentences(ui)
    end
    if #sentences == 0 then
        showToast("当前页未检测到可选文字（扫描版 PDF 需先开启 OCR）", 2.8, "○")
        return false
    end
    state.mode = "cursor"
    state.await_voice_note = false
    state.sentences = sentences
    state.pdf_words = pdf_words or {}
    state.anchor_idx = select_last and #sentences or 1
    state.end_idx = state.anchor_idx
    state.fine_sel = nil
    announceCursorSelection()
    return true
end

function M.toggleCursor()
    if state.mode == "cursor" or state.mode == "fine_cursor" then
        M.exit(false)
        return true
    end
    return M.enterCursor(false)
end

local function turnPageAndReenterCursor(delta)
    local ui = getReaderUI()
    if not ui then
        return false
    end
    clearRenderedSelection(ui)
    ui:handleEvent(Event:new("GotoViewRel", delta))
    UIManager:nextTick(function()
        M.enterCursor(delta < 0)
    end)
    return true
end

local function enterFineCursorMode()
    local ui = getReaderUI()
    local sel = currentCursorSelection()
    if not ui or not sel then
        return false
    end
    state.mode = "fine_cursor"
    state.fine_side = "end"
    state.fine_sel = {
        text = sel.text,
        pos0 = sel.pos0,
        pos1 = sel.pos1,
        page = sel.page,
        pboxes = sel.pboxes,
        sboxes = sel.sboxes,
        start_wi = sel.start_wi or 1,
        end_wi = sel.end_wi or math.max(1, #state.pdf_words),
    }
    announceCursorSelection()
    return true
end

local function adjustFineBoundary(dir)
    local ui = getReaderUI()
    local fs = state.fine_sel
    if not ui or not fs then
        return false
    end
    if ui.rolling then
        local doc = ui.document
        if state.fine_side == "start" then
            local fn = dir < 0 and (doc.getPrevVisibleWordStart or doc.getPrevVisibleChar)
                or (doc.getNextVisibleWordStart or doc.getNextVisibleChar)
            if type(fn) ~= "function" then return false end
            local ok, next_p0 = pcall(fn, doc, fs.pos0)
            if not ok or not next_p0 then return false end
            if type(doc.compareXPointers) == "function" then
                local ok_c, cmp = pcall(doc.compareXPointers, doc, next_p0, fs.pos1)
                if not ok_c or not cmp or cmp <= 0 then return true end
            end
            fs.pos0 = next_p0
        else
            local fn = dir > 0 and (doc.getNextVisibleWordEnd or doc.getNextVisibleChar)
                or (doc.getPrevVisibleWordEnd or doc.getPrevVisibleChar)
            if type(fn) ~= "function" then return false end
            local ok, next_p1 = pcall(fn, doc, fs.pos1)
            if not ok or not next_p1 then return false end
            if type(doc.compareXPointers) == "function" then
                local ok_c, cmp = pcall(doc.compareXPointers, doc, fs.pos0, next_p1)
                if not ok_c or not cmp or cmp <= 0 then return true end
            end
            fs.pos1 = next_p1
        end
        local ok_t, txt = pcall(doc.getTextFromXPointers, doc, fs.pos0, fs.pos1)
        if ok_t and type(txt) == "string" and cleanText(txt) ~= "" then
            fs.text = txt
        end
        fs.sboxes = nil
    elseif #state.pdf_words > 0 then
        if state.fine_side == "start" then
            fs.start_wi = math.max(1, math.min(fs.end_wi, (fs.start_wi or 1) + dir))
        else
            fs.end_wi = math.max(fs.start_wi, math.min(#state.pdf_words, (fs.end_wi or 1) + dir))
        end
        local words, boxes = {}, {}
        for i = fs.start_wi, fs.end_wi do
            words[#words + 1] = state.pdf_words[i].word
            boxes[#boxes + 1] = state.pdf_words[i].rect
        end
        fs.text = table.concat(words, " ")
        fs.pos0 = state.pdf_words[fs.start_wi].pos0
        fs.pos1 = state.pdf_words[fs.end_wi].pos1
        fs.pboxes = boxes
        fs.sboxes = boxes
    end
    announceCursorSelection()
    return true
end

function M.openCursorActionMenu()
    local ui = getReaderUI()
    local sel = currentCursorSelection()
    if not ui or not sel then
        return false
    end
    local ctx_snap = M.getReadingContext()
    ChoiceDialog.show{
        title = "已选文字操作",
        subtitle = "“" .. utf8Preview(sel.text, 44) .. "”",
        cancel_text = "返回继续选词",
        options = {
            {
                text = "AI 深度解读这段话",
                active = true,
                callback = function()
                    M.exit(true)
                    if state.ai_ask_handler then
                        state.ai_ask_handler("请结合全书语境，解读这段话的核心含义、背景与值得思考之处。", ctx_snap)
                    end
                end,
            },
            {
                text = "AI 信达雅翻译这段话",
                callback = function()
                    M.exit(true)
                    if state.ai_ask_handler then
                        state.ai_ask_handler("请将这段话准确流畅地翻译为简体中文（若原文已是中文则译为地道英文），并解释关键词汇或典故。", ctx_snap)
                    end
                end,
            },
            {
                text = "按语音键自由向 AI 提问",
                callback = function()
                    showToast("请直接按遥控器语音键说出你的问题", 6, "●")
                end,
            },
            {
                text = "直接划线保存",
                callback = function()
                    local idx, err = M.saveSelectionAsHighlight(sel)
                    M.exit(true)
                    if idx then
                        showToast("已保存划线", 2, "✓")
                    else
                        showToast(err or "划线失败", 2.5, "×")
                    end
                end,
            },
            {
                text = "划线并语音记想法（按语音键说话）",
                callback = function()
                    state.await_voice_note = true
                    showToast("请按遥控器语音键说出批注想法（返回取消）", 12, "●")
                end,
            },
            {
                text = "精细调整选区首尾（逐词/逐字）",
                callback = function()
                    enterFineCursorMode()
                end,
            },
            {
                text = "查词典 / 书内搜索",
                callback = function()
                    local text = cleanText(sel.text)
                    M.exit(true)
                    if ui.dictionary and type(ui.dictionary.onLookupWord) == "function" and #text <= 48 then
                        ui.dictionary:onLookupWord(text, true)
                    elseif ui.search and type(ui.search.onShowSearchDialog) == "function" then
                        ui.search:onShowSearchDialog(text)
                    else
                        UIManager:sendEvent(Event:new("ShowSearchDialog", text))
                    end
                end,
            },
        },
    }
    return true
end

-- ---------------------------------------------------------------------------
-- 本页已有划线 & 想法（同时支持 KOReader 本地批注 + 微信读书 Weink 划线与书友想法）
-- ---------------------------------------------------------------------------
local function currentPageSignature(ui)
    if not ui or not ui.document then
        return ""
    end
    local f = tostring(ui.document.file or "")
    local p = ""
    if type(ui.getCurrentPage) == "function" then
        local ok_p, cp = pcall(ui.getCurrentPage, ui)
        if ok_p then p = tostring(cp or "") end
    elseif type(ui.document.getCurrentPos) == "function" then
        local ok_pos, pos = pcall(ui.document.getCurrentPos, ui.document)
        if ok_pos then p = tostring(pos or "") end
    end
    return f .. "#" .. p
end

local function resolveWeinkRecordItems(weink_plugin, record)
    if type(record) ~= "table" then
        return nil
    end
    local items = record.items
    if (type(items) ~= "table" or #items == 0) and weink_plugin then
        local ctx = weink_plugin._annotation_context
        if ctx and ctx.store and type(ctx.store.get) == "function" then
            local key = tostring(record.chapter_uid or "") .. ":" .. tostring(record.range or "")
            local ok_s, res = pcall(ctx.store.get, ctx.store, ctx.book_id, "thought", key)
            if ok_s and type(res) == "table" then
                items = res
            end
        end
    end
    return type(items) == "table" and items or nil
end

local function collectWeinkPageHighlights(ui, list)
    local weink_plugin = findWeinkPlugin(ui)
    local overlay = (ui.view and ui.view.view_modules and ui.view.view_modules.weink_xpointer_overlay)
        or (weink_plugin and weink_plugin._xpointer_overlay)

    local added_weink = 0

    -- 路径 1：Weink XPointer Overlay（本地书籍绑定微信读书 + 新版统一划线渲染层）
    if overlay and overlay.enabled ~= false then
        local vis = overlay.visible
        if (type(vis) ~= "table" or #vis == 0) and type(overlay._computeVisible) == "function" then
            local ok_v, computed = pcall(overlay._computeVisible, overlay)
            if ok_v and type(computed) == "table" then
                vis = computed
            end
        end
        if type(vis) == "table" and #vis > 0 then
            local by_rec = {}
            local rec_order = {}
            for _, box_entry in ipairs(vis) do
                local rec = type(box_entry) == "table" and box_entry.record or nil
                local rect = type(box_entry) == "table" and box_entry.rect or nil
                if type(rec) == "table" and type(rect) == "table" then
                    local grp = by_rec[rec]
                    if not grp then
                        grp = { record = rec, sboxes = {} }
                        by_rec[rec] = grp
                        rec_order[#rec_order + 1] = grp
                    end
                    grp.sboxes[#grp.sboxes + 1] = rect
                end
            end

            for _, grp in ipairs(rec_order) do
                local rec = grp.record
                local sboxes = grp.sboxes
                local is_dict = (rec.kind == "dictionary")
                local items, combined_note, first_prev, thought_cnt = nil, "", "", 0
                if not is_dict then
                    items = resolveWeinkRecordItems(weink_plugin, rec)
                    combined_note, first_prev, thought_cnt = summarizeWeinkThoughts(items)
                end

                local quote = cleanText(rec.text or "")
                if quote == "" and rec.pos0 and rec.pos1 and ui.document
                        and type(ui.document.getTextFromXPointers) == "function" then
                    local ok_q, q_txt = pcall(ui.document.getTextFromXPointers, ui.document, rec.pos0, rec.pos1)
                    if ok_q and type(q_txt) == "string" then
                        quote = cleanText(q_txt)
                    end
                end
                if quote == "" and items and type(items[1]) == "table" then
                    quote = cleanText(items[1].abstract or "")
                end

                local first_box = sboxes[1]
                list[#list + 1] = {
                    source = "weink_overlay",
                    is_weink_dict = is_dict,
                    weink_plugin = weink_plugin,
                    weink_record = rec,
                    weink_items = items,
                    thought_count = thought_cnt,
                    thought_preview = first_prev,
                    item = {
                        text = quote,
                        note = combined_note,
                        pos0 = rec.pos0,
                        pos1 = rec.pos1,
                        sboxes = sboxes,
                    },
                    y = (first_box and first_box.y) or 0,
                    x = (first_box and first_box.x) or 0,
                }
                added_weink = added_weink + 1
            end
        end
    end

    -- 路径 2：内嵌 HTML #wrthought-... 锚点链接的微信读书缓存 EPUB
    if added_weink == 0 and ui.rolling and weink_plugin and weink_plugin._current_weink_book_id
            and ui.document and type(ui.document.getPageLinks) == "function" then
        local cache_cfg = (weink_plugin.settings and type(weink_plugin.settings.get) == "function"
            and weink_plugin.settings:get("cache", {})) or {}
        if cache_cfg.show_annotations ~= false then
            local ok_l, links = pcall(ui.document.getPageLinks, ui.document, true)
            if (not ok_l or type(links) ~= "table" or #links == 0) then
                ok_l, links = pcall(ui.document.getPageLinks, ui.document, false)
            end
            if ok_l and type(links) == "table" and #links > 0 then
                local top_pos = (type(ui.document.getCurrentPos) == "function" and tonumber(ui.document:getCurrentPos())) or 0
                local font_h = (type(ui.document.getFontSize) == "function" and tonumber(ui.document:getFontSize())) or Theme.dp(22)
                local by_href = {}
                local href_order = {}

                for _, lnk in ipairs(links) do
                    local href
                    if type(weink_plugin._linkHref) == "function" then
                        local ok_h, h = pcall(weink_plugin._linkHref, weink_plugin, lnk)
                        if ok_h then href = h end
                    elseif type(lnk) == "table" then
                        local cand = tostring(lnk.section or lnk.href or lnk.uri or "")
                        href = cand:match("(#?wrthought%-[%w%._%-]+)") or cand:match("(#?thought_[%w%._%-]+)")
                    end

                    if type(href) == "string" and (href:find("wrthought%-") or href:find("thought_")) then
                        local grp = by_href[href]
                        if not grp then
                            grp = { href = href, link = lnk, sboxes = {} }
                            by_href[href] = grp
                            href_order[#href_order + 1] = grp
                        end
                        local sx = tonumber(lnk.start_x) or 40
                        local sy = (tonumber(lnk.start_y) or top_pos) - top_pos
                        if lnk.a_xpointer and type(ui.document.getScreenPositionFromXPointer) == "function" then
                            local ok_sp, py, px = pcall(ui.document.getScreenPositionFromXPointer, ui.document, lnk.a_xpointer)
                            if ok_sp and tonumber(py) then
                                sy = tonumber(py)
                                sx = tonumber(px) or sx
                            end
                        end
                        local ex = tonumber(lnk.end_x) or (sx + Theme.dp(100))
                        grp.sboxes[#grp.sboxes + 1] = {
                            x = sx,
                            y = math.max(0, sy),
                            w = math.max(Theme.dp(24), ex - sx),
                            h = font_h,
                        }
                    end
                end

                for _, grp in ipairs(href_order) do
                    local items
                    if type(weink_plugin._thought_page_cache) == "table" then
                        items = weink_plugin._thought_page_cache[grp.href]
                    end
                    if not items and type(weink_plugin._buildThoughtPagesFromHref) == "function" then
                        local ok_b, pages = pcall(weink_plugin._buildThoughtPagesFromHref, weink_plugin, grp.href)
                        if ok_b and type(pages) == "table" then
                            items = pages
                        end
                    end
                    local combined_note, first_prev, thought_cnt = summarizeWeinkThoughts(items)
                    local quote = (items and type(items[1]) == "table" and cleanText(items[1].abstract or "")) or ""
                    if quote == "" and grp.link.a_xpointer and type(ui.document.getTextFromXPointer) == "function" then
                        local ok_t, t = pcall(ui.document.getTextFromXPointer, ui.document, grp.link.a_xpointer)
                        if ok_t and type(t) == "string" then
                            quote = cleanText(t)
                        end
                    end
                    local first_box = grp.sboxes[1]
                    list[#list + 1] = {
                        source = "weink_link",
                        weink_plugin = weink_plugin,
                        weink_href = grp.href,
                        weink_link = grp.link,
                        weink_items = items,
                        thought_count = thought_cnt,
                        thought_preview = first_prev,
                        item = {
                            text = quote,
                            note = combined_note,
                            pos0 = grp.link.a_xpointer,
                            pos1 = grp.link.a_xpointer,
                            sboxes = grp.sboxes,
                        },
                        y = (first_box and first_box.y) or 0,
                        x = (first_box and first_box.x) or 0,
                    }
                end
            end
        end
    end
end

local function openWeinkThoughtPopup(entry)
    if type(entry) ~= "table" then
        return false
    end
    local plugin = entry.weink_plugin
    if entry.source == "weink_overlay" and entry.weink_record then
        local record = entry.weink_record
        if entry.is_weink_dict or record.kind == "dictionary" then
            local term = cleanText(record.text or (entry.item and entry.item.text) or "")
            if plugin and type(plugin.showDictLookup) == "function" and term ~= "" then
                local ok = pcall(plugin.showDictLookup, plugin, term, true, {
                    chapter_uid = record.chapter_uid,
                    match_start = record.match_start,
                    ci_shu_disabled = record.ci_shu_disabled,
                })
                if ok then
                    return true
                end
            end
            return false
        end
        local ok, opened = pcall(function()
            local ThoughtPopup = require("weink.ui.thought_popup")
            local ThoughtPopupConfig = require("weink.ui.thought_popup.popup_config")
            local items = resolveWeinkRecordItems(plugin, record) or entry.weink_items
            if type(items) ~= "table" or #items == 0 then
                items = {
                    {
                        abstract = record.text or (entry.item and entry.item.text) or "",
                        author = "微信读书",
                        content = "该划线暂无公开想法（可直接按遥控语音键向 AI 提问解读，或语音添加自己的想法）。",
                        likes_count = 0,
                    },
                }
            end
            local ctx = plugin and plugin._annotation_context
            local location = {
                plugin = plugin,
                book_id = record.book_id or (ctx and ctx.book_id) or (plugin and plugin._current_weink_book_id),
                chapter_uid = record.chapter_uid,
                range = record.range,
                abstract = record.text or (entry.item and entry.item.text) or "",
            }
            for _, it in ipairs(items) do
                if type(it) == "table" then
                    it.book_id = it.book_id or location.book_id
                    it.chapter_uid = it.chapter_uid or location.chapter_uid
                    it.range = it.range or location.range
                    if it.abstract == nil or it.abstract == "" then
                        it.abstract = location.abstract
                    end
                end
            end
            ThoughtPopup.show(ThoughtPopupConfig.build(plugin, items, {
                comment_ctx = location,
            }))
            return true
        end)
        if ok and opened then
            return true
        end
    elseif entry.source == "weink_link" and plugin and entry.weink_href then
        local ok, opened = pcall(function()
            local pages, info = nil, nil
            if type(plugin._buildThoughtPagesFromHref) == "function" then
                pages, info = plugin:_buildThoughtPagesFromHref(entry.weink_href)
            end
            if type(pages) == "table" and #pages > 0 and type(plugin._queueThoughtPopup) == "function" then
                return plugin:_queueThoughtPopup(pages, entry.weink_link, 0)
            elseif info and type(plugin._downloadMissingThought) == "function" then
                return plugin:_downloadMissingThought(info, entry.weink_href, entry.weink_link, 0)
            end
            return false
        end)
        if ok and opened then
            return true
        end
    end
    return false
end

local function collectPageHighlights(ui)
    if not ui then
        return {}
    end
    local list = {}

    -- 1. KOReader 原生本地划线与批注
    local annos = ui.annotation and ui.annotation.annotations
    if type(annos) == "table" and #annos > 0 then
        local found_by_idx = {}
        if ui.view and ui.view.highlight and type(ui.view.highlight.visible_boxes) == "table" then
            for _, box in ipairs(ui.view.highlight.visible_boxes) do
                local idx = box and box.index
                if idx and annos[idx] and not found_by_idx[idx] then
                    found_by_idx[idx] = true
                    local rect = box.rect
                    list[#list + 1] = {
                        source = "koreader",
                        index = idx,
                        item = annos[idx],
                        y = (rect and rect.y) or 0,
                        x = (rect and rect.x) or 0,
                    }
                end
            end
        end

        if #list == 0 then
            if ui.rolling and ui.document and type(ui.document.isXPointerInCurrentPage) == "function" then
                for idx, item in ipairs(annos) do
                    if item.drawer and item.pos0 then
                        local ok, in_page = pcall(ui.document.isXPointerInCurrentPage, ui.document, item.pos0)
                        if ok and in_page and not found_by_idx[idx] then
                            found_by_idx[idx] = true
                            list[#list + 1] = { source = "koreader", index = idx, item = item, y = idx, x = 0 }
                        end
                    end
                end
            elseif not ui.rolling and type(ui.getCurrentPage) == "function" then
                local ok_p, cur_p = pcall(ui.getCurrentPage, ui)
                if ok_p and cur_p then
                    for idx, item in ipairs(annos) do
                        if item.drawer and item.page == cur_p and not found_by_idx[idx] then
                            found_by_idx[idx] = true
                            list[#list + 1] = { source = "koreader", index = idx, item = item, y = idx, x = 0 }
                        end
                    end
                end
            end
        end
    end

    -- 2. 微信读书 (weink.koplugin) 本页划线与书友想法
    collectWeinkPageHighlights(ui, list)

    table.sort(list, function(a, b)
        if math.abs((a.y or 0) - (b.y or 0)) > 6 then
            return (a.y or 0) < (b.y or 0)
        end
        if math.abs((a.x or 0) - (b.x or 0)) > 4 then
            return (a.x or 0) < (b.x or 0)
        end
        local ad = a.is_weink_dict and 1 or 0
        local bd = b.is_weink_dict and 1 or 0
        if ad ~= bd then
            return ad < bd
        end
        return tostring((a.item and a.item.text) or "") < tostring((b.item and b.item.text) or "")
    end)
    return list
end

-- 导出全书所有划线与想法（含 KOReader 本地批注 + Weink 已同步划线），供 AI 工具箱整书复盘调用
function M.collectAllBookAnnotations(max_bytes)
    max_bytes = max_bytes or 9000
    local ui = getReaderUI()
    if not ui then
        return "", 0
    end
    local chunks = {}
    local count = 0
    local used = 0

    local function pushEntry(chapter, quote, note_label, note_body)
        count = count + 1
        local line = string.format("%d. ", count)
        if cleanText(chapter) ~= "" then
            line = line .. "[" .. cleanText(chapter) .. "] "
        end
        if cleanText(quote) ~= "" then
            line = line .. "“" .. cleanText(quote) .. "”"
        end
        if cleanText(note_body) ~= "" then
            line = line .. "\n   ▸ " .. note_label .. "：" .. cleanText(note_body)
        end
        if used + #line <= max_bytes then
            chunks[#chunks + 1] = line
            used = used + #line
        end
    end

    if ui.annotation and type(ui.annotation.annotations) == "table" then
        for _, item in ipairs(ui.annotation.annotations) do
            if type(item) == "table" and (cleanText(item.text or "") ~= "" or cleanText(item.note or "") ~= "") then
                pushEntry(item.chapter or "", item.text or "", "我的想法", item.note or "")
            end
        end
    end

    local weink_plugin = findWeinkPlugin(ui)
    local overlay = (ui.view and ui.view.view_modules and ui.view.view_modules.weink_xpointer_overlay)
        or (weink_plugin and weink_plugin._xpointer_overlay)
    local records = overlay and overlay.records
    if (type(records) ~= "table" or #records == 0) and weink_plugin
            and weink_plugin.external_annotations_db and ui.document and ui.document.file then
        local ok_db, stored = pcall(weink_plugin.external_annotations_db.getDocument,
            weink_plugin.external_annotations_db, ui.document.file)
        if ok_db and type(stored) == "table" and type(stored.records) == "table" then
            records = stored.records
        end
    end
    if type(records) == "table" then
        for _, rec in ipairs(records) do
            if type(rec) == "table" and rec.kind ~= "dictionary" and cleanText(rec.text or "") ~= "" then
                local _, first_prev, cnt = summarizeWeinkThoughts(resolveWeinkRecordItems(weink_plugin, rec))
                local tag = cnt > 0 and string.format("微信想法(%d条)", cnt) or "微信划线"
                pushEntry("", rec.text or "", tag, first_prev)
            end
        end
    end

    return table.concat(chunks, "\n\n"), count
end

local function announceFocusedHighlight()
    local ui = getReaderUI()
    local entry = state.highlights[state.hl_cursor]
    if not ui or not entry or not entry.item then
        return
    end
    local item = entry.item
    local is_weink = (entry.source == "weink_overlay" or entry.source == "weink_link")
    paintSelectionOnPage(ui, {
        text = item.text or "",
        pos0 = item.pos0,
        pos1 = item.pos1,
        sboxes = item.sboxes,
        skip_native_draw = is_weink,
        page = type(item.page) == "number" and item.page or nil,
        pboxes = item.pboxes,
    })
    local total = #state.highlights
    if is_weink and entry.is_weink_dict then
        showToast(string.format("AI百科 %d/%d: “%s” · OK查百科 / 语音问AI",
            state.hl_cursor, total, utf8Preview(item.text or "", 20)), 10, "◈")
    elseif is_weink then
        local cnt = tonumber(entry.thought_count) or 0
        if cnt > 0 and cleanText(entry.thought_preview) ~= "" then
            showToast(string.format("微信 %d/%d (%d条): %s · OK看想法 / 语音评论",
                state.hl_cursor, total, cnt, utf8Preview(entry.thought_preview, 18)), 10, "★")
        else
            showToast(string.format("微信 %d/%d: “%s” · OK看想法 / 语音评论",
                state.hl_cursor, total, utf8Preview(item.text or "", 18)), 10, "★")
        end
    elseif type(item.note) == "string" and cleanText(item.note) ~= "" then
        showToast(string.format("划线 %d/%d · 想法: %s", state.hl_cursor, total, utf8Preview(item.note, 24)), 10, "★")
    else
        showToast(string.format("划线 %d/%d: “%s” · OK查看/语音问AI", state.hl_cursor, total, utf8Preview(item.text or "", 20)), 10, "★")
    end
end

function M.stepHighlight(delta)
    -- 若当前正打开微信读书想法弹窗，按静音键自动关掉弹窗并无缝切到下一条划线！
    local closed_weink_popup = M.closeTopWeinkThoughtPopup()

    local ui = getReaderUI()
    if not ui then
        showToast("请先打开一本书籍再浏览划线与想法", 2.5, "○")
        return false
    end
    local list = collectPageHighlights(ui)
    if #list == 0 then
        if state.mode == "highlight" then
            M.exit(true)
        end
        showToast("本页暂无划线、想法或 AI 百科（按输入源/星号键可开启光标选词）", 2.6, "○")
        return false
    end
    local sig = currentPageSignature(ui)
    if state.mode ~= "highlight" then
        state.mode = "highlight"
        state.await_voice_note = false
        state.highlights = list
        if (closed_weink_popup or state.last_hl_opened_popup) and state.last_hl_page_sig == sig and state.last_hl_cursor >= 1 then
            local next_i = state.last_hl_cursor + delta
            if next_i > #list then next_i = 1 elseif next_i < 1 then next_i = #list end
            state.hl_cursor = next_i
        else
            state.hl_cursor = delta < 0 and #list or 1
        end
        state.last_hl_opened_popup = false
    else
        state.highlights = list
        local next_i = state.hl_cursor + delta
        if next_i > #list then
            next_i = 1
        elseif next_i < 1 then
            next_i = #list
        end
        state.hl_cursor = next_i
    end
    state.last_hl_page_sig = sig
    state.last_hl_cursor = state.hl_cursor
    announceFocusedHighlight()
    return true
end

function M.inspectFocusedHighlight()
    local ui = getReaderUI()
    if not ui then
        return false
    end
    if state.mode ~= "highlight" or #state.highlights == 0 then
        if not M.stepHighlight(1) then
            return false
        end
    end
    local entry = state.highlights[state.hl_cursor]
    if not entry or not entry.item then
        return false
    end
    local item = entry.item
    local idx = entry.index
    local ctx_snap = M.getReadingContext()
    local has_note = type(item.note) == "string" and cleanText(item.note) ~= ""
    local is_weink = (entry.source == "weink_overlay" or entry.source == "weink_link")

    if is_weink then
        -- 微信读书划线极简交互：按 OK 一步直达原生想法弹窗，不弹多余菜单！
        state.last_hl_page_sig = currentPageSignature(ui)
        state.last_hl_cursor = state.hl_cursor
        state.last_hl_opened_popup = true
        M.exit(true)
        if not openWeinkThoughtPopup(entry) then
            local body = (entry.is_weink_dict and "【微信读书 AI 百科词汇】\n" or "【微信读书划线原文】\n")
                .. tostring(item.text or "")
            if has_note then
                body = body .. "\n\n【书友想法】\n" .. tostring(item.note)
            end
            UIManager:show(TextViewer:new{
                title = entry.is_weink_dict and "微信读书 AI 百科" or "微信读书划线与想法",
                text = body,
            })
        end
        return true
    end

    ChoiceDialog.show{
        title = string.format("本页划线与想法 (%d/%d)", state.hl_cursor, #state.highlights),
        subtitle = has_note and ("想法: " .. utf8Preview(item.note, 44)) or ("“" .. utf8Preview(item.text or "", 44) .. "”"),
        cancel_text = "返回继续切换",
        options = {
            {
                text = has_note and "全文查看划线与想法" or "全文查看划线原文",
                active = true,
                callback = function()
                    local body = "【原文划线】\n" .. tostring(item.text or "")
                    if has_note then
                        body = body .. "\n\n【我的想法 / 批注】\n" .. tostring(item.note)
                    end
                    UIManager:show(TextViewer:new{
                        title = "划线与想法详情",
                        text = body,
                    })
                end,
            },
            {
                text = "AI 深度解读这条划线" .. (has_note and "与想法" or ""),
                callback = function()
                    M.exit(true)
                    if state.ai_ask_handler then
                        local q = has_note
                            and ("请结合我在这段话留下的想法「" .. item.note .. "」，深入点评并拓展这段原文。")
                            or "请结合全书语境，解读这条划线的核心含义与启发。"
                        state.ai_ask_handler(q, ctx_snap)
                    end
                end,
            },
            {
                text = "语音追加想法（按语音键说话）",
                callback = function()
                    state.await_voice_note = true
                    showToast("请按遥控器语音键说出要追加的想法（返回取消）", 12, "●")
                end,
            },
            {
                text = "打开 KOReader 原生批注菜单",
                callback = function()
                    M.exit(true)
                    if ui.highlight and type(ui.highlight.showHighlightNoteOrDialog) == "function" then
                        ui.highlight:showHighlightNoteOrDialog(idx)
                    end
                end,
            },
            {
                text = "删除这条划线",
                callback = function()
                    M.exit(true)
                    if ui.highlight and type(ui.highlight.deleteHighlight) == "function" then
                        ui.highlight:deleteHighlight(idx)
                        showToast("已删除划线", 1.8, "○")
                    end
                end,
            },
        },
    }
    return true
end

-- ---------------------------------------------------------------------------
-- 微信读书划线语音评论（直接预填到 Weink 原生想法编辑器，遥控 OK 直接发送 / 语音追加 / 返回取消）
-- ---------------------------------------------------------------------------
local function resolveWeinkCommentTarget(ui, entry, popup)
    local plugin = (entry and entry.weink_plugin) or findWeinkPlugin(ui)
    local ctx = { plugin = plugin }
    if entry and entry.weink_record then
        local rec = entry.weink_record
        local actx = plugin and plugin._annotation_context
        ctx.book_id = rec.book_id or (actx and actx.book_id) or (plugin and plugin._current_weink_book_id)
        ctx.chapter_uid = rec.chapter_uid
        ctx.range = rec.range
        ctx.abstract = rec.text or (entry.item and entry.item.text) or ""
    elseif entry and entry.weink_href and plugin and type(plugin._parseThoughtHref) == "function" then
        local ok_p, info = pcall(plugin._parseThoughtHref, plugin, entry.weink_href)
        if ok_p and type(info) == "table" then
            ctx.book_id = info.book_id or plugin._current_weink_book_id
            ctx.chapter_uid = info.chapter_uid
            ctx.range = info.range
        end
        ctx.abstract = (entry.item and entry.item.text) or ""
    elseif popup then
        local ok_c, Comment = pcall(require, "weink.ui.thought_popup.comment")
        if ok_c and type(Comment) == "table" and type(Comment.resolve) == "function" then
            local ok_r, resolved = pcall(Comment.resolve, popup)
            if ok_r and type(resolved) == "table" then
                ctx.plugin = resolved.plugin or ctx.plugin
                ctx.book_id = resolved.book_id
                ctx.chapter_uid = resolved.chapter_uid
                ctx.range = resolved.range
                ctx.abstract = resolved.abstract
            end
        end
        if type(popup.items) == "table" and type(popup.items[1]) == "table" then
            local it = popup.items[1]
            ctx.book_id = ctx.book_id or it.book_id or it.bookId
            ctx.chapter_uid = ctx.chapter_uid or it.chapter_uid or it.chapterUid
            ctx.range = ctx.range or it.range
            ctx.abstract = ctx.abstract or it.abstract
        end
        if ctx.plugin and (not ctx.book_id or ctx.book_id == "") then
            ctx.book_id = ctx.plugin._current_weink_book_id
        end
    end
    return ctx
end

local function openWeinkVoiceComment(ctx, spoken_text)
    local plugin = ctx and ctx.plugin
    if not plugin then
        showToast("未检测到 Weink 微信读书插件，无法发表评论", 2.8, "×")
        return true
    end
    local client = plugin.client
    local can_upload = client
        and type(client.can_eink_download) == "function"
        and client:can_eink_download()
        and type(client.eink_add_review) == "function"
    if not can_upload then
        showToast("请先在 Weink 登录微信读书墨水屏账号后再评论", 3.0, "○")
        return true
    end
    if not ctx.book_id or not ctx.chapter_uid or not ctx.range then
        showToast("未能定位该划线章节信息，无法发表评论", 2.8, "×")
        return true
    end

    local ok_ed, NoteEditor = pcall(require, "weink.ui.note_editor")
    if not ok_ed or type(NoteEditor) ~= "table" or type(NoteEditor.show) ~= "function" then
        showToast("Weink 评论编辑器不可用", 2.5, "×")
        return true
    end

    local vid = type(client.eink_credentials) == "function" and client:eink_credentials() or nil
    local start_file = plugin.ui and plugin.ui.document and plugin.ui.document.file
    local start_gen = plugin._reader_session_gen
    local start_book = plugin._current_weink_book_id
    local start_binding = type(plugin._annotationBinding) == "function" and plugin:_annotationBinding() or nil
    local start_bound_id = start_binding and tostring(start_binding.book_id) or nil

    local function guardSameSession()
        local now_file = plugin.ui and plugin.ui.document and plugin.ui.document.file
        local linked = type(plugin._annotationBinding) == "function" and plugin:_annotationBinding() or nil
        local linked_id = linked and tostring(linked.book_id) or nil
        local cur_vid = plugin.client and type(plugin.client.eink_credentials) == "function"
            and plugin.client:eink_credentials() or nil
        assert(start_file ~= nil
            and tostring(ctx.book_id) == tostring(start_book or start_bound_id)
            and plugin.client == client
            and vid ~= nil and cur_vid == vid
            and start_file == now_file
            and start_gen == plugin._reader_session_gen
            and start_book == plugin._current_weink_book_id
            and start_bound_id == linked_id,
            "书籍或账号已切换，请重新打开评论。")
    end

    local submitting = false
    local function submitComment(content, complete, editor)
        if submitting then
            return "pending"
        end
        guardSameSession()
        submitting = true
        local started = plugin:runBackgroundAction("评论", "thought_add", {
            bookId = ctx.book_id,
            chapterUid = ctx.chapter_uid,
            type = 1,
            range = ctx.range,
            content = content,
            abstract = ctx.abstract or "",
            bookVersion = 0,
            isPrivate = 0,
            friendship = 0,
            htmlContent = "",
            title = "",
            notVisibleToFriends = 0,
        }, {
            owner = editor,
            valid = function() return pcall(guardSameSession) end,
            on_settled = function()
                submitting = false
                if complete then complete(false) end
            end,
            on_done = function(_val, err)
                submitting = false
                if complete then complete(not err) end
                if err then
                    showToast("发表微信读书想法失败，请稍后重试", 3.0, "×")
                else
                    showToast("已发表微信读书想法", 2.4, "✓")
                end
            end,
        })
        if not started then
            submitting = false
            return false
        end
        return "pending"
    end

    local ok_show, dlg = pcall(NoteEditor.show, {
        title = "发表微信读书想法",
        context = ctx.abstract,
        input = spoken_text,
        submit_text = "发送",
        on_submit = submitComment,
    })
    if not ok_show or not dlg then
        showToast("打开微信读书评论框失败", 2.5, "×")
        return true
    end

    -- 赋予遥控器免触屏操作：OK 直接发送、返回取消、再次按语音键自动追加文本
    dlg.onRemoteKey = function(self_dlg, btn, gesture)
        if btn == "back" then
            pcall(function()
                if type(self_dlg.onCloseKeyboard) == "function" then
                    self_dlg:onCloseKeyboard()
                end
                UIManager:close(self_dlg)
            end)
            return true
        elseif btn == "ok" and (not gesture or gesture == "click") then
            if submitting then
                return true
            end
            local txt = type(self_dlg.getInputText) == "function" and cleanText(self_dlg:getInputText()) or ""
            if txt == "" then
                showToast("评论内容为空，请按语音键说话", 2.0, "○")
                return true
            end
            local closed_done = false
            local function complete(success)
                if success and not closed_done and not self_dlg.closed then
                    closed_done = true
                    pcall(function()
                        if type(self_dlg.onCloseKeyboard) == "function" then
                            self_dlg:onCloseKeyboard()
                        end
                        UIManager:close(self_dlg)
                    end)
                end
            end
            local ok_s, res = pcall(submitComment, txt, complete, self_dlg)
            if not ok_s then
                submitting = false
                showToast(tostring(res):gsub("^.-:%d+:%s*", ""), 3.0, "×")
            elseif res ~= "pending" and res ~= false then
                complete(true)
            end
            return true
        end
        return false
    end

    showToast("语音已填入评论 · OK发送 / 语音追加 / 返回取消", 4.5, "✓")
    return true
end

-- ---------------------------------------------------------------------------
-- 语音输入在光标/划线/微信想法弹窗态下的优先消费
-- ---------------------------------------------------------------------------
function M.consumeVoiceTranscript(text)
    local top_weink_popup = M.getTopWeinkThoughtPopup()
    if not M.isActive() and not state.await_voice_note and not top_weink_popup then
        return false
    end
    local t = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then
        return false
    end

    -- 0. 微信读书划线（聚焦态或已打开想法弹窗态）：按语音键直接打开微信读书评论并填入语音文本；
    --    若是微信 AI 百科词条（聚焦或已打开百科弹窗），则按语音键直接针对该词向 AI 追问！
    local ui = getReaderUI()
    if state.mode == "highlight" and #state.highlights > 0 then
        local entry = state.highlights[state.hl_cursor]
        if entry and (entry.source == "weink_overlay" or entry.source == "weink_link") and not entry.is_weink_dict then
            local target_ctx = resolveWeinkCommentTarget(ui, entry, nil)
            state.last_hl_page_sig = currentPageSignature(ui)
            state.last_hl_cursor = state.hl_cursor
            state.last_hl_opened_popup = true
            M.exit(true)
            return openWeinkVoiceComment(target_ctx, t)
        end
    elseif top_weink_popup then
        if M.isWeinkDictPopup(top_weink_popup) then
            local word = cleanText(top_weink_popup.word or "")
            M.closeTopWeinkThoughtPopup()
            local ctx_snap = M.getReadingContext()
            if word ~= "" then
                ctx_snap.selected_text = word
            end
            if state.ai_ask_handler then
                state.ai_ask_handler(t, ctx_snap)
                return true
            end
            return false
        end
        local target_ctx = resolveWeinkCommentTarget(ui, nil, top_weink_popup)
        M.closeTopWeinkThoughtPopup()
        return openWeinkVoiceComment(target_ctx, t)
    end

    -- 1. Explicit voice-note mode OR spoken prefix ("记笔记：..." / "记想法：..." / "批注：...")
    local prefix_note = t:match("^记笔记[:：，,%s]*(.+)$")
        or t:match("^记想法[:：，,%s]*(.+)$")
        or t:match("^写批注[:：，,%s]*(.+)$")
        or t:match("^批注[:：，,%s]*(.+)$")

    if state.await_voice_note or prefix_note then
        local note_body = prefix_note or t
        state.await_voice_note = false
        local ok, err_or_idx = M.saveNoteForCurrentContext(note_body)
        M.exit(true)
        if ok then
            showToast("已划线并保存语音想法", 2.2, "✓")
        else
            showToast("保存想法失败: " .. tostring(err_or_idx), 2.8, "×")
        end
        return true
    end

    -- 2. Default when text/highlight is selected: ask AI about the selected text!
    local ctx_snap = M.getReadingContext()
    M.exit(true)
    if state.ai_ask_handler then
        state.ai_ask_handler(t, ctx_snap)
        return true
    end
    return false
end

-- ---------------------------------------------------------------------------
-- 物理遥控按键拦截（仅在光标选词或划线浏览激活时生效）
-- ---------------------------------------------------------------------------
function M.onRemoteKey(btn, gesture)
    if not M.isActive() then
        return false
    end
    if btn == "back" then
        if state.await_voice_note then
            state.await_voice_note = false
            showToast("已取消语音记想法", 1.5, "○")
            return true
        end
        if state.mode == "fine_cursor" then
            state.mode = "cursor"
            state.fine_sel = nil
            announceCursorSelection()
            return true
        end
        M.exit(false)
        return true
    end

    if state.mode == "highlight" then
        if btn == "ok" then
            return M.inspectFocusedHighlight()
        end
        -- 其它按键（如方向上/下切想法、方向左/右翻页）透传给按键映射：
        -- * 映射到 KRemoteNextHighlight / KRemotePrevHighlight 时在本页循环切换；
        -- * 映射到 GotoViewRel（翻页）时由 event_server 自动清除高亮并立即翻页。
        return false
    end

    if state.mode == "fine_cursor" then
        if btn == "left" then
            return adjustFineBoundary(-1)
        elseif btn == "right" then
            return adjustFineBoundary(1)
        elseif btn == "up" or btn == "down" then
            state.fine_side = (state.fine_side == "end") and "start" or "end"
            announceCursorSelection()
            return true
        elseif btn == "ok" then
            return M.openCursorActionMenu()
        end
        return false
    end

    -- state.mode == "cursor"
    if btn == "down" then
        if state.anchor_idx < #state.sentences then
            state.anchor_idx = state.anchor_idx + 1
            state.end_idx = state.anchor_idx
            announceCursorSelection()
            return true
        end
        return turnPageAndReenterCursor(1)
    elseif btn == "up" then
        if state.anchor_idx > 1 then
            state.anchor_idx = state.anchor_idx - 1
            state.end_idx = state.anchor_idx
            announceCursorSelection()
            return true
        end
        return turnPageAndReenterCursor(-1)
    elseif btn == "right" then
        if state.end_idx < #state.sentences then
            state.end_idx = state.end_idx + 1
            announceCursorSelection()
        else
            showToast("已扩选至本页末尾，按 OK 打开操作菜单或按语音键提问", 2, "⌖")
        end
        return true
    elseif btn == "left" then
        if state.end_idx > state.anchor_idx then
            state.end_idx = state.end_idx - 1
            announceCursorSelection()
        else
            enterFineCursorMode()
        end
        return true
    elseif btn == "ok" then
        return M.openCursorActionMenu()
    end

    return false
end

return M
