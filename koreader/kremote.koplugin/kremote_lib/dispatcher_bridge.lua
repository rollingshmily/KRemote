-- KOReader Dispatcher 全量手势与第三方插件动作桥接器
-- 让遥控器任意按键可绑定 KOReader 手势管理器支持的全部内置功能与所有第三方插件动作（AI Assistant / SimpleUI / Z-Library / KProxy / 词典 / Profile / 多动作快捷菜单等）。

local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local ok_json, json = pcall(require, "rapidjson")
if not ok_json then
    ok_json, json = pcall(require, "json")
    if not ok_json then json = nil end
end

local BuiltinActions = require("kremote_lib/builtin_actions")
local ChoiceDialog = require("kremote_lib/ui_dialog")

local M = {
    PREFIX_KEY  = "Dispatcher:",
    PREFIX_JSON = "DispatcherJSON:",
}

local function cleanJsonValue(v)
    local tv = type(v)
    if tv == "userdata" or tv == "cdata" or (json and json.null ~= nil and v == json.null) then
        return nil
    end
    if tv == "table" then
        for k, child in pairs(v) do
            v[k] = cleanJsonValue(child)
        end
    end
    return v
end

local function ensureInit()
    if Dispatcher and type(Dispatcher.init) == "function" then
        pcall(Dispatcher.init, Dispatcher)
    end
end

