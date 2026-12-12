--- Gateway 的 Worker Service。在自己的 Lua State 中初始化协议和握手依赖，并处理分配给它的连接。
local skynet = require "skynet"
local flywow_result = require "flywow_result"
local flywow_common = require "flywow_common"
local gateway_common = require "flywow_gateway_common"
local gateway_tcp = require "flywow_gateway_tcp"
local socket = require "skynet.socket"
local websocket = require "http.websocket"
local ws_handler = require "flywow_ws_handler"
local index_min_heap = require "flywow_indexminheap"

local module_state =
{
    phase              = "created",  -- Worker 生命周期；created/running/stopping/stopped。
    gateway_config     = nil,        -- 通过 start 校验后的只读配置；由 start 一次写入，后续运行阶段读取。

    gateway_handle   = nil,          -- 本 Worker 所属的 Gateway 入口，接收路由删除和配额归还通知。

    handshake_module = require "flywow_gateway_handshake", -- 本 Worker 的握手模块；start 设置密码实现和超时，接入时创建连接握手状态。
    codec_module     = require "flywow_gateway_codec",     -- 本 Worker 的编解码模块；start 加载协议定义，收发业务帧时复用。

    connections        = {},         -- connection_id -> 本 Worker 独占的连接上下文。
    connections_by_fd  = {},         -- fd -> 本 Worker 的连接上下文；供传输回调反查。
    epoch              = nil,        -- Listener 分配的 Gateway 实例身份，隔离旧实例消息。

    timeout_heap = nil, -- 文件加载时创建，保存各连接最早生效的绝对截止毫秒。
}

local module_handler = {}

--- 让截止时间更早的连接排在超时堆顶部。
---@param first_deadline_ms integer 第一个连接的绝对截止毫秒。
---@param second_deadline_ms integer 第二个连接的绝对截止毫秒。
---@return boolean 第一个截止时间更早时返回 true。
local function is_deadline_earlier(first_deadline_ms, second_deadline_ms)
    return first_deadline_ms < second_deadline_ms
end

module_state.timeout_heap = index_min_heap.new(is_deadline_earlier)

--- 将单调时钟起点与配置时长合成堆使用的绝对截止时间。
---@param started_ms integer 接纳、读取开始或业务活动的单调毫秒读数。
---@param timeout_ms integer 对应阶段的配置时长。
---@return integer 截止毫秒，最大为 Lua 可表示的整数。
local function calculate_deadline_ms(started_ms, timeout_ms)
    -- 配置允许 math.maxinteger，避免极长时限溢出成已到期。
    return started_ms + math.min(timeout_ms, math.maxinteger - started_ms)
end

--- 接入、读取状态变化或业务活动后，更新连接最早到期的时间。
---@param connection GatewayConnection 已登记的连接，提供握手、读取和业务活动状态。
---@param read_started_ms? integer TCP 定长读或 WS 升级的起点，省略时只考虑握手或空闲期限。
---@return nil 以连接对象为键更新堆项，不 yield。
local function update_connection_deadline(connection, read_started_ms)
    local gateway_config = module_state.gateway_config --[[@as GatewayConfig]] -- 本 Worker 的超时配置来源。
    local deadline_ms -- 握手未完成时使用握手时限，完成后使用业务空闲时限。
    if module_state.handshake_module.ready(connection.handshake) then
        deadline_ms = calculate_deadline_ms(connection.last_message_at_ms, gateway_config.idle_timeout_ms)
    else
        deadline_ms = calculate_deadline_ms(connection.handshake.started_ms, gateway_config.handshake_timeout_ms)
    end

    -- 定长读取或 Upgrade 正在等待时，也纳入独立的读取时限。
    if read_started_ms then
        local read_deadline_ms = calculate_deadline_ms(read_started_ms, gateway_config.read_timeout_ms)
        deadline_ms = math.min(deadline_ms, read_deadline_ms)
    end

    -- 同一 10ms 时钟读数或握手阶段可能反复产生相同期限，避免无效堆调整。
    if connection.deadline_ms == deadline_ms then
        return
    end

    -- 缓存仅用于跳过相同值；连接摘除后不再更新，堆仍是超时调度来源。
    connection.deadline_ms = deadline_ms
    if not module_state.timeout_heap:update(connection, deadline_ms) then
        module_state.timeout_heap:insert(connection, deadline_ms)
    end
