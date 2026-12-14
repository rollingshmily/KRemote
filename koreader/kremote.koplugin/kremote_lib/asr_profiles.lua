-- Profiles hold only inactive services. Keep the active fields flat for earlier installs.
local M = {}
M.presets = {
    { key = "doubao", full = "豆包", endpoint = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async", model = "volc.seedasr.sauc.duration" },
    { key = "qwen", full = "阿里云百炼", endpoint = "https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation", model = "qwen-audio-3.1-asr-flash" },
    { key = "tencent", full = "腾讯云", endpoint = "https://asr.tencentcloudapi.com/", model = "16k_zh" },
    { key = "xfyun", full = "科大讯飞", endpoint = "wss://iat-api.xfyun.cn/v2/iat", model = "iat" },
    { key = "siliconflow", full = "硅基流动", endpoint = "https://api.siliconflow.cn/v1/audio/transcriptions", model = "FunAudioLLM/SenseVoiceSmall" },
    { key = "custom", full = "自定义", endpoint = "", model = "whisper-1" },
}

local extraRoutes = {
    { key = "qwen_live", full = "阿里云百炼", endpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/inference", model = "qwen-audio-3.1-asr-flash-streaming" },
    { key = "qwen3", full = "阿里云百炼", endpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions", model = "qwen3-asr-flash" },
    { key = "qwen3_live", full = "阿里云百炼", endpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/realtime", model = "qwen3-asr-flash-realtime" },
    { key = "paraformer", full = "阿里云百炼", endpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/inference", model = "paraformer-realtime-v2" },
    { key = "wechat", full = "微信智聆（旧版）", endpoint = "https://api.weixin.qq.com/cgi-bin/media/voice/", model = "" },
    { key = "doubao_file", full = "豆包文件 2.0（旧版）", endpoint = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit", model = "volc.seedasr.auc" },
}

local routes = {}
for _, p in ipairs(M.presets) do routes[p.key] = p end
for _, p in ipairs(extraRoutes) do routes[p.key] = p end

M.bailianModels = {
    { key = "qwen", label = "千问 3.1 · 录完上传" },
    { key = "qwen_live", label = "千问 3.1 · 实时" },
    { key = "qwen3", label = "千问 3 · 录完上传" },
    { key = "qwen3_live", label = "千问 3 · 实时" },
    { key = "paraformer", label = "Paraformer · 实时" },
}
for _, item in ipairs(M.bailianModels) do routes[item.key].label = item.label end

-- Real-time transmission is an explicit setting on the same account. It
-- cannot be chosen by duration after recording has already ended.
function M.key(id)
    if id == "tencent_flash" or id == "tencent_live" then return "tencent" end
    if routes[id] and routes[id].label then return "qwen" end
    return id or "siliconflow"
end

function M.setTencentLive(speech, live)
    speech.preset = live and "tencent_live" or "tencent"
    speech.endpoint = live and "wss://asr.cloud.tencent.com/asr/v2/" or M.find("tencent").endpoint
end

-- Upgrade legacy Qwen paths without moving a key to another host.
local function upgradeQwen(speech)
    if not speech then return end
    local id = speech.preset
    if id ~= "qwen" and id ~= "qwen_live" then return end
    local route = routes[id]
    local old = id == "qwen" and "qwen3-asr-flash" or "qwen3-asr-flash-realtime"
    if not speech.model or speech.model == "" or speech.model == old then speech.model = route.model end
    local endpoint = speech.endpoint or ""
    if endpoint == "" then
        speech.endpoint = route.endpoint
        return
    end
    local origin, path = endpoint:match("^([^/]+//[^/]+)(/.*)$")
    local legacy = id == "qwen" and "/compatible-mode/v1/chat/completions" or "/api-ws/v1/realtime"
    if path == legacy and (origin:match("//dashscope%.aliyuncs%.com$") or origin:match("%.maas%.aliyuncs%.com$")) then
        speech.endpoint = origin .. route.endpoint:match("^[^/]+//[^/]+(/.*)$")
    end
end

-- Preserve the active account first. Never combine secrets from different
-- accounts. Recover a matching AppID for old sentence-only configurations.
function M.migrate(cfg)
    local current = cfg and cfg.asr
    if not current then return cfg end
    local profiles = current.profiles or {}
    -- Consolidate old model profiles once. Retire unused accounts so clearing
    -- the selected key cannot resurrect a different account on the next load.
    local bailianActive = M.key(current.preset) == "qwen"
    local chosen = bailianActive and current or profiles.qwen
    for _, item in ipairs(M.bailianModels) do
        local prior = profiles[item.key]
        if prior then
            if not chosen or (not bailianActive and (chosen.api_key or "") == "" and (prior.api_key or "") ~= "") then
                chosen = prior
            end
        end
    end
    for _, item in ipairs(M.bailianModels) do
        local prior = profiles[item.key]
        if prior and prior ~= chosen then profiles[item.key .. "_legacy"] = prior end
        profiles[item.key] = nil
    end
    upgradeQwen(chosen)
    if not bailianActive then profiles.qwen = chosen end
    local active = M.key(current.preset) == "tencent"
    local saved = active and current or profiles.tencent
    if not saved then
        for _, name in ipairs({"tencent_flash", "tencent_live"}) do
            if profiles[name] and (not saved or (saved.api_key or "") == "") then
                saved = profiles[name]
            end
        end
    end
    if not saved then return cfg end
    if saved.preset == "tencent_flash" then M.setTencentLive(saved, false) end
    for _, key in ipairs({"tencent_flash", "tencent_live", "tencent"}) do
        local other = profiles[key]
        if other and (saved.app_id or "") == "" and (saved.secret_id or "") ~= ""
            and other.secret_id == saved.secret_id and other.api_key == saved.api_key then
            saved.app_id = other.app_id
        end
    end
    if active and profiles.tencent then
        -- A previous sentence account may differ from the active Flash/live
        -- account. Keep the old fields intact when the active profile changes.
        profiles.tencent_sentence_legacy = profiles.tencent
        profiles.tencent = nil
    elseif not active and not profiles.tencent then
        profiles.tencent = saved
        if saved == profiles.tencent_flash then profiles.tencent_flash = nil
        elseif saved == profiles.tencent_live then profiles.tencent_live = nil end
    end
    return cfg
end

function M.find(id)
    return routes[id] or routes[M.key(id)] or routes.siliconflow
end

-- Public console URLs only. No account data, keys or configured URLs in QR codes.
local consoles = {
    doubao = "https://console.volcengine.com/speech/app",
    qwen = "https://bailian.console.aliyun.com/cn-beijing/costing-balance/free-quota",
    tencent = "https://console.cloud.tencent.com/asr",
    xfyun = "https://console.xfyun.cn/",
    siliconflow = "https://cloud.siliconflow.cn/",
}

-- Published allowances are not account balances. Never subtract local audio
-- from them: a key can be shared, expired, or billed in different units.
function M.quota(speech)
    local id = speech.preset or "siliconflow"
    local key, route = M.key(id), M.find(id)
    local info = { title = route.full .. " · 额度说明", url = consoles[key] }
    local endpoint = speech.endpoint or ""
    local workspace = key == "qwen" and endpoint:gsub("//ws%-[%w%-]+%.cn%-beijing%.maas%.aliyuncs%.com/", "//dashscope.aliyuncs.com/")
    if key == "custom" or not info.url or (endpoint ~= "" and endpoint ~= route.endpoint and workspace ~= route.endpoint) then
        info.url = nil
        info.text = "请到实际提供语音接口的平台查看剩余额度和计费规则。自定义接口没有统一的额度查询方式。"
    elseif key == "qwen" then
        local allowance = (id=="qwen" or id=="qwen_live") and "100 万 Token，90 天有效"
            or id=="paraformer" and "每月 10 小时，当月有效" or "10 小时，90 天有效"
        info.text = route.label .. "\n北京地域免费额度规则为" .. allowance .. "。\n各模型单独计算。请在百炼「免费额度」搜索下方模型 ID，核对实际余量、到期日和「用完即停」开关。手机端若无法查看，请用电脑登录。"
        info.detail = route.model
    elseif key == "tencent" then
        local rule = id == "tencent_live" and "实时识别每月免费 5 小时。"
            or "60 秒内用一句话识别，每月免费 5,000 次。超过 60 秒用极速版，每月免费 5 小时。"
        info.text = rule .. "\n各接口分开计量。请在语音识别控制台的「资源包管理」查看余量。开启后付费后，资源包用完可能产生费用。"
    elseif key == "doubao" then
        info.text = "在豆包语音控制台选择对应项目，在「开通管理」查看试用余量，在「我的资源」查看资源包余量。\n可开启资源包余额预警。额度用完可能转为后付费。"
    elseif key == "xfyun" then
        info.text = "新应用的语音听写默认每天可测试 500 次。\n在讯飞控制台选择对应应用，打开「语音听写（流式版）」查看实际用量和授权有效期。"
    elseif key == "siliconflow" then
        local standard = not speech.model or speech.model == "" or speech.model == route.model
        info.text = (standard and "官方价格页将 SenseVoiceSmall 列为免费模型。" or "当前模型的价格请以硅基流动价格页为准。")
            .. "\n账户余额和模型免费额度分开计算。请在控制台核对账单和余额。"
    end
    return info
end

function M.select(cfg, id)
    local current = M.migrate(cfg).asr or {}
    local old = M.key(current.preset)
    if id == old then return end
    local profiles = current.profiles or {}
    local snapshot = {}
    for k,v in pairs(current) do
        if k ~= "profiles" then snapshot[k] = v end
    end
    profiles[old] = snapshot
    local p = M.find(id)
    local next_asr = profiles[id] or {
        preset = id, endpoint = p.endpoint, model = p.model, language = "zh",
        api_key = "", app_id = "", secret_id = "", upload_url = "", prompt = "",
        proxy_url = "", timeout_s = id == "doubao_file" and 60 or 18,
    }
    if not next_asr.preset or M.key(next_asr.preset) ~= id then next_asr.preset = id end
    profiles[id] = nil
    next_asr.profiles = profiles
    cfg.asr = next_asr
end

-- Editing the destination must not forward a previously saved key to
-- another host. Keep it when only the model or path changes.
function M.setEndpoint(speech, endpoint)
    local function origin(url)
        return (url or ""):match("^([^/]+//[^/?#]+)")
    end
    local old = origin(speech.endpoint)
    if old and old:lower() ~= (origin(endpoint) or ""):lower() then
        speech.api_key = ""
    end
    speech.endpoint = endpoint
end

function M.setBailianModel(speech, id)
    local route = routes[id]
    if not route or not route.label or M.key(speech.preset) ~= "qwen" or id == speech.preset then return end
    -- HTTPS and WSS share one official account. Never carry a third-party
    -- gateway key back to DashScope when resetting to the new model URL.
    local old = speech.endpoint or ""
    local workspace = old:match("^[^/]+//(ws%-[%w%-]+%.cn%-beijing%.maas%.aliyuncs%.com)/")
    if workspace then
        speech.endpoint = route.endpoint:gsub("dashscope%.aliyuncs%.com", workspace)
    elseif old ~= "" and old ~= M.find(speech.preset).endpoint then
        M.setEndpoint(speech, route.endpoint)
    else
        speech.endpoint = route.endpoint
    end
    speech.preset, speech.model = id, route.model
end

-- Each entry specifies the config field, display name and input hint.
function M.credentials(id)
    local app = { "app_id", "AppID", "应用 ID" }
    if M.key(id) == "tencent" then
        local fields = {
            { "secret_id", "SecretId", "腾讯云 SecretId", true },
            { "api_key", "SecretKey", "腾讯云 SecretKey", true },
        }
        table.insert(fields, 1, app)
        return fields
    elseif id == "xfyun" then
        -- Match the WebSocket console order while keeping existing storage keys.
        return { { "app_id", "APPID", "讯飞 APPID" },
            { "api_key", "APISecret", "讯飞 APISecret", true },
            { "secret_id", "APIKey", "讯飞 APIKey", true } }
    elseif id == "wechat" then
        return { { "app_id", "AppID", "使用 access_token 时留空" },
            { "api_key", "AppSecret 或 access_token", "填了 AppID 请用 AppSecret", true } }
    end
    return { { "api_key", "API Key", id == "custom" and "本地服务可留空" or "填写语音服务的 API Key", true } }
end

function M.parameters(id)
    local p = M.find(id)
    local fields = {}
    local function add(name, label, hint, secret)
        fields[#fields+1] = { name, label, hint, secret }
    end
    if id ~= "wechat" and id ~= "xfyun" and M.key(id) ~= "qwen" then
        add("model", (id=="doubao" or id=="doubao_file") and "资源 ID" or "模型 ID", p.model)
    end
    if id == "custom" or M.key(id) == "qwen" then
        add("endpoint", "接口 URL", id=="custom" and "https://.../v1/audio/transcriptions" or p.endpoint)
    end
    if id=="custom" then add("api_key","API Key","本地服务可留空",true) end
    if id=="doubao_file" then
        add("upload_url", "录音中转 URL", "自备 HTTPS 服务，上传 WAV 后返回 url", true)
    elseif id=="doubao" then
        add("prompt", "热词", "多个词用逗号分隔")
    elseif not id:find("^tencent") then
        add("language", "识别语言", (id=="wechat" or id=="xfyun") and "zh / en" or "zh / en / auto")
        if id=="custom" or id=="qwen" or id=="qwen3" then add("prompt","提示词","选填，如书名、人名") end
    end
    add("timeout_s", "等待结果（秒）", "1 至 150")
    return fields
end

return M
