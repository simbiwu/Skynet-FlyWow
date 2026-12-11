-- 职责：加载真实 Gateway/Worker 和连接清理代码，以独立模块缓存模拟各 Service 的 Lua State。
-- 边界：只替换 Skynet、Socket、密码和 Codec；跨 Service 消息先入队，由测试显式调度。
-- 验证：连接归属、全局配额、单播、广播、关闭、旧实例、超时和启动失败。
local root = assert(arg[1]) -- Python 入口提供的 FlyWow 根目录。
local result = dofile(root .. "/common/lualib/flywow_result.lua")
local services = {} -- handle -> 分发器及独立依赖，模拟同 Node 的不同 Service。
local queue = {} -- 待投递的跨 Service 消息，避免用同步递归掩盖真实异步顺序。
local closed = {} -- Socket 替身记录已关闭 fd。
local writes = {} -- Socket 替身按 fd 收集出站帧。
local received = {} -- Handler 收到的解码请求和断开通知。
local next_handle = 10 -- Worker 创建时分配的可区分 handle。
local now_tick = 0 -- 所有 Service 使用的单调 Tick，每 Tick 为 10ms。
local fail_worker_start = false -- 下一次启动时注入 Codec 初始化失败。
local pause_stage -- 指定启动等待点，测试显式恢复协程。
local awakened -- stop 等待 start 交回资源时的唤醒对象。
local accepts -- Gateway 提交给 Socket 的监听回调。
local create_service -- 先声明，供 Skynet.newservice 在运行时加载 Worker。

--- 每个测试场景通过该入口给目标 Service 投递管理 RPC 或异步消息。
---@param handle integer services 中登记的 Service handle。
---@param source integer 本次投递的内部发送方，仅供 Gateway 向 Worker 注入 owner handle。
---@param session integer 非零时记录 RPC 返回值，零时模拟异步消息。
---@param command string 真实 Service 公开的 Lua 命令。
---@param ... any 该命令的原始参数，原样交给分发器。
---@return any Service 通过 retpack 返回的结果。
local function dispatch(handle, source, session, command, ...)
    local service = assert(services[handle]) -- 目标 Service 私有的分发器与最近 RPC 结果。
    service.reply = nil
    service.dispatch(session, source, command, ...)
    return service.reply
end

