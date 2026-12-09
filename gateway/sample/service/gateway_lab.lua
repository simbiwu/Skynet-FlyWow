local skynet = require "skynet"
require "skynet.manager"

local commands = require("world_registry").command_ids
local handler_name = ".gateway_lab"
local gateway_handle -- 启动协程创建的Gateway 入口，Handler 用它提交回复、公告和关闭。
local players = {} -- Handler 按逻辑连接编号登记的实验玩家，断开通知到达时删除。

--- Worker 投递一条已解码的业务消息后，Handler 登记入场或请求关闭该玩家的连接。
---@param source integer Skynet 分发器提供的消息来源，仅在日志中观察分发 Worker；回复和关闭使用 gateway_handle。
---@param request table Worker 投递的记录，含实例身份、连接编号、命令编号和玩家请求数据。
---@return nil 异步提交入场回复、公告或离场关闭，非法实验身份直接忽略。
local function on_request(source, request)
    local connection_id = request.connection_id -- 本连接的逻辑编号，用于查询登记和定位单播。
    local player_id = request.data.player_id -- 客户端在本实验请求中携带的身份。
    local command_id = request.command_id -- Worker 从信封读出的命令号，用来选择入场或离场。
    local gateway_epoch = request.gateway_epoch -- 原 Gateway 实例身份，回传给 Gateway 校验。

    if command_id == commands.ENTER_WORLD and (player_id == 1 or player_id == 2) then
        -- 登记入场后，将结果交给 Gateway 按连接编号路由。
        players[connection_id] = player_id
        skynet.error("LAB_ENTER player=", player_id, " connection=", connection_id, " worker=", skynet.address(source))
        skynet.send(gateway_handle, "lua", "send_data",
        {
            gateway_epoch = gateway_epoch, -- 沿用本次请求的实例身份。
            connection_id = connection_id, -- 单播只写这一条连接。
            command_id    = commands.ENTER_WORLD, -- Registry 为该命令提供入场响应类型。
            data          = { player_id = player_id }, -- 确认该实验玩家已登记。
        })

        -- 玩家 2 入场时，由 Listener 把场景公告分发给整个 Worker 池。
        if player_id == 2 then
            skynet.send(gateway_handle, "lua", "send_data",
            {
                gateway_epoch = gateway_epoch, -- 限定公告的 Gateway 实例。
                connection_id = 0, -- Listener 使用零号连接标识全实例广播。
                command_id    = commands.WORLD_NOTICE, -- Registry 为该命令提供 Push 类型。
                data          = { scene_id = 7 }, -- 本实验用场景 7 校验接收内容。
            })
        end
    elseif command_id == commands.LEAVE_WORLD and player_id ~= nil and players[connection_id] == player_id then
        -- 只允许从已登记的连接发起自己的离场，Gateway 定位 Worker 后由其摘除。
        skynet.send(gateway_handle, "lua", "close",
        {
            gateway_epoch = gateway_epoch, -- 用原请求身份拒绝旧实例消息。
            connection_id = connection_id, -- 只关闭发送本次离场请求的连接。
        })
    end
end

-- Skynet 初始化 Handler 后，先接通消息入口，再启动会向本 Service 投递的 Gateway。
skynet.start(function()
    skynet.dispatch("lua", function(_, source, command, message)
        if command == "send_data" then
            on_request(source, message)
        elseif command == "gateway_disconnect" then
            local connection_id = message.connection_id -- Worker 已摘除，清理本连接对应的业务登记。
            players[connection_id] = nil
            skynet.error("LAB_DISCONNECT connection=", connection_id)
        end
    end)
    skynet.name(handler_name, skynet.self())

    -- start RPC 返回时才能确定 Worker 和监听端口是否已经就绪。
    gateway_handle = skynet.newservice("flywow_gateway")
    local result = skynet.call(gateway_handle, "lua", "start",
    {
        host                 = "127.0.0.1", -- 只开放本机实验端口。
        port                 = 19021, -- 两种传输轮流使用同一端口。
        transport            = skynet.getenv("GATEWAY_SAMPLE_TRANSPORT"), -- 启动命令选择 tcp 或 websocket。
        worker_count         = 2, -- 本样例用于观察跨 Worker 分发。
        max_clients          = 2, -- 整个实例共用两个名额，包含握手中的连接。
        protocol_version     = 4, -- 业务 Envelope 版本。
        descriptor_path      = skynet.getenv("GATEWAY_SAMPLE_DESCRIPTOR"), -- 启动命令提供构建产物绝对路径。
        registry_module      = "world_registry", -- 协议生成器写出的 Lua 模块。
        handler_service      = handler_name, -- Worker 通过这个名字把请求异步投回来。
        handshake_timeout_ms = 4000, -- 留出可观察的未握手配额释放窗口。
    }) -- 本次启动的 FlyWowResult，失败时保留 code 和 message。

    if not result.ok then
        skynet.error("LAB_START_FAILED ", result.code, " ", result.message)
        -- 给异步日志 Service 一次调度机会，让启动失败诊断在退出前可见。
        skynet.sleep(1)
        skynet.abort()
        return
    end

    -- 业务客户端等到此处输出后才连接。
    skynet.error("LAB_READY ", result.value.transport, " ", result.value.address, ":", result.value.port)
end)