end

--- 收到完整业务消息或确认握手后刷新空闲起点。TCP 下一次读前统一登记，WS 返回回调后就可能等待。
---@param connection GatewayConnection Worker 持有的就绪连接，记录最近一次活动的单调毫秒。
---@return nil 同步更新业务活动时间。
local function record_activity(connection)
    connection.last_message_at_ms = flywow_common.now_ms()
    if connection.transport == "websocket" then
        update_connection_deadline(connection)
    end
end

--- 统一记录入站拒绝诊断，调用点保留具体类别与 Result，不记录业务字节。
---@param connection GatewayConnection 导致拒绝的活动连接。
---@param code string 对外诊断类别，与 Codec 的细分错误码分开。
---@param message string 安全诊断文本。
---@return nil 日志异步投递后返回。
local function log_payload_error(connection, code, message)
    gateway_common.log_event(
    {
        kind          = "error", -- 入站校验或投递失败。
        code          = code, -- 保持原有可观测日志类别。
        message       = message, -- 不包含客户端帧体。
        connection_id = connection.connection_id, -- 关联发生拒绝的逻辑连接。
    })
end

--- 解码并按读取顺序异步投递完整帧；本入口不等待任何业务响应。
--- connection/payload 由 Gateway 持有，失败时返回 FlyWowResult 并由传输层关闭违规连接。
---@param connection GatewayConnection 当前已登记连接。
---@param payload string 一条完整业务 Envelope bytes；当前调用借用，不跨 yield 保存。
---@return FlyWowResult<nil> 成功表示已投递给 Handler，帧、协议或投递失败时返回稳定错误。
local function dispatch_payload(connection, payload)
    -- 帧为空或超过固定上限时停止解码；连接由传输入口验证。
    if #payload == 0 or #payload > gateway_common.MAX_FRAME_BYTES then
        log_payload_error(connection, "FRAME_LIMIT", "payload exceeds configured limit")
        return flywow_result.failure("FRAME_LIMIT", "payload exceeds configured limit")
    end

    -- 先把不可信 Protobuf bytes 解为 Envelope；codec 失败以结果返回，不用 pcall 包内部模块。
    local envelope_result = module_state.codec_module.decode_envelope(payload) -- 解码结果；失败时含 codec 错误码与诊断。
    if not envelope_result.ok then
        log_payload_error(connection, "ENVELOPE_DECODE", envelope_result.message)
        return envelope_result
    end

    -- Envelope 解码成功后才检查协议版本并解析 command。
    local envelope = envelope_result.value --[[@as table]] -- 已解码外层记录，接下来检查版本和命令号。

    -- Envelope 已能解码后再比较协议版本；不匹配时不查命令表或调用业务 Service。
    if envelope.protocol_version ~= module_state.gateway_config.protocol_version then
        log_payload_error(connection, "PROTOCOL_VERSION", "unsupported protocol version")
        return flywow_result.failure("PROTOCOL_VERSION", "unsupported protocol version")
    end

    -- 用 wire 字段 Envelope.command 查 registry；跨 Service 记录再使用 command_id。
    -- 只按生成 registry 中的 command 定义解释 body，不从客户端输入推导消息类型。
    -- Codec 一次查表区分未知命令与缺少 request 类型，再执行 body 解码。
    local request_result =
        module_state.codec_module.decode_request(envelope.command, envelope.body) -- 解码后的业务 record 或 codec 错误。
    if not request_result.ok then
        log_payload_error(connection, request_result.code == "UNKNOWN_COMMAND" and "UNKNOWN_COMMAND" or "REQUEST_DECODE", request_result.message)
        return request_result
    end

    -- 两层解码通过后，刷新完整业务消息活动时间，再异步投递给 handler。
    local request = request_result.value -- 按 registry 请求类型解码的业务 record。
    record_activity(connection)

    -- 将 request、command 和连接身份异步发送给宿主指定的 handler Service；发送失败时由传输层关闭连接。
    local inbound_request = -- 本帧交给 handler 的连接身份与业务请求；send 后 Gateway 不保存。
    {
        gateway_epoch = module_state.epoch, -- 让 handler 忽略旧 Gateway 实例的迟到消息。
        connection_id = connection.connection_id, -- 使用逻辑连接号，不暴露底层 fd。
        command_id    = envelope.command, -- 由 registry 验证过的业务命令号。
        data          = request, -- 已按 registry 请求类型解码的业务内容。
    }
    local call_succeeded, send_result_or_error = pcall( -- 捕获 Skynet send 异常；正常返回值 0 表示成功，nil/false 表示失败。
        skynet.send,
        module_state.gateway_config.handler_service,
        "lua",
        "send_data",
        inbound_request
    )

    -- pinned Skynet 普通 send 成功返回 0；nil 或 false 表示投递失败。
    if not call_succeeded or send_result_or_error == false or send_result_or_error == nil then
        log_payload_error(connection, "HANDLER_SEND", tostring(send_result_or_error))
        return flywow_result.failure("HANDLER_SEND", tostring(send_result_or_error))
    end

    return flywow_result.success()
