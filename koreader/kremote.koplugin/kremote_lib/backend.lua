local http = require("socket.http")
local ltn12 = require("ltn12")

local ok_ds, DataStorage = pcall(require, "datastorage")
if not ok_ds then DataStorage = nil end

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then
    ok_lfs, lfs = pcall(require, "lfs")
    if not ok_lfs then lfs = nil end
end

local ok_json, json = pcall(require, "rapidjson")
if not ok_json then
    ok_json, json = pcall(require, "json")
    if not ok_json then
        json = nil
    end
end

local worker_ok, Worker = pcall(require, "kremote_lib/reading_worker")

local Backend = {}
Backend.__index = Backend

Backend.VERSION = "v1.0.5"
Backend.API_BASE = "http://127.0.0.1:8765"
Backend.DEFAULT_PID_FILE = "/tmp/kremote_run/kremote.pid"

local function detectPluginDir()
    local source = debug.getinfo(1, "S").source or ""
    if source:sub(1, 1) == "@" then
        local path = source:sub(2)
        local dir = path:match("^(.*)/kremote_lib/[^/]+$")
        if dir and dir ~= "" then
            return dir
        end
    end
    return "/mnt/us/koreader/plugins/kremote.koplugin"
end

local function shellQuote(s)
    return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local s = f:read("*a")
    f:close()
    return s
end

local function fileExists(path)
    if not path or path == "" then
        return false
    end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function ensureDir(dir)
    if not dir or dir == "" then
        return false
    end
    if lfs and type(lfs.attributes) == "function" then
        if lfs.attributes(dir, "mode") == "directory" then
            return true
        end
        if type(lfs.mkdir) == "function" then
            -- 逐级创建，兼容父目录尚未存在的情况
            local cur = dir:sub(1, 1) == "/" and "/" or ""
            for seg in dir:gmatch("[^/]+") do
                cur = (cur == "" or cur == "/") and (cur .. seg) or (cur .. "/" .. seg)
                if lfs.attributes(cur, "mode") ~= "directory" then
                    pcall(lfs.mkdir, cur)
                end
            end
            if lfs.attributes(dir, "mode") == "directory" then
                return true
            end
        end
    end
    local ok = os.execute("mkdir -p " .. shellQuote(dir) .. " >/dev/null 2>&1")
    return ok == true or ok == 0
end

local function isLegacyPluginRuntimeDir(dir)
    if type(dir) ~= "string" or dir == "" then
        return false
    end
    return dir:gsub("\\", "/"):find("kremote%.koplugin/runtime", 1) ~= nil
end

local function detectDataDir(plugin_dir)
    if DataStorage and type(DataStorage.getSettingsDir) == "function" then
        local ok, sdir = pcall(DataStorage.getSettingsDir, DataStorage)
        if ok and type(sdir) == "string" and sdir ~= "" then
            return sdir:gsub("/+$", "") .. "/kremote"
        end
    end
    if type(plugin_dir) == "string" and plugin_dir ~= "" then
        local ko_root = plugin_dir:gsub("/+$", ""):match("^(.*)/plugins/[^/]+$")
        if ko_root and ko_root ~= "" then
            return ko_root .. "/settings/kremote"
        end
    end
    return "/mnt/us/koreader/settings/kremote"
end

local function writeFile(path, content)
    local parent = type(path) == "string" and path:match("^(.*)/[^/]+$") or nil
    if parent and parent ~= "" then
        ensureDir(parent)
    end
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then
        -- 兜底直接写目标文件
        local f2, err2 = io.open(path, "wb")
        if not f2 then
            return false, err2 or err
        end
        f2:write(content)
        f2:close()
        return true
    end
    f:write(content)
    f:close()
    local ok_ren = os.rename(tmp, path)
    if not ok_ren then
        os.remove(tmp)
        local f2, err2 = io.open(path, "wb")
        if not f2 then
            return false, err2 or "重命名配置文件失败"
        end
        f2:write(content)
        f2:close()
    end
    return true
end