function M.isDispatcherSpec(spec)
    if type(spec) ~= "string" then
        return false
    end
    return spec:sub(1, #M.PREFIX_KEY) == M.PREFIX_KEY
        or spec:sub(1, #M.PREFIX_JSON) == M.PREFIX_JSON
end

function M.decodeSpec(spec)
    if type(spec) ~= "string" then
        return nil
    end
    if spec:sub(1, #M.PREFIX_KEY) == M.PREFIX_KEY then
        local key = spec:sub(#M.PREFIX_KEY + 1)
        if key ~= "" then
            return { [key] = true }
        end
        return nil
    end
    if spec:sub(1, #M.PREFIX_JSON) == M.PREFIX_JSON then
        local raw = spec:sub(#M.PREFIX_JSON + 1)
        if json and type(json.decode) == "function" and raw ~= "" then
            local ok, tbl = pcall(json.decode, raw)
            if ok and type(tbl) == "table" then
                return cleanJsonValue(tbl)
            end
        end
    end
    return nil
end

function M.encodeSettings(tbl)
    if type(tbl) ~= "table" or next(tbl) == nil then
        return ""
    end
    -- Compact single-boolean action -> readable "Dispatcher:<key>"
    local count, only_k, only_v = 0, nil, nil
    for k, v in pairs(tbl) do
        count = count + 1
        only_k, only_v = k, v
    end
    if count == 1 and type(only_k) == "string" and only_k ~= "settings" and only_v == true then
        return M.PREFIX_KEY .. only_k
    end
    if json and type(json.encode) == "function" then
        local ok, raw = pcall(json.encode, tbl)
        if ok and type(raw) == "string" then
            return M.PREFIX_JSON .. raw
        end
    end
    if only_k and only_k ~= "settings" then
        return M.PREFIX_KEY .. tostring(only_k)
    end
    return ""
end

local function countActions(tbl)
    if type(tbl) ~= "table" then return 0 end
    if Dispatcher and type(Dispatcher._itemsCount) == "function" then
        local ok, n = pcall(Dispatcher._itemsCount, Dispatcher, tbl)
        if ok and type(n) == "number" then return n end
    end
    local n = 0
    for k, _ in pairs(tbl) do
        if k ~= "settings" then n = n + 1 end
    end
    return n
end

function M.describeSpec(spec)
    local tbl = M.decodeSpec(spec)
    if not tbl or countActions(tbl) == 0 then
        return nil
    end
    ensureInit()
    if Dispatcher and type(Dispatcher.menuTextFunc) == "function" then
        local ok, txt = pcall(Dispatcher.menuTextFunc, Dispatcher, tbl, true)
        if ok and type(txt) == "string" and txt ~= "" then
            if tbl.settings and tbl.settings.show_as_quickmenu then
                return "快捷菜单: " .. txt
            end
            return txt
        end
    end
    for k, _ in pairs(tbl) do
        if k ~= "settings" then
            return "插件/系统: " .. tostring(k)
        end
    end
    return "自定义动作"
end

-- Keep existing user bindings readable while sending ordinary shortcuts through
-- the same registered action (and numeric argument) as the native picker.
local legacy_by_native = {}
for id, settings in pairs(BuiltinActions) do
    local key, value = next(settings)
    legacy_by_native[key] = legacy_by_native[key] or {}
    legacy_by_native[key][value] = id
end

function M.catalogId(spec)
    if not M.isDispatcherSpec(spec) then return spec end
    local settings = M.decodeSpec(spec)
    if not settings then return spec end
    local key, value = next(settings)
    local values = legacy_by_native[key]
    if values and values[value] and not next(settings, key) then return values[value] end
    return spec
end

function M.bindingForAction(id)
    local settings = BuiltinActions[id]
    if settings then return M.encodeSettings(settings) end
    return id
end

function M.isActionAvailable(id)
    local settings = BuiltinActions[id]
    if not settings then return false end
    ensureInit()
    if type(Dispatcher.getDisplayList) == "function" then
        return #Dispatcher.getDisplayList(settings) > 0
    end
    return type(Dispatcher.execute) == "function"
end

local function executeSettings(tbl)
    ensureInit()
    if Dispatcher and type(Dispatcher.execute) == "function" then
        local ok, err = pcall(Dispatcher.execute, Dispatcher, tbl)
        if not ok then
            logger.warn("KRemote: Dispatcher:execute error:", err)
            return false
        end
        return true
    end
    return false
end

function M.executeSpec(spec)
    local settings = M.decodeSpec(spec)
    if not settings or countActions(settings) == 0 then return false end
    return executeSettings(settings)
end

function M.executeLegacy(id)
    local settings = BuiltinActions[id]
    if not settings then return false end
    if id == "ShowGotoDialog" then
        local reader = package.loaded["apps/reader/readerui"]
        if not (reader and reader.instance) then settings = { fm_go_to = true } end
    end
    executeSettings(settings)
    -- This ID is owned by Dispatcher, including when its device/context gate
    -- prevents execution. Never replay it as an unchecked raw event.
    return true
end

local function itemText(item)
    if type(item.text_func) == "function" then
        local ok, t = pcall(item.text_func)
        if ok and type(t) == "string" then return t end
    end
    return tostring(item.text or "")
end

local function isChecked(item)
    if type(item.checked_func) == "function" then
        local ok, c = pcall(item.checked_func)
        return ok and c == true
    end
    return item.checked == true
end

-- 打开分层可视化 KOReader Dispatcher 全量动作选择器（完美支持遥控方向键 + 触屏 + 单动作即选 + 多动作快捷菜单组合）
function M.openPicker(slot_label, current_spec, on_save, on_cancel)
    ensureInit()
    if not Dispatcher or type(Dispatcher.addSubMenu) ~= "function" then
        return false
    end

    local init_tbl = M.decodeSpec(current_spec) or {}
    local multi_mode = countActions(init_tbl) > 1 or (init_tbl.settings and init_tbl.settings.show_as_quickmenu == true)
    local location = { slot = init_tbl }
    local caller = { updated = false }
    local root_menu = {}
    local ok_build, build_err = pcall(Dispatcher.addSubMenu, Dispatcher, caller, root_menu, location, "slot")
    if not ok_build then
        logger.warn("KRemote: Dispatcher:addSubMenu failed:", build_err)
        return false
    end

    local openRootDialog

    local function commitAndFinish()
        local cnt = countActions(location.slot)
        if cnt == 0 then
            on_save("")
        else
            on_save(M.encodeSettings(location.slot))
        end
    end

    local function openSubItemsDialog(sec_title, get_items_fn, go_back, cursor_idx)
        local items = get_items_fn() or {}
        local opts = {}

        if multi_mode then
            opts[#opts + 1] = {
                text = string.format("✓ 完成选择（已选 %d 项）并返回分类", countActions(location.slot)),
                active = true,
                callback = function()
                    openRootDialog()
                end,
            }
        end

        for _, it in ipairs(items) do
            local label = itemText(it)
            local checked = isChecked(it)
            local has_sub = (type(it.sub_item_table) == "table" and #it.sub_item_table > 0)
                or type(it.sub_item_table_func) == "function"
            if has_sub then
                label = label .. "  ▸"
            end
            local index = #opts + 1
            local function reopen() openSubItemsDialog(sec_title, get_items_fn, go_back, index) end
            opts[index] = {
                text = label,
                active = checked,
                callback = function()
                    if has_sub then
                        openSubItemsDialog(itemText(it), function()
                            if type(it.sub_item_table_func) == "function" then
                                return it.sub_item_table_func()
                            end
                            return it.sub_item_table
                        end, reopen)
                        return
                    end

                    -- Single-action mode: clear previous selection first so picking one action binds immediately
                    if not multi_mode then
                        location.slot = {}
                    end

                    local callback_fired_async = false
                    local proxy_tm = {
                        updateItems = function()
                            callback_fired_async = true
                            if multi_mode then
                                UIManager:nextTick(reopen)
                            else
                                commitAndFinish()
                            end
                        end,
                    }

                    local before_top = UIManager:getNthTopWidget(1)
                    if type(it.callback) == "function" then
                        pcall(it.callback, proxy_tm)
                    end
                    local after_top = UIManager:getNthTopWidget(1)
                    local opened_modal = (after_top ~= nil and after_top ~= before_top)

                    -- If callback opened a SpinWidget (number picker), wait for its OK button to call proxy_tm:updateItems()
                    if opened_modal then
                        return
                    end
                    if not callback_fired_async then
                        if multi_mode then
                            reopen()
                        else
                            commitAndFinish()
                        end
                    end
                end,
            }
        end

        ChoiceDialog.show{
            title = sec_title,
            subtitle = multi_mode
                and "多动作模式：可勾选多项组合或组成快捷菜单"
                or "单击或按 OK 立即绑定该动作（含第三方插件功能）",
            cancel_text = "返回上一级",
            on_cancel = go_back,
            cursor_idx = cursor_idx,
            options = opts,
        }
    end

    openRootDialog = function(cursor_idx)
        local cur_cnt = countActions(location.slot)
        local cur_desc = cur_cnt > 0 and (M.describeSpec(M.encodeSettings(location.slot)) or (cur_cnt .. " 项操作")) or "未选择"
        local opts = {}

        if multi_mode and cur_cnt > 0 then
            opts[#opts + 1] = {
                text = "✓ 保存当前组合: " .. cur_desc,
                active = true,
                callback = function()
                    commitAndFinish()
                end,
            }
        end

        for _, sec in ipairs(root_menu) do
            if sec.id ~= "nothing" and type(sec.sub_item_table) == "table" and #sec.sub_item_table > 0 then
                local sec_title = itemText(sec)
                local index = #opts + 1
                opts[index] = {
                    text = sec_title .. string.format(" (%d)  ▸", #sec.sub_item_table),
                    active = isChecked(sec),
                    callback = function()
                        openSubItemsDialog(sec_title, function() return sec.sub_item_table end,
                            function() openRootDialog(index) end)
                    end,
                }
            end
        end

        local is_qm = location.slot.settings and location.slot.settings.show_as_quickmenu == true
        opts[#opts + 1] = {
            text = multi_mode
                and ("组合模式：已开启" .. (is_qm and "（按键弹出快捷菜单）" or "（按键依次执行多项）"))
                or "开启「多动作组合 / 快捷菜单」模式",
            active = multi_mode,
            callback = function()
                if not multi_mode then
                    multi_mode = true
                else
                    location.slot.settings = location.slot.settings or {}
                    if not is_qm then
                        location.slot.settings.show_as_quickmenu = true
                        location.slot.settings.name = slot_label or "遥控器快捷菜单"
                    else
                        location.slot.settings.show_as_quickmenu = nil
                        multi_mode = (countActions(location.slot) > 1)
                    end
                end
                openRootDialog()
            end,
        }

        if cur_cnt > 0 then
            opts[#opts + 1] = {
                text = "清空已选动作",
                callback = function()
                    location.slot = {}
                    multi_mode = false
                    openRootDialog()
                end,
            }
        end

        ChoiceDialog.show{
            title = "扩展动作",
            subtitle = "当前: " .. cur_desc .. "  |  第三方插件动作大多位于「常规」分类下",
            cancel_text = on_cancel and "返回分类" or "取消",
            cursor_idx = cursor_idx,
            on_cancel = on_cancel,
            options = opts,
        }
    end

    openRootDialog()
    return true
end

return M
