# 从零掌握 Gateway 多 Worker 实战

玩家 A 和 B 进入同一个场景。每人只收到自己的入场回复，B 进入时两人都收到场景 7 的公告，B 离场后 A 继续请求。这个实验把连接归属、业务投递与广播的责任落到真实运行结果上。

课程使用当前 WSL 工作区的 Gateway 源码，FlyWow 当前分支为 main，宿主为 main。需要 Linux、Python 3、Node.js 22、CMake、C++17、OpenSSL 3 开发包，以及宿主已经构建的 Skynet 和 lua-protobuf。基础版本沿用宿主固定的 Skynet v1.8.0 与其 Lua 5.4.7。所有业务文件集中在本目录。客户端使用 Node 同时观察 TCP 与 WebSocket，握手复用 H5 SDK。实验玩家编号只用于观察消息，不承担账号认证。

## 第一阶段　建立空工程并生成协议

先创建一个空目录作为自己的教学工程。以下 SAMPLE 指向自己的目录即可，完成品目录为 FlyWow 下的 gateway/sample。每个终端都先执行变量设置，REPO 按自己的宿主路径填写。这些命令可以从任意目录执行。

~~~bash
REPO=/home/simbi/workspace/skynet-battle-navigation-commercial-learning
export LAB_SERVER="$REPO/server"
export LAB_FLYWOW="$LAB_SERVER/third_party/skynet-flywow"
export LAB_GENERATED="$LAB_FLYWOW/build/gateway-new-sample"
export GATEWAY_SAMPLE_DESCRIPTOR="$LAB_GENERATED/world.pb"
export GATEWAY_SAMPLE_TRANSPORT=websocket
SAMPLE="$LAB_FLYWOW/gateway/sample"
SKYNET="$LAB_SERVER/third_party/skynet"
PROTOCOL="$REPO/shared/protocol"
mkdir -p "$SAMPLE/proto" "$SAMPLE/service" "$LAB_GENERATED"
~~~

export 把变量交给后续子进程。双引号内的变量展开保持路径为一个参数。mkdir 的 -p 同时建立缺失的父目录，已有目录可继续使用。LAB_GENERATED 保存构建产物，业务源码始终保存在 SAMPLE。

先创建 SAMPLE/proto/world.proto。ENTER_WORLD 的请求和响应共享命令 1，WORLD_NOTICE 只有响应，LEAVE_WORLD 只有请求。协议生成工具按枚举名找到对应的 Request/Response 消息。

~~~protobuf
syntax = "proto3";
package gateway.lab;

enum CommandId {
  COMMAND_UNSPECIFIED = 0;
  ENTER_WORLD = 1;
  WORLD_NOTICE = 2;
  LEAVE_WORLD = 3;
}

message EnterWorldRequest {
  uint32 player_id = 1; // 本地实验身份，客户端传入 1 或 2。
}

message EnterWorldResponse {
  uint32 player_id = 1; // 回显已登记的玩家。
}

message WorldNoticeResponse {
  uint32 scene_id = 1; // 本次实验的场景编号。
}

message LeaveWorldRequest {
  uint32 player_id = 1; // 必须与本连接登记的玩家一致。
}
~~~

外层复用宿主 shared/protocol/wire_header.proto 的 battle.transport.v1.Envelope，三个字段是 protocol_version、command 和 body。业务版本为 4，握手版本独立为 1。先运行构建命令，再继续创建 Service。

~~~bash
bash "$LAB_FLYWOW/scripts/build_flywow.sh" "$SKYNET" gateway
"$LAB_SERVER/third_party/protoc-36.2/bin/protoc" -I "$PROTOCOL" -I "$SAMPLE/proto" --descriptor_set_out="$GATEWAY_SAMPLE_DESCRIPTOR" "$PROTOCOL/wire_header.proto" "$SAMPLE/proto/world.proto"
python3 "$LAB_FLYWOW/gateway/tools/generate_gateway_registry.py" --proto "$SAMPLE/proto/world.proto" --envelope-type .battle.transport.v1.Envelope --output "$LAB_GENERATED/world_registry.lua"
~~~