-- 将旧版存放在插件内部 runtime/ 下的用户数据无损按字节迁移到外置 settings/kremote/
-- （幂等、绝不覆盖外置目录已有更新数据、不改写 JSON 数组格式；旧 data_dir 字段由 Go LoadConfig 与 Lua loadLocalConfig 自动修正）
local function migrateLegacyData(legacy_dir, data_dir)
    if not legacy_dir or not data_dir or legacy_dir == data_dir then
        return false
    end
    local migrated_any = false
    local files = { "config.json", "pairing_keys.json", "gatt_cache.json", "kremote.log" }
    for _, fname in ipairs(files) do
        local src = legacy_dir .. "/" .. fname
        local dst = data_dir .. "/" .. fname
        if not fileExists(dst) and fileExists(src) then
            local raw = readFile(src)
            if raw and raw ~= "" then
                ensureDir(data_dir)
                if writeFile(dst, raw) then
                    migrated_any = true
                end
            end
        end
    end
    return migrated_any
end

-- KOReader's rapidjson decodes JSON `null` into `rapidjson.null` (lightuserdata),
-- which is truthy in Lua and crashes `#`, `ipairs`, and `..` concatenation.
-- Recursively strip any userdata/cdata/json.null into plain Lua `nil`.
local function cleanJsonValue(v)
    local tv = type(v)
    if tv == "userdata" or tv == "cdata" or (json and json.null ~= nil and v == json.null) then
        return nil
    end
    if tv == "table" then
        for k, child in pairs(v) do
            local cleaned = cleanJsonValue(child)
            if cleaned == nil then
                v[k] = nil
            else
                v[k] = cleaned
            end
        end
    end
    return v
end

local function safeJsonDecode(raw)
    if not json or type(json.decode) ~= "function" or type(raw) ~= "string" or raw == "" then
        return false, nil
    end
    local ok, val = pcall(json.decode, raw)
    if not ok then
        return false, nil
    end
    return true, cleanJsonValue(val)
end

Backend.cleanJsonValue = cleanJsonValue
Backend.safeJsonDecode = safeJsonDecode

