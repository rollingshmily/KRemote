-- KRemote preferences are separate from KOReader's UI and per-book settings.
local Dialog = require("kremote_lib/ui_dialog")
local Backend = require("kremote_lib/backend")
local Theme = require("kremote_lib/ui_theme")
local UpdateSource = require("kremote_lib/update_source")
local M = {}

-- IDs select fixed, verified upstream assets in internal/update/font.go.
local catalog = {
    { id="wenkai", name="LXGW WenKai", label="霞鹜文楷", file="LXGWWenKai-Regular.ttf",
        size=25928940, mb=26, source="LXGW · v1.530" },
    { id="noto-serif-sc", name="Noto Serif CJK SC", label="Noto 宋体（简中）", file="NotoSerifCJKsc-Regular.otf",
        size=24543080, mb=25, source="Noto CJK · Serif 2.003" },
    { id="zhuque", name="Zhuque Fangsong (technical preview)", label="朱雀仿宋（预览版）", file="ZhuqueFangsong-Regular.ttf",
        size=8824084, mb=6, source="TrionesType · v0.212" },
    { id="wenkai-screen", name="LXGW WenKai Screen", label="霞鹜文楷屏幕阅读版", file="LXGWWenKaiScreen.ttf",
        size=26095590, mb=26, source="LXGW · v1.530" },
    { id="source-han-sans-sc", name="Source Han Sans SC", label="思源黑体（简中）", file="SourceHanSansSC-Regular.otf",
        size=16529832, mb=17, source="Adobe · v2.005" },
    { id="wqy-microhei", name="WenQuanYi Micro Hei", label="文泉驿微米黑", file="wqy-microhei.ttc",
        size=5177387, mb=2.4, source="文泉驿 · 0.2.0 beta", license="Apache 2.0" },
    { id="smiley-sans", name="Smiley Sans", label="得意黑（斜体）", file="SmileySans-Oblique.ttf",
        size=2629764, mb=6, source="atelierAnchor · v2.0.1" },
    { id="sarasa-ui-sc", name="Sarasa UI SC", label="更纱黑体 UI SC（常规）", file="SarasaUiSC-Regular.ttf",
        size=24049996, mb=12, source="be5invis · v1.0.44" },
}
local by_name = {}
for _, item in ipairs(catalog) do by_name[item.name] = item end

local function engine()
    local ok, doc = pcall(require, "document/credocument")
    if not ok or not doc.engineInit then return end
    local ready, cre = pcall(doc.engineInit, doc)
    if ready then return cre end
end

local function readable(path, bytes)
    if type(path) ~= "string" or path == "" or path:find("['%c]") then return end
    local f = io.open(path, "rb")
    if not f then return end
    local size = f:seek("end")
    f:close()
    if not size or size == 0 or (bytes and bytes ~= size) then return end
    if path:sub(1, 1) ~= "/" then
        local ok, lfs = pcall(require, "libs/libkoreader-lfs")
        if not ok or not lfs.currentdir then return end
        path = lfs.currentdir() .. "/" .. path:gsub("^%./", "")
    end
    return path
end

local function downloaded(item)
    -- FontList caches its scan. Make a newly downloaded file selectable immediately.
    local ok, list = pcall(require, "fontlist")
    local dir = ok and list.fontdir or "./fonts"
    return readable(dir .. "/" .. item.file, item.size)
end

-- The reader's family list merges files of different weights. Resolve an
-- explicit file only if it is still in KOReader's own index, never from an
-- unchecked preferences path. Existing family-name preferences stay valid.
local function indexedFace(key)
    local path = key:match("^file:(.+)$")
    local list = package.loaded.fontlist
    local faces = path and list and list.fontinfo and list.fontinfo[path]
    local info = faces and faces[1]
    if info and info.index == 0 then return path, info end
end

local function localFace(cre, name)
    if type(name) ~= "string" or name == "" then return end
    if name:sub(1,5) == "file:" then
        local path = indexedFace(name)
        return readable(path)
    end
    if cre then
        local ok, path, index = pcall(cre.getFontFaceFilenameAndFaceIndex, name)
        -- The HTML renderer cannot address non-first collection faces.
        if ok and (not index or index == 0) then
            local file = readable(path)
            if file then return file end
        end
    end
    if by_name[name] then return downloaded(by_name[name]) end