protoc 的 -I 指定协议搜索目录，--descriptor_set_out 指定描述文件输出，两条位置参数列出本次需要的协议。Registry 工具的 --proto 指定业务协议，--envelope-type 指定共享信封全名，--output 指定 Lua 输出模块。检查 world_registry.lua 中命令 1 的两种消息类型、命令 2 的响应类型和命令 3 的请求类型。修改协议后重新执行两条生成命令，运行时 Worker 只加载产物。

如果宿主缺少前置构建产物，在 REPO/server/scripts/linux 下按顺序运行 bootstrap_protocol_tools.sh、build_skynet.sh、build_lua_protobuf.sh。它们均通过 bash 加绝对路径调用，无位置参数。Native 构建最后应输出 FLYWOW_BUILD_OK，缺少 OpenSSL 头文件时先补齐系统开发包。

## 第二阶段　亲手组装 Handler、Listener 和两个 Worker

创建 SAMPLE/skynet_config.lua。start 选择业务入口，luaservice 搜索 Service，lua_path 搜索普通模块，lua_cpath 搜索 Native 模块。Skynet 配置加载器展开 OS 环境变量，Service 使用 skynet.getenv 读取配置环境。下面最后两行是这两个环境之间的明确接入。

~~~lua
-- Skynet 配置加载器展开 $LAB_SERVER、$LAB_FLYWOW 和 $LAB_GENERATED。
local server_root = "$LAB_SERVER"
local flywow_root = "$LAB_FLYWOW"
local generated_root = "$LAB_GENERATED"
local skynet_root = server_root .. "/third_party/skynet"

thread = 4
harbor = 0
bootstrap = "snlua bootstrap"
start = "gateway_lab"
lualoader = skynet_root .. "/lualib/loader.lua"

luaservice = "./service/?.lua;"
    .. flywow_root .. "/gateway/service/?.lua;"
    .. skynet_root .. "/service/?.lua"
lua_path = generated_root .. "/?.lua;"
    .. skynet_root .. "/lualib/?.lua;"
    .. skynet_root .. "/lualib/?/init.lua;"
    .. flywow_root .. "/common/lualib/?.lua;"
    .. flywow_root .. "/gateway/lualib/?.lua"
lua_cpath = flywow_root .. "/build/native/?.so;"
    .. server_root .. "/third_party/lua-protobuf-runtime/?.so;"
    .. skynet_root .. "/luaclib/?.so"
cpath = skynet_root .. "/cservice/?.so"
-- OS 环境变量经配置加载器进入 Skynet 环境，Service 才能用 skynet.getenv 读取。
GATEWAY_SAMPLE_TRANSPORT = "$GATEWAY_SAMPLE_TRANSPORT"
GATEWAY_SAMPLE_DESCRIPTOR = "$GATEWAY_SAMPLE_DESCRIPTOR"
~~~

创建 SAMPLE/service/gateway_lab.lua。这个 Service 同时承担样例组装入口和业务 Handler。先注册分发回调和本地名字，再启动 Listener 并等待 start RPC。Gateway 当前接入合同要求已注册的 handler_service 名称。

~~~lua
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
~~~

启动前先核对三份状态的归属。Handler 的 players 保存业务登记。Gateway 入口保存 Worker 池、监听 fd、实例身份、连接编号分配器、连接路由和全局配额。每个 Worker 的 Lua State 独占其连接、握手上下文、Codec 与超时堆。

skynet.call 会等待启动回复并 yield 当前协程，其他 Service 可以继续调度。skynet.send 提交消息后继续执行，业务处理结果没有由 send 返回。多个 Worker 是多个 Service，Skynet 的 OS worker thread 可以调度不同 Service。单个 Service 内的 Lua 在 yield 点交错推进，同一连接的协程数量也不能用于推断线程数量。

现在启动前台进程。cd 把相对 service 路径固定到教学工程，&& 只在切换成功后启动。看到 LAB_READY 后保留终端运行，在另一终端进入下一阶段。

~~~bash
cd "$SAMPLE" && "$SKYNET/skynet" skynet_config.lua
~~~