end

--- Worker 在握手生成、写入或确认失败时记录一次诊断，保留 Native 失败原因。
---@param connection GatewayConnection 当前握手连接，日志只记录逻辑编号。
---@param failure FlyWowResult<nil> 当前步骤返回的错误，details 可能携带 Native 诊断。
---@return FlyWowResult<nil> result 原失败结果，由会话入口负责关闭。
local function handshake_failure(connection, failure)
    local native_details = failure.details -- Native 失败的安全诊断；帧、期限与写失败可能没有此字段。
    local failure_message = failure.message -- 顶层失败文本；只为日志附加 Native 操作码与原因。
    if native_details then
        failure_message = failure_message .. " native_code=" .. tostring(native_details.native_code) ..
            " native_message=" .. tostring(native_details.native_message)
    end

    -- 每个失败步骤只记录一条诊断，随后由传输会话关闭连接。
    gateway_common.log_event(
    {
        kind = "error", -- 当前握手步骤失败，由 TCP/WS 调用方摘除并关闭连接。
        code = failure.code, -- 保留可程序化判断的握手错误类别。
        message = failure_message, -- 不包含帧、证明或密钥的诊断。
        connection_id = connection.connection_id, -- 产生本次失败的逻辑连接。
    })
    return failure
end

--- 将握手帧交给状态机并发送它生成的响应；只有 SERVER_READY 写成功后才提交 ready。
--- Native/握手错误和传输写错误返回 FlyWowResult；调用方据此摘除连接。Socket 写不 yield。
---@param connection GatewayConnection 当前未 ready 的连接。
---@param bytes string 一条完整握手消息；不跨调用保存。
---@return FlyWowResult<nil> 成功表示传输已接受握手响应。最终一步还会提交本地 ready。
local function process_handshake(connection, bytes)
    local received = module_state.handshake_module.receive(connection.handshake, bytes) -- 当前阶段的响应或握手错误。
    if not received.ok then
        return handshake_failure(connection, received)
    end

    -- 先提交响应。挑战写出后继续等待证明，READY 写成功后才能确认。
    local output = received.value --[[@as HandshakeOutput]] -- 状态机给出的响应字节与确认要求。
    local written = gateway_common.write_frame(connection, output.response_bytes) -- 本地传输提交结果。
    if not written.ok then
        return handshake_failure(connection, flywow_result.failure("HANDSHAKE_WRITE_FAILED", written.message))
    end
    if not output.needs_confirmation then
        return written
    end

    -- 最终确认再次核对握手总期限，成功后才能从握手计时切换到空闲计时。
    local confirmed = module_state.handshake_module.confirm(connection.handshake) -- 确认成功时已释放密码对象。
    if not confirmed.ok then
        return handshake_failure(connection, confirmed)
    end

    -- ready 只表示本地允许业务收发，不代表对端已经收到证明。
    record_activity(connection)
    gateway_common.log_event(
    {
        kind          = "ready",                  -- 本地握手阶段结束。
        connection_id = connection.connection_id, -- 已开放业务的连接。
        message       = "handshake complete",     -- 供运维关联接入日志。
    })
    return confirmed
