# FlyWow Gateway

## 文档入口

- 逐节源码讲解进度与反馈：[源码讲解记录](源码讲解记录.md)
- 第一次接入：接入指南.md
- 源码实战教程：[从零掌握 FlyWow Gateway](../../gateway/sample/从零掌握gateway.md)
- 配置复制起点：flywow_gateway_config.example.lua
- 握手合同：握手合同.md

## 职责边界

FlyWow Gateway 是业务无关的 Skynet 接入 Service，负责 TCP/WebSocket 接入、握手、连接生命周期、Envelope 编解码、send_data 转发、指定连接发送、广播和 close 控制。WebSocket ping/pong 由 transport 处理；TCP 心跳由宿主协议定义；idle timeout 按客户端完整业务消息计时。

Gateway 不保存业务请求，不创建 pending，不生成 route_token，不等待 Battle 结果，不判断业务成功、失败或超时，不解释业务错误。

## 模块入口

宿主启动 `flywow_gateway` 并保存其 Gateway handle。该入口持有监听 Socket、连接到 Worker 的路由和实例接纳配额，创建 `flywow_gateway_worker` 并分配连接。每个 Worker 独占自己的连接索引、协议编解码与超时堆。

`gateway/service/` 提供 Service 启动入口。`gateway/lualib/` 提供 `flywow_gateway_config`、`flywow_gateway_handshake`、`flywow_gateway_codec` 等普通 Lua 模块。协议 Registry 由宿主的 Proto 源生成。

## Service 合同

宿主通过 start 注入完整的课程配置和业务 handler：

    -- 先为 handler 注册稳定的本地服务名；名称由宿主选取并避免冲突。
    skynet.name(".my_gateway_handler", skynet.self())
    local gateway = skynet.newservice("flywow_gateway")
    local options = {}
    for key, value in pairs(require "config.gateway_lesson_02") do
        options[key] = value
    end
    options.handler_service = ".my_gateway_handler"
    local start_result = skynet.call(gateway, "lua", "start", options)
    if not start_result.ok then
        skynet.error("Gateway 启动失败：", start_result.code, " ", start_result.message)
        skynet.abort()
        return
    end

Gateway 每次发送时由 Skynet 按名称解析当前注册的 Service；名称未注册期间发送会失败，不排队、不重试。
Gateway 不校验 send_data/close 的回复来源身份；宿主负责控制本地服务访问边界。

handler Service 接收 send_data：

    {
        gateway_epoch = "...",
        connection_id = 123,
        command_id = 1001,
        data = {...},
    }

入站 `send_data` 由持有连接的 Worker 直接发出。Handler 使用消息中的 `gateway_epoch` 和 `connection_id` 标识连接；所有定向回复、主动 Push、广播和关闭都交给启动时保存的 Gateway handle。连接到 Worker 的路由由 Gateway 在接纳时登记、释放时删除，宿主无需保存 `source`。

| 操作 | 消息 | 目标 | 连接身份 |
| --- | --- | --- | --- |
| 定向回复或推送 | `send_data` | Gateway handle | 原 `gateway_epoch` 和正 `connection_id` |
| 实例内广播 | `send_data` | Gateway handle | 当前 `gateway_epoch` 和 `connection_id = 0` |
| 主动关闭 | `close` | Gateway handle | 原 `gateway_epoch` 和正 `connection_id` |

`send_data` 的 `command_id` 与 `data` 决定出站消息类型与内容。`close` 只带实例身份和连接编号。Worker 摘除连接后异步发送 `gateway_disconnect`，同样只携带这两个字段。Handler 应允许从未完成握手或从未发过请求的连接断开。

## 协议合同

各课程共用的传输类型为 `battle.transport.v1.Envelope`；业务命令与消息由课程各自定义。客户端 Envelope 只包含：

    message Envelope {
      uint32 protocol_version = 1;
      uint32 command = 2;
      bytes body = 3;
    }

客户端只根据 command 选择消息类型。协议不定义 request_id，也不要求 Gateway 保存请求响应关联。

registry 由构建阶段根据 CommandId 和消息定义生成，Codec 初始化时校验并独占查询其中按数字 command ID 索引的 `commands`，不再建立第二份索引；生成文件仍提供 `command_ids`，供宿主业务代码按枚举名称引用命令号：

- XxxRequest 与 XxxResponse 都存在：请求-响应命令
- 只有 XxxRequest：单向请求命令
- 只有 XxxResponse：服务端主动下发命令

## Native 握手与传输结果

Native 的 `create_context`、`verify` 和 `close` 均返回 FlyWowResult。创建成功时取得 context 和 challenge，验证成功时取得 SERVER_READY 字节串。传输层 `write_frame` 返回 FlyWowResult，写入失败码为 `TRANSPORT_WRITE_FAILED`。

## 传输失败

Gateway 只处理本地传输结果：

- 未知连接、旧 gateway_epoch 或未握手连接：丢弃
- 编码失败：记录错误并拒绝本次发送
- Socket 写失败：摘除连接并关闭 transport
- Battle 业务失败、业务超时、重试和顺序：由业务 Service 负责

Gateway 不按请求条数维护每秒接纳窗口，也不根据全实例请求总数关闭当前来源连接。业务请求频率和业务处理容量由宿主按自身合同处理。

## 接纳与配置

宿主必须显式提供正整数 `max_clients`。Listener 从分派给 Worker 之前开始占用配额，握手中的连接也占用配额。达到上限时拒绝新连接。若 `accept_client` 投递立即失败，Listener 删除路由、归还配额并关闭尚未接管的 fd。投递成功只表示消息已入队，之后由 Worker 摘除连接时通知 Listener 归还配额。`worker_count` 缺省取当前 Skynet Node 的 `thread`，显式配置范围为 1 到 `thread`。