若启动失败，先查看 LAB_START_FAILED 的 code 和 message。Registry 加载失败检查 lua_path，descriptor 错误检查绝对路径，Native 加载失败检查构建输出和 lua_cpath。当前 WSL 验证无需设置 LD_PRELOAD。

## 第三阶段　双玩家 WebSocket 实验

创建 SAMPLE/client.mjs。此文件的两个入口共用业务数据，WebSocket 使用 connectGateway，TCP 使用 HandshakeClient。业务编解码限定本实验的单字节整数，实际项目按自己的 schema 生成完整客户端协议代码。

~~~javascript
import assert from "node:assert/strict";
import { once } from "node:events";
import { createConnection } from "node:net";
import { pathToFileURL } from "node:url";
import { connectGateway, HandshakeClient } from "../clients/h5/handshake.mjs";

const host = "127.0.0.1";
const port = 19021;
const version = 4;
const enter = 1;
const notice = 2;
const leave = 3;

// 样例只发 field 1 的单字节 uint32。完整 Protobuf 应由对应生成代码处理。
function request(command, player) {
    return Uint8Array.of(8, version, 16, command, 26, 2, 8, player);
}

// 回包仍是三字段 Envelope。字段顺序由服务端编码器决定。
function decode(bytes) {
    const fields = new Map();
    for (let offset = 0; offset < bytes.length;) {
        const tag = bytes[offset++];
        assert(!fields.has(tag));
        if (tag === 8 || tag === 16) {
            fields.set(tag, bytes[offset++]);
        } else {
            assert.equal(tag, 26);
            assert.equal(bytes[offset++], 2);
            assert.equal(bytes[offset++], 8);
            fields.set(tag, bytes[offset++]);
        }
    }
    assert.equal(fields.get(8), version);
    assert(Number.isInteger(fields.get(26)));
    return [fields.get(16), fields.get(26)];
}

// 校验入场和公告能以任意顺序到达。同一命令重复或收到别人回包都会失败。
function verify(response, expected) {
    const [command, value] = response;
    assert(expected.has(command), "收到意外或重复命令 " + command);
    assert.equal(value, expected.get(command));
    expected.delete(command);
}

// SDK 把 WebSocket binary message 交给回调。先确认 A 入场，再发起 B 入场。
async function runWebSocket() {
    const readyA = Promise.withResolvers();
    const doneA = Promise.withResolvers();
    const doneB = Promise.withResolvers();
    const connections = [];
    const expectedA = new Map([[enter, 1], [notice, 7]]);
    const expectedB = new Map([[enter, 2], [notice, 7]]);
    try {
        const a = await connectGateway("ws://" + host + ":" + port, {
            onmessage(bytes) {
                try {
                    const response = decode(bytes);
                    verify(response, expectedA);
                    if (response[0] === enter) readyA.resolve();
                    if (expectedA.size === 0) doneA.resolve();
                } catch (error) {
                    readyA.reject(error);
                    doneA.reject(error);
                }
            },
        });
        connections.push(a);
        a.send(request(enter, 1));
        await readyA.promise;
        const b = await connectGateway("ws://" + host + ":" + port, {
            onmessage(bytes) {
                try {
                    verify(decode(bytes), expectedB);
                    if (expectedB.size === 0) doneB.resolve();
                } catch (error) {
                    doneB.reject(error);
                }
            },
        });
        connections.push(b);
        b.send(request(enter, 2));
        await Promise.all([doneA.promise, doneB.promise]);
        console.log("GATEWAY_WS_SAMPLE_OK players=2 scene=7");
    } finally {
        for (const connection of connections) connection.close();
    }
}

// TCP 的 chunk 可以切断一帧或包含多帧。按大端长度切出完整 payload，保留剩余字节。
async function* readFrames(socket) {
    let pending = Buffer.alloc(0);
    for await (const chunk of socket) {
        pending = Buffer.concat([pending, chunk]);
        while (pending.length >= 2) {
            const size = pending.readUInt16BE();
            assert(size > 0, "不允许空帧");
            if (pending.length < size + 2) break;
            yield pending.subarray(2, size + 2);
            pending = pending.subarray(size + 2);
        }
    }
    assert.equal(pending.length, 0, "EOF 前还有未读满的帧");
}