end

--- WebSocket 回调收到完整 binary 消息后调用；由 Worker 决定按握手还是业务 Envelope 处理。
---@param connection GatewayConnection WebSocket 回调从 fd 索引找到的活动连接，用于读取握手状态。
---@param payload string Skynet 已拼好的完整 binary 消息。
---@return FlyWowResult<nil> 握手响应或业务投递的结果；失败时由 WebSocket 回调关闭连接。
local function on_websocket_message(connection, payload)
    if module_state.handshake_module.ready(connection.handshake) then
        return dispatch_payload(connection, payload)
    end

    return process_handshake(connection, payload)
end

--- Worker 运行期间每 100ms 检查超时堆，关闭已到握手、读取或空闲期限的连接。
---@return nil Worker 停止后退出。关闭底层 Socket 可能 yield。
local function run_timeout_loop()
    while module_state.phase == "running" do
        skynet.sleep(10) -- Skynet 的 sleep 接收 tick，10 tick 对应 100ms。

        -- 等待或关闭 Socket 期间 Worker 可能停止，取下一条连接前确认仍在运行。
        while module_state.phase == "running" do
            -- 堆顶保存最早到期的连接及其绝对截止毫秒。
            local connection, deadline_ms = module_state.timeout_heap:peek()
            if not connection or flywow_common.now_ms() < deadline_ms then
                break
            end

            -- 关闭入口先摘除连接和堆项，再关闭底层 Socket。
            gateway_common.close_connection(module_state, connection, "connection timeout")
        end
    end
end

--- 从 Listener 下发的配置初始化本 Worker 的协议编解码和握手依赖；加载模块和描述文件可能执行 I/O。
---@return FlyWowResult<nil> 依赖全部就绪时成功；加载或初始化失败时返回原始错误。
local function initialize_worker()
    local gateway_config = module_state.gateway_config --[[@as GatewayConfig]]
    local registry_loaded, registry = pcall(require, gateway_config.registry_module) -- 按宿主指定名称加载生成 registry。
    if not registry_loaded then
        return flywow_result.failure(
            "GATEWAY_REGISTRY_LOAD_FAILED",
            tostring(registry),
            { module = gateway_config.registry_module }
        )
    end

    -- 命令表加载成功后验证其字段和命令 ID，防止无效协议索引进入运行状态。
    -- 生成表由 codec 独占校验与查询；Gateway 只传递构建产物。
    local codec_result = module_state.codec_module.init(
        {
            descriptor_path = gateway_config.descriptor_path, -- 宿主生成的 Protobuf descriptor 文件。
            registry        = registry, -- 构建生成的协议表，由 codec 校验并持有。
        }
    )
    if not codec_result.ok then
        return codec_result
    end

    -- 协议定义就绪后再加载 Native 密码模块，供后续连接握手使用。
    local crypto_loaded, crypto = pcall(require, "flywow_gateway_crypto") -- 本 Gateway 使用的 Native 握手实现。
    if not crypto_loaded then
        return flywow_result.failure("GATEWAY_CRYPTO_LOAD_FAILED", tostring(crypto))
    end

    -- 握手模块和超时堆使用同一张配置表及同一个毫秒时钟。
    local handshake_result = module_state.handshake_module.init(gateway_config, crypto, flywow_common.now_ms)
    if not handshake_result.ok then
        return handshake_result
    end

    return flywow_result.success()