监听使用 socket.listen(host, port)，backlog 由固定 Skynet 默认处理（当前为 32）。TCP/WS 共用 65535 字节业务 Envelope 上限，不提供帧长配置。三项超时继续以毫秒配置，均校验为正整数，不施加额外的时钟周期上限。

## Transport

TCP 使用 uint16 big-endian 长度和 Envelope bytes；Gateway 在读取完整 body 前校验 TCP 长度头。固定协议上限 65535 字节限制单条业务 Envelope 的大小，不限制底层传输层接收内存，也不提供传输内存硬上限。WebSocket 使用明文 `ws`，TLS/WSS 由宿主外部终止；底层使用 Skynet 固定 http.websocket，复用相同 Envelope 和 registry。WebSocket 的 ping/pong、fragment 和 close frame 由底层 transport 处理；TCP 应用层心跳由宿主协议按 command 定义。

收到 Skynet 非零写缓冲 warning 时，Gateway 摘除对应连接，先用 socket.shutdown 丢弃待发送积压，再清理 Socket/WebSocket 本地记录；size=0 为恢复通知，忽略。固定 Skynet 首次约在 1 MiB 积压时告警，该机制不是精确内存硬上限。

握手、读取和空闲期限均以毫秒配置。Worker 为每条连接在堆中登记最早生效的期限，每 100ms 检查堆顶；相同的有效截止时间不重复调整堆。握手总期限从连接接纳开始，握手确认后切换到业务空闲期限。TCP 在帧头和帧体读取前分别登记期限，无等待的解码和投递期间不反复切换堆项，WebSocket 的读取期限覆盖 HTTP Upgrade。完整客户端业务消息刷新空闲时间，传输层 ping/pong 和服务端 Push 不刷新。

## 连接广播

connection_id=0 的广播只作用于当前 Gateway 实例。每个 Worker 编码一次 Envelope，TCP 还会为本次发送拼一次长度头，所有目标复用完整帧。多 Gateway 节点的全局广播由上层节点管理器负责向每个 Gateway 实例分别发送 send_data。Gateway 不保存跨节点业务状态。

## 启动失败与重试

`start` 仅接受 `created` 状态。宿主配置校验失败时仍处于 `created`，可以修正配置后重试。配置通过后进入 `starting`，依次创建并初始化 Worker，随后绑定并启动监听。Worker 创建、初始化或监听失败时，Listener 尝试回收本轮已创建的资源，进入 `stopped`。再次启动需要创建新的 Listener 实例。

启动期间收到首次 `stop` 时，启动协程负责关闭已绑定的监听 fd 并停止本轮创建的 Worker。`start` 返回原始启动错误或 `GATEWAY_START_INTERRUPTED`，等待中的 `stop` 返回清理结果。

## 关闭连接

业务通过 close 请求关闭指定连接。Gateway 校验当前 gateway_epoch 和 connection_id，先摘除连接，再关闭底层 TCP/WebSocket。关闭不取消 Battle 已经接纳的业务操作。

宿主调用 Gateway 的 stop RPC 时，首个调用负责关闭监听与全部活动连接；Socket 关闭可能 yield，期间到达的重复 stop 立即成功返回 closed_connections=0，不等待或共享首次结果；此返回不表示首次停止已完成。停止完成后的重复调用返回成功且 `closed_connections=0`。

`closed_connections` 统计监听关闭之后，各 Worker 在本次 stop 中首次摘除并提交关闭的连接总数。此前已经由 TCP 会话、超时或回调摘除的连接不计入；底层关闭失败仍计入，并通过 `GATEWAY_STOP_CLOSE_FAILED` 的 details 返回计数，因此它不代表 transport 关闭成功数量。

监听关闭抛错时仍会尝试停止全部 Worker。首次 `stop` 失败时，`details.close_error_count` 合计监听关闭、连接关闭和 Worker 停止 RPC 的错误次数，`message` 保留第一条诊断。

## 生成与验证

运行时不读取 proto，也不 require 宿主的固定 config.gateway。每个课程构建入口使用固定 protoc 生成本课 descriptor，并调用 gateway/tools/generate_gateway_registry.py 生成 protocol_registry_<course>.lua；宿主 composition root 选择课程配置并显式传入 start。协议源、descriptor、Registry 和客户端生成物必须来自同一协议版本。

当前课程协议版本为4：Gateway不读取、生成或回传request_id。定向Push通过正connection_id投递，0广播；两者都必须匹配当前gateway_epoch与ready连接。业务需要的序号/幂等/关联保留在data中，由宿主负责。

当前多 Worker 版本的本地接入与故障观察步骤见[源码实战教程](../../gateway/sample/从零掌握gateway.md)。

独立 Lua 握手测试通过 `SKYNET_JEMALLOC` 指定宿主的 jemalloc 动态库，测试驱动仅在启动独立 Lua 子进程时设置 `LD_PRELOAD`。Skynet 已导出分配器符号，全局预加载另一份 jemalloc 会影响背压测试和真实服务。

## 双向 Proxy 的接入

内部 Service 之间按消息命令区分方向。使用同一 Proxy 接收 Worker 请求与远端 Battle 回包时，Worker 入站使用 `send_data`，Battle 回包可使用宿主定义的 `send_response`。Proxy 将回包以 `send_data` 提交给 Gateway handle，避免按发送方 handle 推断方向。内部命令调整需要 Proxy 与 Battle 调用方一起部署。