// 建立一个真实 TCP 连接。调用者可选择完成握手，或保留待握手状态做配额实验。
async function openTcp(connections, targetPort = port) {
    const socket = createConnection({ host, port: targetPort });
    connections.push(socket);
    // async iterator 会把 Socket 错误传给读帧方。此监听覆盖读帧前的事件空窗。
    socket.on("error", () => {});
    await once(socket, "connect");
    return { socket, frames: readFrames(socket) };
}

function sendFrame(connection, bytes) {
    const header = Buffer.alloc(2);
    header.writeUInt16BE(bytes.length);
    connection.socket.write(Buffer.concat([header, bytes]));
}

async function receiveFrame(connection) {
    const frame = await connection.frames.next();
    assert(!frame.done, "收到预期帧前已 EOF");
    return frame.value;
}

// 复用 H5 SDK 导出的握手状态机。TCP 自己只负责传输每条握手载荷。
async function handshake(connection) {
    const client = new HandshakeClient();
    try {
        sendFrame(connection, await client.begin());
        sendFrame(connection, await client.respond(await receiveFrame(connection)));
        await client.complete(await receiveFrame(connection));
    } finally {
        client.close();
    }
}

// 测试与样例共用真实握手入口。失败时销毁本函数创建的连接，避免调用方拿不到句柄却遗留 Socket。
export async function connectTcp(targetPort = port, connections = []) {
    const connection = await openTcp(connections, targetPort);
    try {
        await handshake(connection);
        return connection;
    } catch (error) {
        connection.socket.destroy();
        throw error;
    }
}

async function runTcp(mode) {
    const connections = [];
    try {
        const a = await connectTcp(port, connections);
        sendFrame(a, request(enter, 1));
        assert.deepEqual(decode(await receiveFrame(a)), [enter, 1]);

        if (mode === "tcp-failures") {
            // A 占一个名额，第二个连接只完成 TCP connect。第三个连接应立即被拒绝。
            const pending = await openTcp(connections);
            const excess = await openTcp(connections);
            const start = performance.now();
            assert((await excess.frames.next()).done, "超出配额的连接应 EOF");
            assert(performance.now() - start < 2500, "超额连接应该立即释放");
            assert((await pending.frames.next()).done, "停在 HELLO 前的连接应在握手超时后 EOF");
            assert(performance.now() - start >= 2500, "第二个连接应该等到握手超时才释放");
        }

        // 定向回包和 Gateway 广播异步到达，两条链路分别校验。
        const b = await connectTcp(port, connections);
        sendFrame(b, request(enter, 2));
        assert.deepEqual(decode(await receiveFrame(a)), [notice, 7]);
        const expectedB = new Map([[enter, 2], [notice, 7]]);
        verify(decode(await receiveFrame(b)), expectedB);
        verify(decode(await receiveFrame(b)), expectedB);

        // B 请求离场后必须收到干净的 EOF，A 仍可完成一次请求往返。
        sendFrame(b, request(leave, 2));
        assert((await b.frames.next()).done, "B 离场后应 EOF");
        sendFrame(a, request(enter, 1));
        assert.deepEqual(decode(await receiveFrame(a)), [enter, 1]);
        console.log(mode === "tcp" ? "GATEWAY_TCP_SAMPLE_OK" : "GATEWAY_TCP_FAILURES_OK");
    } finally {
        for (const socket of connections) socket.destroy();
    }
}

// 导入 connectTcp 做失败测试时不启动样例；只有显式运行此文件才进入 CLI。
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    const mode = process.argv[2] ?? "websocket";
    const timeout = setTimeout(() => {
        console.error("等待实验消息超时，请核对 LAB_READY 和服务端连接日志");
        process.exit(1);
    }, 15000);
    try {
        if (mode === "websocket") {
            await runWebSocket();
        } else {
            assert(mode === "tcp" || mode === "tcp-failures", "模式应为 websocket、tcp 或 tcp-failures");
            await runTcp(mode);
        }
    } finally {
        clearTimeout(timeout);
    }
}
~~~