--- 按入队顺序投递消息；回调新提交的消息也在本轮继续消费。
---@return nil 队列清空后返回，业务请求不会被隐式转成同步 call。
local function drain()
    while #queue > 0 do
        local message = table.remove(queue, 1) -- 本轮最早提交的收发记录。
        if message.target == ".handler" then
            received[#received + 1] = message
        else
            dispatch(message.target, message.source, 0, message.command, table.unpack(message.args))
        end
    end
end

--- 加载一个真实 Service，普通模块缓存在该 Service 内独占。
---@param handle integer 本场景分配的 Service handle。
---@param filename string FlyWow 根目录下的 Service 入口路径。
---@return table 捕获的 Skynet 回调、WebSocket 回调和定时协程。
create_service = function(handle, filename)
    local service = -- 当前模拟 Service 的可观察控制点，各 Service 完全独立。
    {
        reply = nil, -- 最近一次 retpack 提交的 RPC 结果。
        dispatch = nil, -- Service 通过 skynet.dispatch 注册的命令入口。
        timer = nil, -- Worker 注册的期限检查协程，由测试推进。
        ws = nil, -- Worker 为 WebSocket 登记的实际 handler 模块。
        exited = false, -- Worker stop 返回后是否调用 skynet.exit。
    }
    services[handle] = service
    local cache = {} -- 当前 Service 独占的普通 Lua 模块缓存。
    local skynet = {} -- 只替换调度和消息传输，Gateway/Worker 逻辑使用真实源码。
    skynet.start = function(fn) fn() end
    skynet.dispatch = function(_, fn) service.dispatch = fn end
    skynet.retpack = function(value) service.reply = value end
    skynet.self = function() return handle end
    skynet.hpc = function() return 12345 end
    skynet.now = function() return now_tick end
    skynet.getenv = function(name)
        assert(name == "thread")
        return "4"
    end
    skynet.error = function() end
    skynet.exit = function() service.exited = true end
    skynet.wait = function() coroutine.yield() end
    skynet.wakeup = function(thread) awakened = thread end
    skynet.sleep = function() coroutine.yield() end
    skynet.fork = function(fn) service.timer = coroutine.create(fn) end
    skynet.newservice = function(name)
        assert(name == "flywow_gateway_worker")
        next_handle = next_handle + 1
        create_service(next_handle, "gateway/service/flywow_gateway_worker.lua")
        if pause_stage == "create" then
            coroutine.yield()
        end
        return next_handle
    end
    skynet.call = function(target, _, command, ...)
        assert(target ~= ".handler", "数据路径不能同步等待业务 Handler")
        local reply = dispatch(target, handle, 1, command, ...)
        if command == "start" and pause_stage == "initialize" then
            coroutine.yield()
        end
        return reply
    end
    skynet.send = function(target, _, command, ...)
        queue[#queue + 1] =
        {
            target = target, -- 消息目标，保留 Handler 名称以检查宿主配置是否被使用。
            source = handle, -- 实际发送 Service，由 Worker 直接投递入站。
            command = command, -- 保留真实 Lua 命令名。
            args = { ... }, -- 固定本次提交的参数。
        }
        return 0
    end
    local socket = {} -- 此测试用 WebSocket 驱动数据路径，TCP 的真实分帧由集成场景覆盖。
    socket.listen = function(host, port)
        if pause_stage == "listen" then
            coroutine.yield()
        end
        return 100, host, port
    end
    socket.start = function(fd, callback)
        accepts = callback
        if pause_stage == "start_listener" then
            coroutine.yield()
        end
        return fd
    end
    socket.close_fd = function(fd) closed[fd] = true end
    socket.invalid = function() return true end
    socket.close = socket.close_fd
    local ws = {}
    ws.accept = function(_, handler) service.ws = handler; return true end
    ws.is_close = function(fd) return closed[fd] == true end
    ws.close = socket.close_fd
    ws.write = function(fd, bytes)
        writes[fd] = writes[fd] or {}
        table.insert(writes[fd], bytes)
        return true
    end
    local handshake = {}
    handshake.init = function() return result.success() end
    handshake.accept = function() return { phase = "hello", started_ms = now_tick * 10 } end
    handshake.ready = function(context) return context.phase == "ready" end
    handshake.close = function(context) context.phase = "closed" end
    handshake.receive = function(context)
        context.phase = "confirm"
        return result.success({ response_bytes = "ready", needs_confirmation = true })
    end
    handshake.confirm = function(context)
        context.phase = "ready"
        return result.success()
    end
    local codec = {}
    codec.init = function()
        if fail_worker_start then
            return result.failure("TEST_CODEC_INIT", "injected dependency failure")
        end
        return result.success()
    end
    codec.decode_envelope = function(payload)
        if payload == "bad" then
            return result.failure("TEST_ENVELOPE", "invalid envelope")
        end
        return result.success({ protocol_version = 4, command = 1, body = payload })
    end
    codec.has_command = function(command) return command == 1 end
    codec.decode_request = function(_, body) return result.success({ value = body }) end
    codec.encode_response = function(_, _, data)
        if data.fail then
            return result.failure("TEST_ENCODE", "invalid response")
        end
        return result.success(data.value)
    end
    local builtins =
    {
        skynet = skynet, -- 当前 Service 的调度 API 替身。
        ["skynet.socket"] = socket, -- 当前 Service 的 Socket 替身。
        ["http.websocket"] = ws, -- 当前 Service 的 WebSocket 替身。
        flywow_gateway_handshake = handshake, -- 密码阶段替身，真实状态机另有专项测试。
        flywow_gateway_codec = codec, -- 业务编解码替身，真实 Protobuf 由集成测试覆盖。
        flywow_gateway_crypto = {}, -- initialize_worker 所需的可加载 Native 入口。
        test_registry = {}, -- Codec 替身接受的生成表。
    }
    local env = setmetatable({}, { __index = _G }) -- 真实文件使用独立 require，禁止串用其他 Service 状态。
    env.require = function(name)
        if builtins[name] then
            return builtins[name]
        end
        if cache[name] then
            return cache[name]
        end
        local path -- 当前 Service 要加载的普通模块目录。
        if name == "flywow_result" or name == "flywow_common" or name == "flywow_indexminheap" then
            path = root .. "/common/lualib/"
        else
            path = root .. "/gateway/lualib/"
        end
        local module = assert(loadfile(path .. name .. ".lua", "t", env))()
        cache[name] = module
        return module
    end
    assert(loadfile(root .. "/" .. filename, "t", env))()
    return service
end

local gateway = create_service(1, "gateway/service/flywow_gateway.lua")
local config =
{
    port = 19021, -- 测试监听端口，仅交给 Socket 替身。
    transport = "websocket", -- 通过回调注入完整帧，避免把测试调度器写成 TCP 实现。
    worker_count = 2, -- 两个真实 Worker Lua 模块实例。
    max_clients = 2, -- 握手中的连接与 ready 连接共享配额。
    protocol_version = 4, -- 固定测试 Envelope 版本。
    descriptor_path = "stub", -- Codec 替身不执行文件读取。
    registry_module = "test_registry", -- Codec 替身接受的协议模块。
    handler_service = ".handler", -- 入站请求直接投递该业务 Service。
    handshake_timeout_ms = 1000, -- 便于测试未完成握手的连接到期。
}
assert(dispatch(1, 8, 1, "start", config).ok)
assert(not dispatch(1, 8, 1, "start", config).ok)
accepts(20, "A")
accepts(21, "B")
accepts(22, "excess")
assert(closed[22], "全局容量应在分派之前拒绝第三条连接")
drain()
local a, b = services[11], services[12] -- fd 20 和 21 分别分派到两个 Worker。
a.ws.message(20, "hello", "binary")
b.ws.message(21, "hello", "binary")
a.ws.message(20, "request-a", "binary")
b.ws.message(21, "request-b", "binary")
assert(#received == 0, "Worker 投递 Handler 必须保持异步")
drain()
assert(#received == 2 and received[1].source == 11 and received[2].source == 12)
local request = received[1].args[1] -- 第一名玩家的连接身份，宿主无需保存来源 Worker。
local outbound =
{
    gateway_epoch = request.gateway_epoch, -- 沿用入站的实例身份。
    connection_id = request.connection_id, -- A 的逻辑连接编号。
    command_id = 1, -- Codec 替身接受的响应命令。
    data = { value = "reply-a" }, -- 单播应只写 A。
}
dispatch(1, 99, 0, "send_data", outbound)
drain()
assert(writes[20][2] == "reply-a" and #writes[21] == 1)
outbound.gateway_epoch = "old"
dispatch(1, 99, 0, "send_data", outbound)
drain()
assert(#writes[20] == 2)
outbound.gateway_epoch = request.gateway_epoch
outbound.data = { fail = true }
dispatch(1, 99, 0, "send_data", outbound)
drain()
assert(not closed[20] and #writes[20] == 2)
outbound.connection_id = 0
outbound.data = { value = "broadcast" }
dispatch(1, 99, 0, "send_data", outbound)
drain()
assert(writes[20][3] == "broadcast" and writes[21][2] == "broadcast")
outbound.connection_id = 2
outbound.gateway_epoch = "old"
dispatch(1, 99, 0, "close", outbound)
drain()
assert(not closed[21], "旧实例 close 不得影响当前连接")
outbound.gateway_epoch = request.gateway_epoch
dispatch(1, 99, 0, "close", outbound)
drain()
assert(closed[21] and not closed[20])
local before = #queue
dispatch(1, 99, 0, "send_data", outbound)
assert(#queue == before, "释放后的连接路由必须删除")
accepts(23, "C")
drain()
assert(not closed[23], "归还配额后应允许新接入")
now_tick = 101
assert(coroutine.resume(b.timer))
assert(coroutine.resume(b.timer))
drain()
assert(closed[23], "待握手连接应按绝对期限关闭")
local stopped = dispatch(1, 8, 1, "stop")
drain()
assert(stopped.ok and stopped.value.closed_connections == 1 and closed[20])
assert(a.exited and b.exited)
assert(dispatch(1, 8, 1, "stop").value.closed_connections == 0)

-- 初始化失败后 Gateway 必须停止本次已创建的 Worker，且不能开放监听。
fail_worker_start = true
accepts = nil
create_service(2, "gateway/service/flywow_gateway.lua")
local failed = dispatch(2, 8, 1, "start", config)
assert(not failed.ok and failed.code == "TEST_CODEC_INIT")
assert(services[13].exited and accepts == nil)
-- 在各启动等待边界插入 stop，必须先清理本轮 Worker，stop 才能返回。
fail_worker_start = false
for index, stage in ipairs({"create", "initialize", "listen", "start_listener"}) do
    local handle = 100 + index
    create_service(handle, "gateway/service/flywow_gateway.lua")
    pause_stage = stage
    awakened = nil
    local start_result
    local stop_result
    local starter = coroutine.create(function()
        start_result = dispatch(handle, 8, 1, "start", config)
    end)
    assert(coroutine.resume(starter))
    assert(coroutine.status(starter) == "suspended")
    local stopper = coroutine.create(function()
        stop_result = dispatch(handle, 8, 1, "stop")
    end)
    assert(coroutine.resume(stopper))
    assert(stop_result == nil and coroutine.status(stopper) == "suspended")
    pause_stage = nil
    assert(coroutine.resume(starter))
    assert(not start_result.ok and start_result.code == "GATEWAY_START_INTERRUPTED")
    assert(awakened == stopper)
    assert(coroutine.resume(stopper))
    assert(stop_result.ok and coroutine.status(stopper) == "dead")
end
print("GATEWAY_ASYNC_UNIT_OK")
