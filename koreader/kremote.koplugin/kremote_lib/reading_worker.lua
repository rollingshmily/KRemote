-- Copyright (c) 2026 rollingshmily
-- SPDX-License-Identifier: AGPL-3.0-only
-- One request per child process. The UI only reads bytes already available.
-- Neither credentials nor excerpts go into shell arguments or temporary files.
local ffi = require("ffi")
local util = require("ffi/util")
local UIManager = require("ui/uimanager")
local C = ffi.C
ffi.cdef[[int dup2(int, int);]]

local Worker = {}
Worker.__index = Worker

function Worker.start(command, data, id, decode, timeout)
    -- Flush before fork so popen cannot replay buffered UI logs into the JSON pipe.
    io.stdout:flush()
    local pid, fd = util.runInSubProcess(function(_, out)
        io.stdout:flush()
        if C.dup2(out, 1) < 0 then return end
        if out ~= 1 then C.close(out) end
        local input = io.popen(command, "w")
        if input then
            input:write(data)
            input:close()
        end
    end, true)
    if not pid then return nil, "无法启动阅读 AI，请重试" end
    return setmetatable({
        pid = pid, fd = fd, id = id, decode = decode, tail = "",
        buffer = ffi.new("char[8192]"), deadline = os.time() + (timeout or 135),
    }, Worker)
end

function Worker:close()
    if not self.fd then return end
    C.close(self.fd)
    self.fd = nil
    if self.done then return end
    local pid = self.pid
    util.terminateSubProcess(pid)
    local function reap()
        if not util.isSubProcessDone(pid) then UIManager:scheduleIn(0.2, reap) end
    end
    reap()
end

function Worker:poll()
    local function failed(message)
        self:close()
        if self.id == "lan-input" then message = "远程输入已停止，请检查插件版本和 Wi-Fi 后重试" end
        return { request_id = self.id, state = "error", error = message }
    end
    if os.time() > self.deadline then return failed("等待回答超时，请检查网络后重试") end
    self.done = self.done or util.isSubProcessDone(self.pid)
    local bytes = util.getNonBlockingReadSize(self.fd)
    if not bytes then return failed("无法读取 AI 回答") end
    if bytes == 0 and not self.done then return end
    local chunks = { self.tail }
    while bytes > 0 do
        local n = tonumber(C.read(self.fd, self.buffer, math.min(8192, bytes)))
        if n <= 0 then return failed("AI 回答中断") end
        chunks[#chunks+1] = ffi.string(self.buffer, n)
        bytes = bytes - n
    end
    local stream = table.concat(chunks)
    local last = stream:find("\n", 1, true) and stream:match(".*()\n")
    if last then
        self.tail = stream:sub(last+1)
        -- Each NDJSON line is a full snapshot. Paint only the newest one.
        local ok, event = self.decode(stream:sub(1, last-1):match("[^\n]+$") or "")
        if not ok or type(event) ~= "table" then return failed("无法解析 AI 回答") end
        event.request_id = self.id
        if event.state ~= "streaming" then self:close() end
        return event
    end
    self.tail = stream
    if self.done then return failed("阅读 AI 未正常启动，请检查插件是否安装完整") end
end

return Worker