end

--- 运行一个已登记 TCP 连接；本协程串行读取和投递，直到 EOF、错误或 Service 停止。
--- connection 由 Gateway 状态表持有并提供 fd；frame 为 2 byte uint16 big-endian 长度头 + Envelope bytes，长度不含头。
--- TCP 模块检查长度头并返回帧体；本函数选择业务握手或 Envelope 处理路径。
--- 读取 Socket 时 yield；投递不等待业务。退出后由 on_accept_client 外层协程统一关闭连接。
---@param connection GatewayConnection Gateway 独占的 TCP 连接。
---@return string 退出原因。外层协程只在捕获异常时记录诊断，再统一清理连接。
local function run_tcp_session(connection)
    -- TCP 协程开始前，超时或停止流程可能已摘除这条连接。
    if connection.closed then
        return "tcp session ended"
    end

    -- 接管 Listener 分派的 fd。socket.start 等待底层确认期间可能 yield。
    local fd = connection.fd -- 当前协程操作的连接 fd；由连接记录持有。
    local opened, open_error = socket.start(fd) -- Skynet 原生接口的返回值；成功为原 fd，失败为 nil 和诊断文本。

    if connection.closed then
        return "tcp session ended"
    end

    -- pinned socket.start 成功返回原 fd；运行时失败按连接错误清理，不用 assert 表达。
    if opened ~= fd then
        gateway_common.log_event(
        {
            kind          = "error", -- accepted TCP fd 未能进入 Skynet Socket 管理。
            code          = "TCP_SOCKET_START", -- pinned Socket 未能接管 accepted fd。
            message       = tostring(open_error or opened), -- Skynet 原生返回的失败诊断。
            connection_id = connection.connection_id, -- 标识本次启动失败的逻辑连接。
        }
        )
        return "socket start failed"
    end

    -- 写队列积压按传输失败收尾，队列清空通知无需处理。
    socket.warning(fd, function(_, size)
        if size == 0 then
            return
        end

        gateway_common.log_event(
        {
            kind          = "warning", -- 写缓冲告警。
            code          = "WRITE_BACKPRESSURE", -- 区分写积压与读取超时。
            message       = "TCP write buffer is large", -- 说明触发强制关闭的传输类型。
            connection_id = connection.connection_id, -- 便于把写缓冲告警与连接日志对应。
        }
        )

        -- 告警要求直接丢弃积压，不等待慢客户端排空。
        gateway_common.close_connection(module_state, connection, "write backpressure", true)
    end)

    -- Worker 决定握手或业务阶段，TCP 模块负责读取并验证完整帧。
    while not connection.closed and module_state.phase == "running" do
        local ready = module_state.handshake_module.ready(connection.handshake)
        local expected_size
        if not ready then
            expected_size = module_state.handshake_module.expected_size(connection.handshake)
        end

        local read_result = gateway_tcp.read_frame(connection, gateway_common.MAX_FRAME_BYTES, expected_size, update_connection_deadline) -- 帧读取结果，等待期间由 TCP 回调维护读取期限。
        if not read_result.ok then
            gateway_common.log_event(
            {
                kind          = "error", -- TCP 长度头不符合当前阶段要求。
                code          = read_result.code, -- 保留帧读取返回的稳定错误码。
                message       = read_result.message, -- 记录长度诊断，不包含客户端帧内容。
                connection_id = connection.connection_id, -- 当前帧所属的逻辑连接。
            })
            break
        end

        local payload = read_result.value
        -- read_frame 会等待 Socket 数据；恢复时 stop 可能已结束本 Worker 的运行阶段。
        if not payload or module_state.phase ~= "running" then
            break
        end

        local frame_result
        if ready then
            frame_result = dispatch_payload(connection, payload)
        else
            frame_result = process_handshake(connection, payload)
        end
        if not frame_result.ok then
            break
        end
    end
    return "tcp session ended"
