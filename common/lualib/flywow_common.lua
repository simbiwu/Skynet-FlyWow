-- Skynet 服务常用的计时、延迟执行和限时调用工具。
-- skynet.now() 和 later 使用 tick，now_ms() 和 timeout_call 使用毫秒。1 tick 等于 10 毫秒。

-- 在模块加载时取得 skynet，避免每次读时钟或注册定时器都调用 require 查找已加载的模块。
local skynet = require "skynet"
local flywow_result = require "flywow_result"
local M = {}

local MILLISECONDS_PER_TICK = 10

-- Skynet 用有符号 32 位整数接收定时器的 tick 数，换算成毫秒后就是 timeout_call 的上限。
local MAX_TIMEOUT_MS = 0x7fffffff * MILLISECONDS_PER_TICK

--- 计算从开始到现在经过了多少个 tick。两次读数应来自同一 Skynet 进程。
---@param started_tick integer 开始计时时保存的 skynet.now() 读数。
---@param current_tick integer 检查耗时时再次调用 skynet.now() 得到的读数。
---@return integer 经过的 tick 数。例如从 100 到 109，经过了 9 个 tick。
function M.elapsed_ticks(started_tick, current_tick)
    return current_tick - started_tick
end

--- 用两次 skynet.now() 的读数计算耗时。传入的两个参数都以 tick 为单位。
---@param started_tick integer 开始计时时保存的 skynet.now() 读数。
---@param current_tick integer 同一进程中再次调用 skynet.now() 得到的读数。
---@return integer 经过的毫秒数。例如从 100 到 109，经过了 90 毫秒。
function M.elapsed_ms(started_tick, current_tick)
    local elapsed_ticks = M.elapsed_ticks(started_tick, current_tick)
    return elapsed_ticks * MILLISECONDS_PER_TICK
end

--- 读取当前进程的单调时钟。例如 now_ms() + 3000 表示 3 秒后的截止时间。
--- 两次 now_ms() 的读数直接相减就得到耗时毫秒数。这个读数不能用作 Unix 时间戳。
---@return integer 当前时钟读数，单位为毫秒，精度为 10 毫秒。
function M.now_ms()
    return skynet.now() * MILLISECONDS_PER_TICK
end

--- 安排一次延迟执行，立即返回取消函数。例如 local cancel = common.later(6000, do_work)。
--- 这个例子将 do_work 安排在 60 秒后执行。执行前调用 cancel() 可以取消，重复取消也安全。
---@param ticks integer 等待的 tick 数。传 0 会立即入队，回调仍由 Skynet 调度执行。
---@param fn fun() 到期后要执行的无参函数，传入函数本身，例如 do_work。
---@return fun() cancel 只阻止尚未开始的回调，无法中断正在执行的函数。
function M.later(ticks, fn)
    -- 每次调用 later 都有自己的 fn。下面定时函数和取消函数共享这个变量（上值）。
    -- cancel() 把 fn 设为 nil 后，Skynet 仍会投递到期事件，但定时函数读到 nil 就会跳过业务回调。
    skynet.timeout(ticks, function()
        -- 先用 callback 保存本次要调用的函数，再清空 fn。这样长期保存 cancel 也不会留住业务回调。
        local callback = fn
        fn = nil
        if callback then
            callback()
        end
    end)

    -- 若业务回调已经开始，即使它让出了协程，清空 fn 也不会影响正在执行的 callback。
    return function()
        fn = nil
    end
end

--- 发送一条请求并等待回复。协议查找、打包或发送时抛出的异常由 timeout_call 捕获。
---@param timeout_ticks integer timeout_call 将等待时间换算成的 tick 数。
---@param request table table.pack 生成的请求，前两项是地址和协议，其余是调用参数，n 记录总项数。
---@return FlyWowResult<table> 成功时 value 保存全部返回值。失败时 code 指明投递失败、远端错误或超时。
local function wait_for_reply(timeout_ticks, request)
    -- 只发一条请求，循环最多执行一次。退出循环时 Lua 5.4 会关闭 select 返回的请求对象，
    -- Skynet 随后会忽略这次请求的迟到回复。
    -- reply 为 nil 表示投递失败，为 false 表示远端调用出错。正常回复始终是表，即使业务只返回 false。
    for _, reply in skynet.request(request):select(timeout_ticks) do
        if reply == nil then
            return flywow_result.failure("CALL_SEND_FAILED", "Skynet rejected the request")
        end
        if reply == false then
            return flywow_result.failure("CALL_REMOTE_ERROR", "Skynet reported a remote call error")
        end
        return flywow_result.success(reply)
    end

    -- 等到期限仍未收到回复时，迭代直接结束，循环体一次也不会执行。
    return flywow_result.failure("CALL_TIMEOUT", "Skynet call timed out")
end

--- 像 skynet.call 一样调用目标服务，等待回复期间会让出当前协程。
--- 例如 common.timeout_call(3000, player_service, "lua", "get_player", player_id) 将等待期限设为 3 秒。
--- 超时只结束本地等待。对端可能已经完成操作，重试前要确认重复执行是否安全。
---@param timeout_ms integer 等待毫秒数，范围 1 至 21474836470。按 10 毫秒向上取整，实际恢复时间受调度影响。
---@param address integer|string 目标服务的句柄或名称，与 skynet.call 的第一个参数相同。
---@param protocol string 目标服务使用的消息协议，例如 "lua"。
---@param ... any 按协议传给目标服务的参数，例如命令名和玩家 ID。
---@return FlyWowResult<table> 先检查 result.ok。失败时读取 result.code，成功时用 result.value[1] 取得第一个业务返回值。
--- 收到回复只表示调用成功，业务是否成功由对端的返回值决定。
--- 若要保留全部返回值及末尾的 nil，使用 table.unpack(result.value, 1, result.value.n)。
function M.timeout_call(timeout_ms, address, protocol, ...)
    if math.type(timeout_ms) ~= "integer" or timeout_ms < 1 or timeout_ms > MAX_TIMEOUT_MS then
        return flywow_result.failure("CALL_TIMEOUT_INVALID", "timeout_ms must be an integer in [1, 21474836470]")
    end

    -- 例如 11 毫秒需要安排 2 个 tick，直接整除只会得到 1 个 tick。
    local timeout_ticks = (timeout_ms + MILLISECONDS_PER_TICK - 1) // MILLISECONDS_PER_TICK
    local ok, result = pcall(wait_for_reply, timeout_ticks, table.pack(address, protocol, ...))
    if not ok then
        return flywow_result.failure("CALL_FAILED", tostring(result))
    end
    return result
end

return M
