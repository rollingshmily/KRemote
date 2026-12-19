-- Copyright (c) 2026 rollingshmily
-- SPDX-License-Identifier: AGPL-3.0-only

local UIManager = require("ui/uimanager")
local Backend = require("kremote_lib/backend")
local ChoiceDialog = require("kremote_lib/ui_dialog")

local M = {}

function M.getConfig(backend)
    if type(backend) == "table" and type(backend.getUpdateConfig) == "function" then
        return backend:getUpdateConfig()
    end
    if type(backend) == "table" and type(backend._update_cfg) == "table" then
        return {
            source = backend._update_cfg.source or "auto",
            custom_mirror = backend._update_cfg.custom_mirror or "",
            proxy_url = backend._update_cfg.proxy_url or "",
        }
    end
    return Backend.getUpdateConfig(backend or {})
end

function M.saveConfig(backend, cfg)
    if type(backend) == "table" and type(backend.saveUpdateConfig) == "function" then
        return backend:saveUpdateConfig(cfg)
    end
    if type(backend) == "table" then
        if backend.data_dir or backend.update_config_path then
            return Backend.saveUpdateConfig(backend, cfg)
        end
        backend._update_cfg = {
            source = (cfg and cfg.source) or "auto",
            custom_mirror = (cfg and cfg.custom_mirror) or "",
            proxy_url = (cfg and cfg.proxy_url) or "",
        }
        return true
    end
    return false, "找不到后端实例"
end

function M.label(backend, cfg)
    cfg = type(cfg) == "table" and cfg or M.getConfig(backend)
    if type(backend) == "table" and type(backend.updateSourceLabel) == "function" then
        return backend:updateSourceLabel(cfg)
    end
    return Backend.updateSourceLabel(backend or {}, cfg)
end

local function promptLine(title, current, hint, on_save)
    local dlg
    dlg = ChoiceDialog.editor{
        title = title,
        input = tostring(current or ""),
        input_hint = hint or "",
        buttons = {{
            {
                text = "取消",
                callback = function() UIManager:close(dlg) end,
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
        }},
    }
    ChoiceDialog.showWindow(dlg)
    dlg:onShowKeyboard()
end

function M.show(backend, opts)
    opts = opts or {}
    local cfg = M.getConfig(backend)
    local options = {}

    local function persistAndFinish(next_cfg)
        local ok, err = M.saveConfig(backend, next_cfg)
        if not ok then
            ChoiceDialog.notice{
                title = "无法保存下载源",
                text = tostring(err or "请检查配置文件写入权限。"),
            }
            return
        end
        if opts.on_changed then
            opts.on_changed(next_cfg)
        end
        if opts.reopen ~= false and not opts.on_changed then
            M.show(backend, opts)
        end
    end

    for _, src in ipairs(Backend.UPDATE_SOURCES) do
        local is_custom = (src.id == "custom")
        local text = src.label
        if is_custom and cfg.custom_mirror ~= "" then
            local host = cfg.custom_mirror:match("^https://([^/]+)") or cfg.custom_mirror
            text = "自定义 HTTPS 加速站  ·  " .. host
        end
        options[#options + 1] = {
            text = text,
            active = (cfg.source == src.id),
            callback = function()
                if not is_custom then
                    cfg.source = src.id
                    persistAndFinish(cfg)
                    return
                end
                promptLine(
                    "自定义 HTTPS 加速站前缀",
                    cfg.custom_mirror,
                    "https://gh-proxy.org/",
                    function(val)
                        local normalized, err = Backend.normalizeCustomMirror(val)
                        if not normalized then
                            ChoiceDialog.notice{
                                title = "加速站地址无效",
                                text = err,
                                ok_text = "重新填写",
                                cancel_text = "取消",
                                ok_callback = function() M.show(backend, opts) end,
                            }
                            return
                        end
                        cfg.source = "custom"
                        cfg.custom_mirror = normalized
                        persistAndFinish(cfg)
                    end
                )
            end,
        }
    end

    if Backend.isKProxyInstalled(backend) then
        local proxy_state = (cfg.proxy_url and cfg.proxy_url ~= "") and cfg.proxy_url or "直连"
        options[#options + 1] = {
            text = "网络代理  ·  " .. proxy_state,
            callback = function()
                promptLine(
                    "更新与字体代理（留空直连）",
                    cfg.proxy_url,
                    "http://127.0.0.1:7890",
                    function(val)
                        local cleaned, err = Backend.validateUpdateProxy(val)
                        if cleaned == nil then
                            ChoiceDialog.notice{
                                title = "代理地址无效",
                                text = err,
                                ok_text = "重新填写",
                                cancel_text = "取消",
                                ok_callback = function() M.show(backend, opts) end,
                            }
                            return
                        end
                        cfg.proxy_url = cleaned
                        M.saveConfig(backend, cfg)
                        M.show(backend, opts)
                    end
                )
            end,
        }
    end

    return ChoiceDialog.show{
        title = "更新与字体下载源",
        subtitle = "当前：" .. M.label(backend, cfg) .. "（在线更新与下载开源字体共用）",
        options = options,
        per_page = 6,
        cancel_text = opts.cancel_text or "完成",
        on_cancel = opts.on_cancel,
    }
end

return M