end

--- 将已编码的业务帧写入连接；写入失败时记录原因并关闭连接。
---@param connection GatewayConnection 本 Worker 持有且已经就绪的连接。
---@param frame string TCP 已带长度头，WebSocket 保留原始 Envelope，由底层封帧。
---@return nil 提交写入；失败时关闭连接，关闭可能 yield。
local function write_envelope(connection, frame)
    local written -- 单个目标的本地写入结果，失败只关闭这个连接。
    if connection.transport == "tcp" then
        written = gateway_tcp.write_packed(connection, frame)
    else
        written = gateway_common.write_frame(connection, frame)
    end

    -- 先记录该连接的失败原因，再交给统一关闭入口摘除。
    if not written.ok then
        local reason = written.message
        skynet.error(
            "GATEWAY_RESPONSE_WRITE_FAILED connection_id=", connection.connection_id,
            " error=", reason
        )
        gateway_common.close_connection(module_state, connection, reason)
    end
end

--- Listener 启动 Worker 时初始化依赖、注册传输回调并启动超时协程。
---@param source integer Listener 的 Service handle，用于归还连接配额。
---@param gateway_config GatewayConfig Listener 传入的规范化配置。
---@param epoch string Listener 分配的 Gateway 实例身份。
---@return FlyWowResult<nil> Worker 成功就绪或初始化失败的结果。
function module_handler.on_start(source, gateway_config, epoch)
    -- Listener 已规范化启动配置；此处保存 RPC 收到的本地副本供依赖初始化使用。
    module_state.gateway_config, module_state.epoch = gateway_config, epoch
    module_state.gateway_handle = source

    -- 协议和握手依赖就绪后再配置 WebSocket 回调并发布运行状态。
    local start_result = initialize_worker()
    if start_result.ok then
        ws_handler.init(module_state, on_websocket_message, update_connection_deadline)
        module_state.phase = "running"
        skynet.fork(run_timeout_loop)
    else
        skynet.error(flywow_result.to_string(start_result))
    end

    return start_result
end

--- 响应 Listener 的 accept_client 消息，登记其已分配编号和配额的连接，再启动对应传输。
---@param fd integer Listener 交来的 Socket ID，由本 Worker 接管。
---@param peer string 监听回调提供的对端地址，用于 WebSocket 接入。
---@param connection_id integer Listener 分配的实例内连接编号，用于本地登记和业务消息。
---@return nil 无 RPC 结果；TCP 会话由独立协程推进，WebSocket 接入可能 yield。
function module_handler.on_accept_client(fd, peer, connection_id)
    -- Listener 停止接纳前已投递的 fd 仍归这个 Worker 处理。
    if module_state.phase ~= "running" then
        socket.close_fd(fd)
        skynet.send(module_state.gateway_handle, "lua", "connection_released", connection_id)
        return
    end

    -- 为已接受的连接建立当前 Worker 独占的握手和传输记录。
    local handshake = module_state.handshake_module.accept() -- 新连接的握手状态及接纳起点。
    ---@type GatewayConnection
    local connection =
    {
        fd                 = fd,                                    -- Listener 交来的 fd，由本 Worker 接管。
        connection_id      = connection_id,                         -- Listener 分配的实例内连接编号。
        transport          = module_state.gateway_config.transport, -- 启动时选定的传输方式。
        handshake          = handshake,                             -- 本连接独占的握手状态。
        closed             = false,                                 -- 首次摘除连接时置为 true。
        last_message_at_ms = nil,                                   -- 握手确认时设初值，之后由完整业务消息刷新。
    }

    -- 业务按逻辑编号查找。只有 WebSocket 回调需要从 fd 反查连接。
    module_state.connections[connection.connection_id] = connection

    if connection.transport == "websocket" then
        module_state.connections_by_fd[fd] = connection
        -- Upgrade 从接纳开始等待，应用握手总期限同时生效。
        update_connection_deadline(connection, handshake.started_ms)
        local call_succeeded, accepted_by_websocket, failure = pcall(
            websocket.accept,
            connection.fd,
            ws_handler,
            "ws",
            peer
        )

        if not call_succeeded or not accepted_by_websocket then
            gateway_common.log_event(
            {
                kind          = "error", -- 原生 accept 失败事件。
                code          = "WEBSOCKET_ACCEPT", -- 固定分类，区分 Upgrade 与应用握手失败。
                message       = tostring(call_succeeded and failure or accepted_by_websocket), -- pcall 异常或 accept 返回的错误。
                connection_id  = connection.connection_id, -- 对应本次接纳的逻辑连接编号。
            }
            )

            gateway_common.close_connection(module_state, connection, "websocket accept failed")
            return
        end
    elseif connection.transport == "tcp" then
        update_connection_deadline(connection)
        -- 捕获 start/read/driver 异常，保证异常退出也释放连接；清理不向业务发送错误响应。
        skynet.fork(function()
            local session_ok, session_result = pcall(run_tcp_session, connection)
            if not session_ok then
                gateway_common.log_event(
                {
                    kind          = "error", -- TCP 会话异常。
                    code          = "TCP_SESSION", -- 区分会话异常与协议拒绝。
                    message       = tostring(session_result), -- 保留原生调用异常原因。
                    connection_id = connection.connection_id, -- 当前连接的逻辑编号，用于关联诊断。
                }
                )
            end

            -- 正常和异常退出共享关闭所有权；已被超时或 stop 摘除时不重复关闭。
            gateway_common.close_connection(module_state, connection)
        end)
    end
