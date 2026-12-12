-- KRemote 墨水屏防残影智能刷新策略（移植自 Weink Refresh 策略）
--
-- 日常交互一律采用局部 "ui" 刷新，面板关闭或达到累计阈值时才发 "flashui"（尊重系统 avoid_flashing_ui），
-- 严格保留 "full" 给用户手动点击「全刷清残影」。

local UIManager = require("ui/uimanager")

local Refresh = {}

Refresh.MODES = {
    smart = true,
    low = true,
    always = true,
    never = true,
}

local THRESHOLDS = {
    smart = 6,
    low = 12,
    always = 1,
    never = math.huge,
}

local state = {
    mode = "smart",
    debt = 0,
    flashed_in_tick = false,
}

local function clear_tick_guard()
    state.flashed_in_tick = false
end

local function arm_tick_guard()
    if type(UIManager) == "table" and type(UIManager.scheduleIn) == "function" then
        if not state.flashed_in_tick then
            state.flashed_in_tick = true
            UIManager:scheduleIn(0.1, clear_tick_guard)
        end
    end
end

local function step_weight(opts)
    if opts and (opts.weight == "heavy" or opts.from_weight == "heavy" or opts.to_weight == "heavy") then
        return 2
    end
    return 1
end

function Refresh.configure(mode)
    if type(mode) == "string" and Refresh.MODES[mode] then
        state.mode = mode
    else
        state.mode = "smart"
    end
    return state.mode
end

function Refresh.reset()
    state.debt = 0
    state.flashed_in_tick = false
end

function Refresh.next_mode(opts)
    opts = opts or {}
    local mode = state.mode
    if mode == "never" then
        return "ui"
    end

    if opts.exit_plugin then
        local should_clear = (mode == "always")
            or (mode == "smart" and (state.debt >= 2 or opts.from_weight == "heavy"))
            or (mode == "low" and state.debt >= 4)
        state.debt = 0
        if should_clear and not state.flashed_in_tick then
            arm_tick_guard()
            return "flashui"
        end
        return "ui"
    end

    state.debt = state.debt + step_weight(opts)
    local threshold = THRESHOLDS[mode] or THRESHOLDS.smart
    if state.debt >= threshold then
        state.debt = 0
        if not state.flashed_in_tick then
            arm_tick_guard()
            return "flashui"
        end
    end
    return "ui"
end

function Refresh.on_show(widget, opts)
    if not widget then
        return "ui"
    end
    local mode = Refresh.next_mode(opts)
    local owner = (opts and opts.target) or widget
    UIManager:setDirty(owner, function()
        return mode, widget.dimen
    end)
    return mode
end

function Refresh.on_close(widget, opts)
    opts = opts or {}
    local mode = Refresh.next_mode(opts)
    local region = opts.region or (widget and widget.dimen) or nil
    if region then
        UIManager:setDirty(nil, function()
            return mode, region
        end)
    else
        UIManager:setDirty("all", mode)
    end
    return mode
end

function Refresh.on_tab_switch(widget, changed)
    if not widget then
        return "ui"
    end
    local mode = "ui"
    if changed then
        mode = Refresh.next_mode({ weight = "light" })
    end
    UIManager:setDirty(widget, function()
        return mode, widget.dimen
    end)
    return mode
end

function Refresh.on_close_floating(area, fallback_dimen)
    local has_bounded_area = type(area) == "table"
        and type(area.w) == "number" and area.w > 0
        and type(area.h) == "number" and area.h > 0
    local region = has_bounded_area and area or fallback_dimen
    if region then
        UIManager:setDirty(nil, function()
            return "ui", region
        end)
    else
        UIManager:setDirty("all", "ui")
    end
    return "ui"
end

function Refresh.manual_full()
    state.debt = 0
    arm_tick_guard()
    UIManager:setDirty("all", "full")
    return "full"
end

return Refresh
