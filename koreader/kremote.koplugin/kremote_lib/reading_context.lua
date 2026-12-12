-- Copyright (c) 2026 rollingshmily
-- SPDX-License-Identifier: AGPL-3.0-only
-- Bound both document work and transmitted text, without changing the viewport.
local M = {}

function M.limit(text, bytes)
    if #text <= bytes then return text end
    while bytes > 0 and text:byte(bytes+1) >= 128 and text:byte(bytes+1) < 192 do
        bytes = bytes - 1
    end
    return text:sub(1, bytes)
end

local function pageText(ui, n)
    local doc = ui.document
    if ui.rolling then
        local first, stop = doc:getPageXPointer(n), doc:getPageXPointer(n+1)
        if first and stop and first ~= stop then
            return doc:getTextFromXPointers(first, stop, false)
        end
    elseif doc.getTextBoxes then
        local words = {}
        for _, line in ipairs(doc:getTextBoxes(n) or {}) do
            for _, word in ipairs(line) do words[#words+1] = word.word end
        end
        return table.concat(words, " ")
    end
end

function M.previousPages(ui)
    if not (ui and ui.document and ui.getCurrentPage) then return "" end
    local ok, current = pcall(ui.getCurrentPage, ui)
    if not ok or not tonumber(current) or tonumber(current) < 2 then return "" end
    local last = math.floor(tonumber(current)) - 1
    -- Sample the earlier story, then keep consecutive pages near the reader.
    local recent = ui.rolling and 4 or 2
    local samples = ui.rolling and 6 or 2
    local pages, chunks = {}, {}
    local earlier = last - recent
    for i = 1, math.min(earlier, samples) do
        pages[#pages+1] = math.ceil(i * earlier / math.min(earlier, samples))
    end
    for n = math.max(1, earlier+1), last do pages[#pages+1] = n end
    for _, n in ipairs(pages) do
        local good, text = pcall(pageText, ui, n)
        if good and type(text) == "string" and text:find("%S") then
            text = M.limit(text:gsub("%s+", " "), n > earlier and 2200 or 1000)
            chunks[#chunks+1] = string.format("第 %d 页  %s", n, text)
        end
    end
    return table.concat(chunks, "\n")
end

return M