end

function M.setInterface(name)
    local file = name and name ~= "" and localFace(engine(), name) or nil
    Theme.setInterfaceFont(file)
end

function M.readingFace(choice)
    local reader = package.loaded["apps/reader/readerui"]
    local ui = reader and reader.instance
    local book, default
    if ui and ui.document and not (ui.document.info and ui.document.info.has_pages) then
        book = (ui.font and ui.font.font_face) or (ui.doc_settings and ui.doc_settings:readSetting("font_face"))
        default = ui.document.default_font
    end
    default = (G_reader_settings and G_reader_settings:readSetting("cre_font")) or default
    if not book and not default and (not choice or choice == "") then return end
    local cre = engine()
    return localFace(cre, choice) or localFace(cre, book) or localFace(cre, default)
end

local function hasHan(text)
    return text and text:find("[\228-\233][\128-\191][\128-\191]")
end

local function label(name)
    local path, info = indexedFace(name)
    if not path then return by_name[name] and by_name[name].label or name end
    local stem = path:match("([^/]+)%.[^.]+$") or info.name
    -- Keep the names people see in their own fonts folder, including weight.
    if hasHan(stem) then return stem end
    if stem == "LXGWWenKai-Regular" then return "霞鹜文楷（常规）" end
    if stem == "LXGWWenKai-Medium" then return "霞鹜文楷（中等）" end
    if stem == "NotoSansCJKsc-Regular" then return "Noto 黑体（简中）" end
    local item = by_name[info.name]
    if item and path:sub(-#item.file) == item.file then return item.label end
    local names = info.names or {}
    local zh = names["zh-cn"] or names.zh or names["zh-hans"] or names["zh-tw"] or {}
    if hasHan(zh[4]) then return zh[4] end
    if hasHan(zh[1]) then return zh[1] end
    return stem
end

local function openPicker(plugin, key, title, default)
    local cre = engine()
    local rows, by_path = {}, {}
    local function add(name, group, text)
        local path = localFace(cre, name)
        if not path or by_path[path] then return end
        local row = { name=name, text=text or label(name), path=path, group=group }
        rows[#rows+1] = row
        by_path[path] = row
    end
    local fonts = package.loaded.fontlist
    local dir = (fonts and fonts.fontdir or "./fonts") .. "/"
    for path, faces in pairs(fonts and fonts.fontinfo or {}) do
        local info = faces[1]
        local kindle = path:find("^/mnt/us/fonts/")
        local ko = path:sub(1, #dir) == dir
        if info and info.index == 0 and (kindle or ko) then
            local id = "file:" .. path
            local text = label(id)
            -- Keep user files distinct without expanding the whole bundled
            -- fallback collection into separate bold and italic rows.
            if kindle or hasHan(text) or not path:sub(#dir+1):find("/") then
                add(id, kindle and 1 or 2, text)
            end
        end
    end
    for _, item in ipairs(catalog) do
        add(item.name, downloaded(item) and 2 or 3)
    end
    if cre and cre.getFontFaces then
        local ok, list = pcall(cre.getFontFaces)
        if ok then for _, name in ipairs(list) do add(name, 3) end end
    end
    table.sort(rows, function(a, b)
        if a.group ~= b.group then return a.group < b.group end
        return a.name < b.name
    end)
    local current = by_path[localFace(cre, plugin:getPref(key))]
    local options = {}
    local function option(row)
        options[#options+1] = {
            text = row and row.text or default,
            sample_font = row and row.path,
            active = row == current,
            callback = function()
                plugin:changeAppearance(key, row and row.name or "")
                M.show(plugin)
            end,
        }
    end
    option(nil)
    for _, row in ipairs(rows) do option(row) end
    Dialog.show{ title=title, subtitle="只影响 KRemote，保留原来的字号", options=options,
        cancel_text="返回", on_cancel=function() M.show(plugin) end }
end

local openDownloads

local function confirmDownload(plugin, item)
    local function run()
        local trap = require("ui/trapper")
        trap:wrap(function()
            local cmd = plugin.backend:updateCommand("font", {version=item.id})
            local progress = Dialog.notice{busy=true, title="正在下载并校验字体…", cancel_text="收起"}
            local ok, done, raw = pcall(trap.dismissablePopen, trap, cmd, progress)
            local dismissed = progress.closed
            progress.dismiss_callback = nil
            progress:close()
            if dismissed then return end
            local valid, info = Backend.safeJsonDecode(raw)
            if ok and done and valid and type(info) == "table" and info.font == item.id
                    and not info.error and downloaded(item) then
                local detail = "如果 KOReader 的书籍字体列表还没有更新，请重启 KOReader。"
                if type(info.source) == "string" and info.source ~= "" then
                    detail = "下载线路：" .. info.source .. "\n" .. detail
                end
                Dialog.notice{
                    title = "已下载" .. item.label,
                    text = "已保存到 koreader/fonts/。现在可以在「外观」里选择这款字体，当前设置保持不变。",
                    detail = detail,
                    ok_text = "打开外观", cancel_text = "关闭", ok_callback = function() M.show(plugin) end,
                }
            else
                Dialog.notice{
                    title = "未能下载" .. item.label,
                    text = (type(info) == "table" and info.error) or "未收到有效的字体文件，请检查网络和可用空间。",
                    detail = "当前线路：" .. UpdateSource.label(plugin.backend),
                    ok_text = "重试", cancel_text = "下载源",
                    ok_callback = function() confirmDownload(plugin, item) end,
                    cancel_callback = function()
                        UpdateSource.show(plugin.backend, {
                            on_cancel = function() openDownloads(plugin) end,
                        })
                    end,
                }
            end
        end)
    end
    Dialog.notice{
        title = "下载" .. item.label .. "？",
        text = string.format("字体和许可文件共约 %s MB。不会自动切换字体。", item.mb),
        detail = item.source .. " · " .. (item.license or "SIL OFL 1.1") .. "\n保存到 koreader/fonts/，不覆盖同名文件。当前线路：" .. UpdateSource.label(plugin.backend),
        ok_text = "下载", cancel_text = "取消", cancel_selected = true,
        ok_callback = function() plugin:ensureWifiReady(run) end,
    }
end

openDownloads = function(plugin)
    local options, cre = {}, engine()
    for _, item in ipairs(catalog) do
        local installed = localFace(cre, item.name)
        options[#options+1] = {
            text = item.label .. "  ·  " .. (installed and "已安装" or item.mb .. " MB"),
            callback = function()
                if installed then M.show(plugin) else confirmDownload(plugin, item) end
            end,
        }
    end
    Dialog.show{ title="下载开源字体", subtitle="按需下载到 koreader/fonts/ · " .. UpdateSource.label(plugin.backend), options=options, per_page=8,
        cancel_text="返回", on_cancel=function() M.show(plugin) end }
end

function M.show(plugin)
    local cre = engine()
    local function fontOption(key, title, default)
        local choice = plugin:getPref(key) or ""
        local current = default
        if choice ~= "" then
            current = localFace(cre, choice) and label(choice) or (default .. "（原字体不可用）")
        end
        return { text=title .. "  ·  " .. current,
            callback=function() openPicker(plugin, key, title, default) end }
    end
    local size = plugin:getPref("ai_font_size")
    local function sizePicker()
        local sizes = {}
        for n=Theme.AI_MIN_SIZE,Theme.AI_MAX_SIZE do
            sizes[#sizes+1] = { text=tostring(n), active=n==size, callback=function()
                plugin:changeAppearance("ai_font_size", n)
                M.show(plugin)
            end }
        end
        Dialog.show{ title="AI 正文字号", subtitle="也可以在回答页点 A− 或 A+", options=sizes,
            cancel_text="返回", on_cancel=function() M.show(plugin) end }
    end
    return Dialog.show{
        title="外观", subtitle="只调整 KRemote，不更改书籍和系统字体", cancel_text="完成",
        options={
            fontOption("ui_font_face", "界面字体", "跟随 KOReader"),
            fontOption("ai_font_face", "AI 正文字体", "跟随阅读字体"),
            {text="AI 正文字号  ·  " .. tostring(size), callback=sizePicker},
            {text="下载开源字体", callback=function() openDownloads(plugin) end},
        },
    }
end

return M
