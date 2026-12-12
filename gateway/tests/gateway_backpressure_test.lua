-- 真实 Listener 与 Worker 接管连接。测试只在服务端 Socket 注入积压，不替换告警、关闭或配额逻辑。
local skynet = require "skynet"
require "skynet.manager"
local socket = require "skynet.socket"
local disconnected = {} -- 当前实例每个连接收到的断开通知次数，跨传输用 epoch 隔离。

--- 发起本机连接，等待服务端实际回复，确保 Worker 已登记告警回调。
---@param port integer 当前 Gateway 绑定的实验端口。
---@param transport string TCP 等待挑战，WebSocket 等待 HTTP Upgrade。
---@return integer client 实验协程持有的客户端 Socket，接入后暂停读取。
local function connect(port, transport)
    local client = assert(socket.open("127.0.0.1", port)) -- 由测试关闭，服务端 fd 由 Worker 管理。
    if transport == "tcp" then
        -- 使用公开的 P-256 基点作为合法 HELLO 公钥，只需收到挑战，无需保存私钥。
        local hello = "\1\1\4" ..
            "\x6b\x17\xd1\xf2\xe1\x2c\x42\x47\xf8\xbc\xe6\xe5\x63\xa4\x40\xf2\x77\x03\x7d\x81\x2d\xeb\x33\xa0\xf4\xa1\x39\x45\xd8\x98\xc2\x96" ..
            "\x4f\xe3\x42\xe2\xfe\x1a\x7f\x9b\x8e\xe7\xeb\x4a\x7c\x0f\x9e\x16\x2b\xce\x33\x57\x6b\x31\x5e\xce\xcb\xb6\x40\x68\x37\xbf\x51\xf5"
        assert(socket.write(client, "\0\67" .. hello))
        assert(socket.read(client, 2) == "\0\99" and socket.read(client, 99))
    else
        assert(socket.write(client, "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"))
        assert(socket.readline(client, "\r\n\r\n"):match("^HTTP/1.1 101"))
    end
    return client
end

skynet.start(function()
    skynet.name(".slow_reader", skynet.self())
    skynet.dispatch("lua", function(_, _, command, message)
        assert(command == "gateway_disconnect")
        local epoch = message.gateway_epoch -- 两个实验实例的连接号均从 1 开始。
        disconnected[epoch] = disconnected[epoch] or {}
        local counts = disconnected[epoch] -- 当前实例按逻辑连接号统计断开事件。
        counts[message.connection_id] = (counts[message.connection_id] or 0) + 1
    end)

    for _, transport in ipairs({"tcp", "websocket"}) do
        local gateway = skynet.newservice("flywow_gateway") -- 每轮启动独立实例，限制为一个名额。
        local started = skynet.call(gateway, "lua", "start",
        {
            host                 = "127.0.0.1",                            -- 仅供本机测试。
            port                 = tonumber(skynet.getenv("test_port")),  -- Python 分配的本机端口。
            transport            = transport,                              -- 本轮使用的传输协议。
            max_clients          = 1,                                      -- 重接入后再多一个连接必须拒绝。
            worker_count         = 1,                                      -- 真实 Worker 独占本轮连接。
            handler_service      = ".slow_reader",                         -- 本 Service 接收断开事件。
            protocol_version     = 4,                                      -- 与 Sample 协议版本一致。
            descriptor_path      = skynet.getenv("GATEWAY_SAMPLE_DESCRIPTOR"), -- 本轮生成的描述文件。
            registry_module      = "world_registry",                       -- 复用样例生成表。
            handshake_timeout_ms = 60000,                                  -- 大于测试超时，避免误把握手到期当成告警。
        })
        assert(started.ok, started.message)

        -- 进程中只打开这一对 TCP 连接，排除测试客户端与监听 Socket。
        local port = started.value.port -- 已成功监听的端口，重接入沿用。
        local client = connect(port, transport)
        local server_fd -- 只向 Worker 的底层 fd 写入，告警由 Skynet 投递给真正的 owner。
        for _, info in ipairs(socket.netstat()) do
            if info.type == "TCP" and info.id ~= client then
                assert(not server_fd)
                server_fd = info.id
            end
        end
        assert(server_fd)

        -- 对端停止读取，分批写到告警触发，避免固定倾倒大量字节。
        local payload = string.rep("x", 65535) -- 只制造传输层积压，客户端不解析这些字节。
        local deadline = skynet.now() + 500 -- 最多等五秒，握手和读取期限均在其后。
        local exists = true -- 连同 CLOSING 状态一起检查，禁止只摘除逻辑连接。
        while exists or not next(disconnected) do
            assert(skynet.now() < deadline, "告警未释放连接或未通知 Handler")
            if exists and not next(disconnected) then
                for _ = 1, 16 do
                    if not socket.write(server_fd, payload) then
                        break
                    end
                end
            end

            -- 让 Socket 线程与 Worker 消费告警，再观察真实 fd 是否仍然存在。
            skynet.sleep(1)
            exists = false
            for _, info in ipairs(socket.netstat()) do
                if info.id == server_fd then
                    exists = true
                end
            end
        end

        -- 归还一次配额后允许重新接入。重复归还会错误放行第三条连接。
        socket.shutdown(client)
        socket.close(client)
        local replacement = connect(port, transport) -- 取得唯一空闲名额。
        local excess = assert(socket.open("127.0.0.1", port)) -- 应由 Listener 在分派前拒绝。
        assert(not socket.read(excess, 1))
        socket.close(excess)
        local stopped = skynet.call(gateway, "lua", "stop") -- 只有重连的连接应由 stop 摘除。
        assert(stopped.ok and stopped.value.closed_connections == 1)
        socket.close(replacement)
        local _, counts = next(disconnected) -- 同一个 Worker 的断开通知应各有一次。
        -- stop 回复和断开通知来自不同 Service，等待已提交的异步通知到达。
        while not counts[2] do
            assert(skynet.now() < deadline, "重连关闭后未收到断开通知")
            skynet.sleep(1)
        end
        assert(counts[1] == 1 and counts[2] == 1 and not counts[3])
        disconnected = {}
        io.write("BACKPRESSURE_RELEASE_OK " .. transport .. "\n")
        io.flush()
    end
    skynet.abort()
end)