在第二终端设置第一阶段变量后运行。成功标记应为 GATEWAY_WS_SAMPLE_OK players=2 scene=7。

~~~bash
node "$SAMPLE/client.mjs" websocket
~~~

先观察两条 LAB_ENTER 中的 worker 地址。此次验证分别为 :0000000a 和 :0000000b，地址以当次输出为准。Listener 用 fd % worker_count + 1 分配连接，并非按连接编号轮询。若两人碰巧落在同一个 Worker，可重启再观察分配。

现在沿 B 的入场请求追踪当前源码。客户端先等待 connectGateway Promise 完成，再发送 08 04 10 01 1a 02 08 02。前六字节是版本 4、命令 1、body 长度 2，末尾 08 02 是玩家 2。

1. gateway/service/flywow_gateway.lua 的 on_accept 在 Listener 中分配逻辑编号并先占配额，再 send accept_client 给选定 Worker。Handler 始终看不到底层 fd。
2. Worker 的 on_accept_client 建立本地连接状态。WebSocket 接入进入 gateway/lualib/flywow_ws_handler.lua，完整二进制消息和 TCP 去掉长度头后的帧体都交给 Worker 的 process_frame。
3. 未 ready 时进入 process_handshake。HELLO 67 字节、CHALLENGE 99 字节、PROOF 与 READY 各 33 字节。gateway/lualib/flywow_gateway_handshake.lua 驱动状态，Native 执行 P-256、HKDF 和 HMAC。SERVER_READY 提交写入后 Worker confirm，释放握手临时资源。客户端验证服务端证明后 Promise 完成，调用者恢复并发送业务。
4. ready 后进入 Worker 的 dispatch_payload，Codec 解 Envelope、检查版本与命令、按 Registry 解 body，然后异步 send_data 给 Handler。Handler 的 source 是该 Worker handle。
5. 回到 gateway_lab.lua 的 on_request。Handler 登记玩家，向 gateway_handle 发正 connection_id 的 send_data。Gateway 从连接路由表定位 Worker，再异步转发。Worker 的 on_send_data 校验 epoch、连接与 ready，编码后写该连接。
6. 同一次业务处理向 gateway_handle 发 connection_id=0 的公告。Listener 的 on_send_data 遍历 Worker 池并异步转发，每个 Worker 编码一次，再写自己的就绪连接。两条路径独立推进，客户端按命令分别核对结果。

广播覆盖实例中所有 ready 连接。样例仅有同场景的两个玩家，场景成员筛选属于业务接入时需要定义的职责。gateway_epoch 区分 Listener 实例，connection_id 只在该实例内标识连接。业务转交其他 Service 时，保留 gateway_epoch 和 connection_id；回包统一交给 Gateway handle，宿主无需保存来源 Worker。

## 第四阶段　TCP 分帧、离场和断开清理

在前台服务终端按 Ctrl+C，等待退出，然后更改传输并重新启动。TCP 与 WebSocket 轮流使用 19021。

~~~bash
export GATEWAY_SAMPLE_TRANSPORT=tcp
cd "$SAMPLE" && "$SKYNET/skynet" skynet_config.lua
~~~

第二终端运行，成功标记应为 GATEWAY_TCP_SAMPLE_OK。

~~~bash
node "$SAMPLE/client.mjs" tcp
~~~

TCP 没有消息边界。客户端 sendFrame 添加 uint16 大端长度头，readFrames 累积 chunk 并按长度产出完整载荷。Worker 的 run_tcp_session 经 gateway/lualib/flywow_gateway_tcp.lua 读满帧，再回到同一握手或业务入口。网络分片与粘包不会改变业务消息边界，长度不含头，业务 Envelope 上限为 65535 字节。

B 发送 LEAVE_WORLD 后，Handler 核对连接登记的玩家，再向 Gateway handle 发 close，由其定位 Worker。Worker 的 on_close 调用 gateway_common.close_connection，detach_connection 先标记 closed、移除超时堆与连接索引、释放握手状态，再携带 connection_id 发送 connection_released 给 Gateway 入口，删除路由并归还名额、send gateway_disconnect 给 Handler。随后关闭底层 Socket，关闭可能 yield。

