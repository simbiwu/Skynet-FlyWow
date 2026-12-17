--- FlyWow 模块间复用的通用基础操作。
--- elapsed_ticks 返回两个 skynet.now() 读数的 tick 差，elapsed_ms 将这个差值换算为毫秒。
--- timeout_call 在当前 Service 协程中发起一次有等待期限的 Skynet RPC。
local flywow_result = require "flywow_result"
local M = {}

local MILLISECONDS_PER_TICK = 10 -- Skynet 时钟每递增一个 tick 经过 10ms；换算精度因此为 10ms。

local MAX_TIMEOUT_MS = 0x7fffffff * MILLISECONDS_PER_TICK -- Skynet TIMEOUT 以有符号 int 接收 tick。

--- 计算同一 Skynet 时钟先后两次读数之间经过的 tick 数。
---@param started_tick integer 操作开始时保存的 skynet.now() 读数，单位为 10ms tick。
---@param current_tick integer 本次检查读取的 skynet.now() 读数，单位为 10ms tick。
---@return integer 两次读数相减得到的 tick 数。
function M.elapsed_ticks(started_tick, current_tick)
    return current_tick - started_tick
end

--- 将同一 Skynet 时钟先后两次读数的 tick 差换算成毫秒；每 tick 为 10ms。
---@param started_tick integer 操作开始时保存的 skynet.now() 读数，单位为 10ms tick。
---@param current_tick integer 本次检查读取的 skynet.now() 读数，单位为 10ms tick。
---@return integer 两次读数之间的毫秒数，以 10ms 为步长。
function M.elapsed_ms(started_tick, current_tick)
    local elapsed_ticks = M.elapsed_ticks(started_tick, current_tick) -- 两次时钟读数之间经过的 tick 数。
    return elapsed_ticks * MILLISECONDS_PER_TICK
end

--- 读取 Skynet 的单调时钟，供 FlyWow 各模块以毫秒计算时长或截止时间。
---@return integer 当前单调毫秒读数，每 10ms 更新一次。
function M.now_ms()
    return require("skynet").now() * MILLISECONDS_PER_TICK
end

--- 用 Skynet 自带的单次请求等待回复。协议查找、打包或投递可能抛错，由 timeout_call 转换。
---@param timeout_ticks integer 已换算的正整数 tick 数。
---@param request table 按地址、协议、实参顺序打包，n 保留末尾的 nil。
---@return FlyWowResult<table> 成功时直接交出 Skynet 打包的回复，失败区分投递、远端错误和超时。
local function wait_for_reply(timeout_ticks, request)
    local skynet = require "skynet"

    -- Lua 5.4 的泛型 for 在返回和迭代结束时都会关闭请求，迟到的回复由 Skynet 丢弃。
    for _, reply in skynet.request(request):select(timeout_ticks) do
        if reply == nil then
            return flywow_result.failure("CALL_SEND_FAILED", "Skynet rejected the request")
        end
        if reply == false then
            return flywow_result.failure("CALL_REMOTE_ERROR", "Skynet reported a remote call error")
        end
        return flywow_result.success(reply)
    end

    return flywow_result.failure("CALL_TIMEOUT", "Skynet call timed out")
end

--- 发起一次 Skynet RPC 并让出当前协程。超时只结束本地等待，对端仍可能提交副作用，不自动重试。
--- 成功只表示收到回复；业务结果由调用方判断。用 table.unpack(result.value, 1, result.value.n) 还原多返回值。
---@param timeout_ms integer 等待毫秒数，范围 1 至 21474836470，向上取整到 10ms tick，实际恢复受调度影响。
---@param address integer|string Skynet Service handle 或服务名。
---@param protocol string 支持打包和解包的 Skynet 协议名，例如 lua。
---@param ... any 按协议传给目标 Service 的参数。
---@return FlyWowResult<table> 成功 value 含 n 和按顺序排列的回复值；失败按 code 区分期限无效、调用异常、投递失败、远端错误和超时。
function M.timeout_call(timeout_ms, address, protocol, ...)
    if math.type(timeout_ms) ~= "integer" or timeout_ms < 1 or timeout_ms > MAX_TIMEOUT_MS then
        return flywow_result.failure("CALL_TIMEOUT_INVALID", "timeout_ms must be an integer in [1, 21474836470]")
    end

    -- 向上取整避免截断不足一个 tick 的余量。只有 Skynet 调用边界需要捕获异常。
    local timeout_ticks = (timeout_ms + MILLISECONDS_PER_TICK - 1) // MILLISECONDS_PER_TICK
    local ok, result = pcall(wait_for_reply, timeout_ticks, table.pack(address, protocol, ...))
    if not ok then
        return flywow_result.failure("CALL_FAILED", tostring(result))
    end
    return result
end

return M