end

--- 响应 Handler 的 close 消息，按连接身份执行关闭，关闭传输时可能 yield。
---@param request GatewayCloseRequest Handler 沿用入站消息的实例身份和连接编号。
---@return nil 结束本 Worker 持有的目标连接；旧实例或已结束的连接直接忽略。
function module_handler.on_close(request)
    if module_state.phase ~= "running" or request.gateway_epoch ~= module_state.epoch then
        return
    end

    -- 只关闭本 Worker 仍持有的当前实例连接。
    gateway_common.close_connection(module_state, module_state.connections[request.connection_id])
end

--- 响应 Handler 的 send_data 消息，编码后单播给指定连接或广播给本 Worker 的就绪连接。
---@param message GatewayOutboundMessage 正连接编号用于单播，0 用于本 Worker 内广播。
---@return nil 提交发送；旧实例、无效目标或编码失败时结束，写入失败的关闭可能 yield。
function module_handler.on_send_data(message)
    if module_state.phase ~= "running"
        or message.gateway_epoch ~= module_state.epoch then
        return
    end

    -- 单播先核对目标，广播稍后统一筛选。
    local connection -- 单播目标，广播时保持为空。
    if message.connection_id ~= 0 then
        connection = module_state.connections[message.connection_id]
        if not connection or not module_state.handshake_module.ready(connection.handshake) then
            return
        end
    end

    -- 每条消息在本 Worker 编码一次，广播时复用同一份字节。
    local encode_result = module_state.codec_module.encode_response(
        message.command_id,
        module_state.gateway_config.protocol_version,
        message.data
    )
    if not encode_result.ok then
        skynet.error(flywow_result.to_string(encode_result))
        return
    end

    -- 编码后按完整 Envelope 的字节数校验传输上限。
    local envelope_bytes = encode_result.value --[[@as string]]
    if #envelope_bytes > gateway_common.MAX_FRAME_BYTES then
        skynet.error(
            "GATEWAY_RESPONSE_FRAME_TOO_LARGE connection_id=", message.connection_id
        )
        return
    end

    -- 同一 Worker 的传输类型固定，TCP 单播和广播都只为本条消息拼一次长度头。
    local frame = envelope_bytes -- WS 库自行封帧，直接使用原始 Envelope。
    if module_state.gateway_config.transport == "tcp" then
        frame = gateway_tcp.pack_frame(envelope_bytes)
    end

    -- 单播已经定位就绪目标，无需生成广播快照。
    if connection then
        write_envelope(connection, frame)
        return
    end

    -- 写入失败后的关闭可能 yield；先固定目标，避免等待期间连接索引变化影响遍历。
    local connections = {} -- 固定广播开始时的就绪集合，等待期间不接纳新的广播目标。
    for _, current_connection in pairs(module_state.connections) do
        if module_state.handshake_module.ready(current_connection.handshake) then
            connections[#connections + 1] = current_connection
        end
    end

    -- 按已固定的目标发送，关闭等待期间仍可能开始停机。
    for _, current_connection in ipairs(connections) do
        if module_state.phase ~= "running" then
            return
        end

        -- 前一条连接关闭期间，这个目标也可能已由其他路径关闭。
        if not current_connection.closed then
            write_envelope(current_connection, frame)
        end
    end
end

--- Listener 停机时逐条关闭本 Worker 登记的连接，清理期间拒绝新接入。
---@return FlyWowResult<GatewayStopResult> 返回本次摘除数，任一关闭失败时附上失败数。
function module_handler.on_stop()
    module_state.phase = "stopping"
    local closed_connections = 0 -- 本次 stop 接手摘除并提交关闭的连接数。
    local close_error_count = 0 -- 本次关闭入口抛出的异常数。
    local first_close_error -- 首条关闭诊断，供 Listener 汇总返回。

    -- stopping 后不再插入新键。关闭等待期间回调可以删除条目，pairs 会跳过已删除的连接。
    for _, connection in pairs(module_state.connections) do

        -- 单个 Socket 关闭异常时继续清理其他连接，并把失败交给 Listener 汇总。
        local close_ok, close_error = pcall(gateway_common.close_connection, module_state, connection, "gateway stopped")
        closed_connections = closed_connections + 1
        if not close_ok then
            close_error_count = close_error_count + 1
            first_close_error = first_close_error or tostring(close_error)
            skynet.error("GATEWAY_CONNECTION_STOP_FAILED connection_id=", connection.connection_id, " error=", tostring(close_error))
        end
    end

    -- 所有连接都已尝试关闭，向 Listener 汇总失败。
    module_state.phase = "stopped"
    if close_error_count > 0 then
        return flywow_result.failure("GATEWAY_STOP_CLOSE_FAILED", first_close_error,
        {
            closed_connections = closed_connections, -- 本次已摘除并提交关闭的连接数。
            close_error_count = close_error_count, -- 底层关闭异常的连接数。
        })
    end

    return flywow_result.success(
    {
        closed_connections = closed_connections, -- 本次已摘除并提交关闭的连接数。
    })
end

skynet.start(function ()
    skynet.dispatch("lua", function(session, source, command, ...)
        if command == "start" then
            local start_result = module_handler.on_start(source, ...)
            if session ~= 0 then
                skynet.retpack(start_result)
            end
            return
        elseif command == "stop" then
            if module_state.phase == "stopping" then
                if session ~= 0 then
                    skynet.retpack(flywow_result.success(
                    {
                        closed_connections = 0, -- 首次 stop 正在清理，重复请求不取得连接关闭所有权。
                    }))
                end
                return
            end

            local stop_result = module_handler.on_stop() -- 汇总本 Worker 的摘除数和关闭错误后再回复 Listener。
            if session ~= 0 then
                skynet.retpack(stop_result)
            end
            skynet.exit()
            return
        elseif command == "send_data" then
            module_handler.on_send_data(...)
            return
        elseif command == "close" then
            module_handler.on_close(...)
            return
        elseif command == "accept_client" then
            module_handler.on_accept_client(...)
            return
        end

        local failure = flywow_result.failure(
            "GATEWAY_WORKER_COMMAND_UNKNOWN",
            "unknown Gateway Worker command: " .. tostring(command)
        )
        if session ~= 0 then
            skynet.retpack(failure)
        end
    end)
end
)