Handler 收到断开通知才删除自己的 players 项。握手中断开的连接也可能从未入场，删除空项仍成立。客户端等待 B 的 EOF，再让 A 完成一次入场请求，用两项观察一起验证关闭对象与剩余连接可用性。

## 第五阶段　全局配额与握手超时实验

保持 TCP 服务运行，等前一实验的断开日志出现后运行。成功标记应为 GATEWAY_TCP_FAILURES_OK。

~~~bash
node "$SAMPLE/client.mjs" tcp-failures
~~~

初始条件是没有遗留客户端。A 完成握手并入场，占一个配额。第二条 TCP 连接只 connect，停在 HELLO 之前，占第二个配额。第三条连接到来时 Listener 的 max_clients 检查直接关闭，客户端观察快速 EOF。第二条连接由 Worker 的握手期限检查约四秒后关闭，客户端等待其 EOF，然后重新接入 B 并完成双人业务。

握手超时从连接登记开始计算，WebSocket Upgrade 也包含在内，消息不会刷新期限。read_timeout_ms 限制定长读取或 Upgrade，idle_timeout_ms 观察完整客户端业务消息，Push 与 WebSocket ping/pong 不刷新业务空闲。时间比较使用 common 的单调毫秒时钟，Skynet 调度 Tick 为 10ms，实际触发受调度影响。

归还名额通过异步消息到达 Listener。日志中的 connection timeout、LAB_DISCONNECT 与后续入场可帮助定位生命周期。高负载造成实验时序阈值失败时，先看服务日志和实际关闭时间。

## 第六阶段　启动故障与停止流程

先停止服务，把 gateway_lab.lua 的 registry_module 临时改为 missing_world_registry，再启动。Worker 的 initialize_worker 在 require 边界产生 GATEWAY_REGISTRY_LOAD_FAILED，Listener 的失败路径 stop_workers 回收本次创建的 Worker，宿主记录 LAB_START_FAILED 并退出。应看不到 LAB_READY。恢复 world_registry，重新启动并重复任意正常客户端实验。本次已实测这个启动故障，执行前恢复干净的客户端状态。

阅读 Listener 的 on_stop。正式宿主通过 skynet.call(gateway_handle, "lua", "stop") 等待停止结果，先关监听，再停止 Worker 并汇总 closed_connections。Worker 逐条摘除连接，关闭失败通过结果汇总。样例的前台 Ctrl+C 结束整个实验进程，正式宿主需要按自己的停机入口调用该 RPC 并检查 ok。

配置校验失败发生在启动前，可修正配置后在原 Listener 重试。进入启动阶段后的依赖或监听失败，重新创建 Listener。epoch 随新实例建立，旧实例的迟到出站消息在 Gateway 入口被忽略。

## 综合验收与维护

完成后应能亲手从空目录创建这四个文件和协议产物，解释一次请求经过哪些 Service，以及回复如何经 Gateway 定位 Worker、公告如何分发给 Worker 池。按 WebSocket、TCP、TCP 故障模式顺序重做，核对标记、Worker 地址、B 的 EOF、A 的继续收发以及超时连接的名额释放。

本次 WSL 实测已完成 Native Gateway 构建、协议生成、WebSocket 双 Worker 单播与广播、TCP 离场与剩余连接往返、全局配额拒绝和握手超时后再次接入。启动 Registry 缺失故障也已实测，stop RPC、Unity 客户端和压力性能仍需各自验证。性能数值不能由 Worker 数量直接推导。

排查时先区分启动未 ready、握手未完成、业务未投递和出站未到达。对应查看 LAB_START_FAILED、Gateway 连接事件、LAB_ENTER 的 Worker 地址，以及客户端按命令校验的断言。使用连接编号关联同次运行的日志，跨重启同时核对实例身份。

新版收发合同中，Worker 直投 Handler，所有出站命令都交 Gateway handle。维护者也可从任意目录运行 `python3 /absolute/path/to/flywow/gateway/tests/run_gateway_sample.py`，自动生成 Sample 协议并执行两种传输及配额／超时实验；依赖使用所在宿主的固定构建产物。