function Backend.maskKey(key)
    if type(key) ~= "string" or key == "" then
        return ""
    end
    if #key <= 8 then
        return string.rep("•", #key)
    end
    return key:sub(1, 5) .. "••••" .. key:sub(-4)
end

function Backend:new(opts)
    opts = opts or {}
    local dir = opts.plugin_dir or detectPluginDir()
    local data_dir = opts.data_dir or detectDataDir(dir)
    local legacy_runtime_dir = dir .. "/runtime"
    ensureDir(data_dir)
    migrateLegacyData(legacy_runtime_dir, data_dir)
    return setmetatable({
        plugin_dir = dir,
        data_dir = data_dir,
        legacy_runtime_dir = legacy_runtime_dir,
        ctl_script = dir .. "/runtime/kremote_ctl.sh",
        src_bin_path = dir .. "/runtime/bin/kremote",
        run_bin_path = "/tmp/kremote_run/kremote",
        config_path = data_dir .. "/config.json",
        legacy_config_path = legacy_runtime_dir .. "/config.json",
        default_config_path = legacy_runtime_dir .. "/config.default.json",
        log_path = "/tmp/kremote_run/kremote.log",
        err_log_path = "/tmp/kremote_run/kremote.err.log",
        persisted_log_path = data_dir .. "/kremote.log",
        legacy_log_path = legacy_runtime_dir .. "/kremote.log",
        update_config_path = data_dir .. "/update.json",
        pid_file = Backend.DEFAULT_PID_FILE,
    }, Backend)
end

local function fileSize(path)
    if not path then
        return nil
    end
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local sz = f:seek("end")
    f:close()
    return sz
end

function Backend:needsBinaryUpgrade()
    local src_sz = fileSize(self.src_bin_path)
    local run_sz = fileSize(self.run_bin_path)
    if src_sz ~= nil and run_sz ~= nil and src_sz ~= run_sz then
        return true
    end
    local st = self:getStatus()
    if type(st) == "table" and type(st.version) == "string" and st.version ~= "" and st.version ~= Backend.VERSION then
        return true
    end
    return false, type(st) == "table" and st.suspended == true
end

Backend.UPDATE_SOURCES = {
    { id = "auto", label = "自动加速（推荐 · 多镜像智能回退）", short = "自动加速" },
    { id = "edgeone", label = "EdgeOne 国内加速 (edgeone.gh-proxy.org)", short = "EdgeOne 加速" },
    { id = "ghproxy_org", label = "GHProxy 主线加速 (gh-proxy.org)", short = "GHProxy 主线" },
    { id = "hk_ghproxy", label = "GHProxy 香港加速 (hk.gh-proxy.org)", short = "GHProxy 香港" },
    { id = "ghproxy_com", label = "GHProxy 备用加速 (gh-proxy.com)", short = "GHProxy 备用" },
    { id = "monlor", label = "Monlor 镜像加速 (gh.monlor.com)", short = "Monlor 镜像" },
    { id = "wget_la", label = "Wget.la 镜像加速 (wget.la)", short = "Wget.la 镜像" },
    { id = "custom", label = "自定义 HTTPS 加速站…", short = "自定义加速" },
    { id = "direct", label = "仅 GitHub 官方直连", short = "官方直连" },
}

local function trimStr(s)
    return type(s) == "string" and (s:gsub("^%s+", ""):gsub("%s+$", "")) or ""
end

function Backend.normalizeCustomMirror(raw)
    local s = trimStr(raw)
    if s == "" then
        return nil, "请输入自定义加速站地址"
    end
    if not s:find("://", 1, true) then
        s = "https://" .. s
    end
    local scheme, rest = s:match("^([a-zA-Z][a-zA-Z0-9+.-]*)://(.+)$")
    if not scheme or scheme:lower() ~= "https" then
        return nil, "自定义加速站必须使用 https://"
    end
    if rest:find("[?#%s]") or rest:find("@", 1, true) then
        return nil, "加速站地址不能包含查询参数、空格或账号密码"
    end
    local host = rest:match("^([^/]+)")
    if not host or host == "" or not host:find(".", 1, true) then
        return nil, "请输入有效的加速站域名（如 https://gh-proxy.org/）"
    end
    local normalized = "https://" .. rest
    if normalized:sub(-1) ~= "/" then
        normalized = normalized .. "/"
    end
    return normalized, nil
end

function Backend.validateUpdateProxy(raw)
    local s = trimStr(raw)
    if s == "" then
        return "", nil
    end
    local scheme, rest = s:match("^([a-zA-Z][a-zA-Z0-9+.-]*)://(.+)$")
    scheme = scheme and scheme:lower() or ""
    if scheme ~= "http" and scheme ~= "https" and scheme ~= "socks5" and scheme ~= "socks5h" then
        return nil, "代理地址需以 http://、https:// 或 socks5:// 开头"
    end
    if not rest or rest == "" or rest:find("%s") then
        return nil, "代理地址格式无效"
    end
    return scheme .. "://" .. rest, nil
end

local function escapeJsonStr(s)
    return (tostring(s or "")
        :gsub("\\", "\\\\")
        :gsub('"', '\\"')
        :gsub("\n", "\\n")
        :gsub("\r", "\\r")
        :gsub("\t", "\\t"))
end

function Backend:getUpdateConfig()
    local path = self.update_config_path or (self.data_dir and (self.data_dir .. "/update.json"))
    local raw = path and readFile(path) or nil
    local cfg = { source = "auto", custom_mirror = "", proxy_url = "" }
    if raw and raw ~= "" then
        local ok, parsed = safeJsonDecode(raw)
        if not (ok and type(parsed) == "table" and (parsed.source ~= nil or parsed.custom_mirror ~= nil or parsed.proxy_url ~= nil)) then
            parsed = {
                source = raw:match('"source"%s*:%s*"([^"\\]*)"'),
                custom_mirror = raw:match('"custom_mirror"%s*:%s*"([^"\\]*)"'),
                proxy_url = raw:match('"proxy_url"%s*:%s*"([^"\\]*)"'),
            }
        end
        if type(parsed.source) == "string" and trimStr(parsed.source) ~= "" then
            cfg.source = trimStr(parsed.source)
        end
        if type(parsed.custom_mirror) == "string" then
            cfg.custom_mirror = trimStr(parsed.custom_mirror)
        end
        if type(parsed.proxy_url) == "string" then
            cfg.proxy_url = trimStr(parsed.proxy_url)
        end
    end
    local known = false
    for _, item in ipairs(Backend.UPDATE_SOURCES) do
        if item.id == cfg.source then
            known = true
            break
        end
    end
    if not known then cfg.source = "auto" end
    if cfg.source == "custom" and cfg.custom_mirror == "" then
        cfg.source = "auto"
    end
    return cfg
end

function Backend:saveUpdateConfig(cfg)
    local path = self.update_config_path or (self.data_dir and (self.data_dir .. "/update.json"))
    if not path then
        return false, "找不到配置目录"
    end
    local clean = {
        source = trimStr(cfg and cfg.source) ~= "" and trimStr(cfg.source) or "auto",
        custom_mirror = trimStr(cfg and cfg.custom_mirror),
        proxy_url = trimStr(cfg and cfg.proxy_url),
    }
    local encoded = string.format(
        '{\n  "source": "%s",\n  "custom_mirror": "%s",\n  "proxy_url": "%s"\n}\n',
        escapeJsonStr(clean.source),
        escapeJsonStr(clean.custom_mirror),
        escapeJsonStr(clean.proxy_url)
    )
    return writeFile(path, encoded)
end

function Backend.isKProxyInstalled(self)
    if type(self) == "table" and self._kproxy_installed ~= nil then
        return self._kproxy_installed == true
    end
    local loader = package.loaded.pluginloader
    if type(loader) == "table" and (type(loader.enabled_plugins) == "table" or type(loader.disabled_plugins) == "table") then
        for _, list in ipairs({ loader.enabled_plugins, loader.disabled_plugins }) do
            if type(list) == "table" then
                for _, mod in ipairs(list) do
                    if type(mod) == "table" and (mod.name == "kproxy"
                            or (type(mod.fullname) == "string" and mod.fullname:lower() == "kproxy")
                            or (type(mod.path) == "string" and mod.path:find("kproxy%.koplugin") ~= nil)) then
                        return true
                    end
                end
            end
        end
        return false
    end
    local pdir = (type(self) == "table" and type(self.plugin_dir) == "string" and self.plugin_dir ~= "")
        and self.plugin_dir or detectPluginDir()
    local parent = pdir:gsub("/+$", ""):match("^(.*)/[^/]+$")
    if parent and (fileExists(parent .. "/kproxy.koplugin/main.lua") or fileExists(parent .. "/kproxy.koplugin/_meta.lua")) then
        return true
    end
    if DataStorage and type(DataStorage.getDataDir) == "function" then
        local ok, ddir = pcall(DataStorage.getDataDir, DataStorage)
        if ok and type(ddir) == "string" and ddir ~= "" then
            local kp = ddir:gsub("/+$", "") .. "/plugins/kproxy.koplugin"
            if fileExists(kp .. "/main.lua") or fileExists(kp .. "/_meta.lua") then
                return true
            end
        end
    end
    return false
end

function Backend:updateSourceLabel(cfg)
    cfg = type(cfg) == "table" and cfg or self:getUpdateConfig()
    local label = "自动加速"
    if cfg.source == "custom" and cfg.custom_mirror ~= "" then
        local host = cfg.custom_mirror:match("^https://([^/]+)") or cfg.custom_mirror
        label = "自定义 (" .. host .. ")"
    else
        for _, item in ipairs(Backend.UPDATE_SOURCES) do
            if item.id == cfg.source then
                label = item.short
                break
            end
        end
    end
    if Backend.isKProxyInstalled(self) and trimStr(cfg.proxy_url) ~= "" then
        label = label .. " + 代理"
    end
    return label
end

-- Never pass a GitHub token on the command line. The updater reads its own
-- optional, repository-scoped token from the external settings directory.
function Backend:updateCommand(mode, release)
    release = release or {}
    return table.concat({
        'tmp=$(mktemp /tmp/kremote-update.XXXXXX) || exit 1;',
        [[trap 'rm -f "$tmp"' EXIT;]],
        'cp', shellQuote(self.src_bin_path), '"$tmp" && chmod 700 "$tmp" && "$tmp"',
        '--update', shellQuote(mode), '--plugin-dir', shellQuote(self.plugin_dir),
        '--config', shellQuote(self.config_path), '--target', shellQuote(release.version or ""),
        '--digest', shellQuote(release.digest or ""),
    }, " ")
end

function Backend:runCtl(cmd)
    local env_prefix = "KREMOTE_DATA_DIR=" .. shellQuote(self.data_dir)
        .. " KREMOTE_CONFIG=" .. shellQuote(self.config_path) .. " "
    local full = env_prefix .. "sh " .. shellQuote(self.ctl_script) .. " " .. shellQuote(cmd) .. " 2>&1"
    local handle = io.popen(full)
    if not handle then
        return false, "无法执行控制脚本"
    end
    local out = handle:read("*a") or ""
    local ok, _, code = handle:close()
    local success = (ok == true or ok == 0 or code == 0)
    return success, (out:gsub("%s+$", ""))
end

-- 零子进程开销快速判断守护进程是否在运行（用于 KOReader 顶部菜单动态文本）
function Backend:isDaemonRunningFast()
    local pid_raw = readFile(self.pid_file)
    if pid_raw then
        local pid = pid_raw:match("^(%d+)")
        if pid then
            local cmdline = readFile("/proc/" .. pid .. "/cmdline")
            if cmdline and cmdline:find("kremote", 1, true) then
                return true, pid
            end
            -- On non-Linux (e.g. macOS headless test), /proc may not exist; fall back if pid_file exists
            if not cmdline and not readFile("/proc/uptime") then
                return self:isDaemonRunning()
            end
        end
    end
    return false, nil
end

function Backend:isDaemonRunning()
    local ok, out = self:runCtl("status")
    return ok and out:match("^running") ~= nil, out
end

function Backend:startDaemon()
    return self:runCtl("start")
end

function Backend:stopDaemon()
    return self:runCtl("stop")
end

function Backend:restartDaemon()
    return self:runCtl("restart")
end

function Backend:powerOffBTAsync()
    return self:runCtl("bt-off")
end

function Backend:restoreStockBTAsync()
    return self:runCtl("bt-restore")
end

function Backend:checkBT()
    local ok, out = self:runCtl("check-bt")
    local parsed = nil
    if out ~= "" then
        local dec_ok, val = safeJsonDecode(out)
        if dec_ok and type(val) == "table" then
            parsed = val
        end
    end
    return ok, out, parsed
end

local function pcall_http_request(req)
    local ok, r1, r2 = pcall(http.request, req)
    if not ok then
        return nil, tostring(r1)
    end
    return r1, r2
end

function Backend:request(method, path, body_tbl, timeout_sec)
    if not json then
        return nil, "JSON 模块不可用"
    end
    local prev_timeout = http.TIMEOUT
    local t = tonumber(timeout_sec) or Backend.MAX_UI_TIMEOUT
    if t > Backend.MAX_UI_TIMEOUT then
        t = Backend.MAX_UI_TIMEOUT
    end
    http.TIMEOUT = t

    local resp_chunks = {}
    local req_body = nil
    local headers = {}
    if body_tbl ~= nil then
        req_body = json.encode(body_tbl)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#req_body)
    end

    local source = req_body and ltn12.source.string(req_body) or nil
    local ok, status_code = pcall_http_request{
        url = self.API_BASE .. path,
        method = method,
        headers = headers,
        source = source,
        sink = ltn12.sink.table(resp_chunks),
    }
    http.TIMEOUT = prev_timeout

    if not ok then
        return nil, tostring(status_code or "连接守护进程失败")
    end
    local raw = table.concat(resp_chunks)
    local dec_ok, parsed = safeJsonDecode(raw)
    if not dec_ok or type(parsed) ~= "table" then
        return nil, "响应解析失败 (HTTP " .. tostring(status_code) .. ")"
    end
    if tonumber(status_code) and tonumber(status_code) >= 400 then
        local err_msg = type(parsed.error) == "string" and parsed.error or ("HTTP " .. tostring(status_code))
        return parsed, err_msg
    end
    return parsed, nil
end

-- KOReader is single-threaded: every HTTP call below runs on the UI thread, so all timeouts are
-- clamped well under one second. Long Bluetooth / ASR operations use `?async=1` (daemon returns
-- immediately) and the panel polls GET /status for busy_task / task_message / scan_results.
Backend.MAX_UI_TIMEOUT = 0.6

function Backend:getStatus()
    return self:request("GET", "/status", nil, 0.35)
end

function Backend:setSuspended(sleep)
    local result = self:request("POST", sleep and "/suspend" or "/resume", nil, 0.25)
    return result and result.ok == true
end

function Backend:scan(duration_ms)
    return self:request("POST", "/scan?async=1", { duration_ms = duration_ms or 5000 }, 0.6)
end

function Backend:pair(address, addr_type, name)
    return self:request("POST", "/pair?async=1", {
        address = address,
        addr_type = addr_type or 0,
        name = name or "",
    }, 0.6)
end

function Backend:connect(address, addr_type)
    return self:request("POST", "/connect?async=1", {
        address = address or "",
        addr_type = addr_type or 0,
    }, 0.6)
end

function Backend:disconnect()
    return self:request("POST", "/disconnect?async=1", {}, 0.6)
end

function Backend:forget(address)
    return self:request("POST", "/forget?async=1", { address = address or "" }, 0.6)
end

function Backend:cancelTask()
    return self:request("POST", "/cancel", {}, 0.6)
end

function Backend:loadLocalConfig()
    local raw = readFile(self.config_path)
        or (self.legacy_config_path and readFile(self.legacy_config_path))
        or readFile(self.default_config_path)
    if raw then
        local ok, parsed = safeJsonDecode(raw)
        if ok and type(parsed) == "table" then
            if not parsed.data_dir or parsed.data_dir == "" or isLegacyPluginRuntimeDir(parsed.data_dir) then
                parsed.data_dir = self.data_dir
            end
            return require("kremote_lib/asr_profiles").migrate(parsed)
        end
    end
    return {
        voice_mode = "smart_toggle",
        voice_gain_db = 6.0,
        asr = {
            preset = "siliconflow",
            endpoint = "https://api.siliconflow.cn/v1/audio/transcriptions",
            api_key = "",
            model = "FunAudioLLM/SenseVoiceSmall",
            language = "zh",
            prompt = "",
            proxy_url = "",
        },
        ai = {
            preset = "siliconflow",
            handler = "openai",
            endpoint = "https://api.siliconflow.cn/v1/chat/completions",
            api_key = "",
            model = "Qwen/Qwen2.5-7B-Instruct",
            proxy_url = "",
            temperature = 0.7,
            max_tokens = 4096,
            stream = true,
            profiles = {},
        },
        key_map = {},
    }
end

function Backend:saveLocalConfig(cfg)
    if not json then
        return false, "JSON 模块不可用"
    end
    if type(cfg) == "table" and self.data_dir and self.data_dir ~= "" then
        if not cfg.data_dir or cfg.data_dir == "" or isLegacyPluginRuntimeDir(cfg.data_dir) then
            cfg.data_dir = self.data_dir
        end
    end
    local encoded = json.encode(cfg)
    return writeFile(self.config_path, encoded)
end

function Backend:getConfig()
    if not self:isDaemonRunningFast() then return self:loadLocalConfig() end
    local cfg, err = self:request("GET", "/config", nil, 0.4)
    if cfg then
        return require("kremote_lib/asr_profiles").migrate(cfg), nil
    end
    return self:loadLocalConfig(), err
end

function Backend:saveConfig(cfg)
    local running = self:isDaemonRunningFast()
    if running then
        local res, err = self:request("POST", "/config", cfg, 0.6)
        if res then
            return res, nil
        end
        return nil, err
    end
    local ok, err = self:saveLocalConfig(cfg)
    if ok then
        return { ok = true, config = cfg }, nil
    end
    return nil, err
end

function Backend:testASR()
    return self:request("POST", "/test/asr?async=1", {}, 0.6)
end

function Backend:testAI()
    return self:request("POST", "/test/ai?async=1", {}, 0.6)
end

-- The LAN worker runs independently of the Bluetooth daemon. Keep a
-- bounded, separate log even when that daemon has never been started.
function Backend:logRemoteInput(stage)
    if not self.data_dir then return end
    local path = self.data_dir .. "/lan-input.log"
    local file = io.open(path, (fileSize(path) or 0) > 32768 and "wb" or "ab")
    if not file then return end
    file:write(os.date("[LAN] %Y/%m/%d %H:%M:%S "), stage, "\n")
    file:close()
end

function Backend:startRemoteInput(options)
    if not worker_ok then return nil, "KOReader 缺少后台任务支持" end
    local ok, worker = pcall(function()
        local env = self.data_dir and ("KREMOTE_DATA_DIR=" .. shellQuote(self.data_dir) .. " ") or ""
        return Worker.start(env .. "exec sh " .. shellQuote(self.ctl_script) .. " lan-input",
            json.encode(options), "lan-input", safeJsonDecode, 310)
    end)
    if not ok or not worker then return nil, "无法启动远程输入，请检查插件安装" end
    return worker
end

function Backend:startAIChat(req_tbl)
    if self.reading_worker then self:cancelAIChat() end
    if self:isDaemonRunningFast() then
        return self:request("POST", "/ai/chat", req_tbl or {}, 0.6)
    end
    local ok, worker, err = pcall(function()
        if not worker_ok then return nil, "KOReader 缺少后台任务支持，请更新 KOReader" end
        return Worker.start("exec sh " .. shellQuote(self.ctl_script) .. " ai-stdio",
            json.encode(req_tbl), req_tbl.request_id, safeJsonDecode)
    end)
    if not ok then return nil, "阅读 AI 启动失败，请检查 KOReader 版本和安装包" end
    if not worker then return nil, err end
    self.reading_worker = worker
    return { ok = true, request_id = req_tbl.request_id }
end

function Backend:cancelAIChat()
    if self.reading_worker then
        self.reading_worker:close()
        self.reading_worker = nil
        return { ok = true }
    end
    return self:request("POST", "/ai/cancel", {}, 0.5)
end

function Backend:getAIStatus()
    if self.reading_worker then
        local event = self.reading_worker:poll()
        if event and event.state ~= "streaming" then self.reading_worker = nil end
        return event
    end
    return self:request("GET", "/ai/status", nil, 0.35)
end

function Backend:serviceLogs()
    local data, err = self:request("GET", "/logs", nil, 0.5)
    if data and type(data.lines) == "table" then
        return table.concat(data.lines, "\n")
    end
    for _, p in ipairs({ self.log_path, self.err_log_path, self.persisted_log_path, self.legacy_log_path }) do
        local content = p and readFile(p) or nil
        if content and content ~= "" then
            if #content > 8000 then
                content = content:sub(-8000):gsub("^[^\n]*\n", "")
            end
            return content
        end
    end
    return err or "暂无运行日志"
end

function Backend:getLogs()
    local main = self:serviceLogs()
    local lan = self.data_dir and readFile(self.data_dir .. "/lan-input.log")
    if not lan or lan == "" then return main end
    if #lan > 4000 then lan = lan:sub(-4000):gsub("^[^\n]*\n","") end
    return "远程输入诊断\n" .. lan .. "\n其他运行日志\n" .. (main or "")
end

return Backend
