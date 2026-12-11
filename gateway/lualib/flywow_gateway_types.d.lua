---@meta

--- Gateway 跨文件使用的数据合同，供 LuaLS 分析。

---@alias GatewayTransport "tcp"|"websocket"

---@class GatewayNativeError
---@field code string Native 参数、证明或生命周期错误码。
---@field message string 诊断文本；不得解析它决定握手流程。

---@class GatewayCryptoContext
---@field close fun(self: GatewayCryptoContext): FlyWowResult<nil> 清除 Native 握手资源。
---@field verify fun(self: GatewayCryptoContext, proof: string): FlyWowResult<string> 校验证明，成功 value 为 READY，失败携带稳定 code/message。

--- 每条连接独占的握手状态，由 Worker 持有。
---@class HandshakeContext
---@field phase "hello"|"proof"|"confirm"|"ready"|"closed" 当前握手阶段。
---@field started_ms integer 连接接纳时的单调毫秒读数，握手消息不会刷新。
---@field crypto_context GatewayCryptoContext|nil HELLO 成功后保存的 Native 对象。confirm 或 close 释放对象持有的资源并清空引用。

---@class HandshakeOutput
---@field response_bytes string 当前阶段需写回客户端的完整握手消息。
---@field needs_confirmation boolean true 表示 SERVER_READY 写成功后还须提交 ready。

---@class GatewayConnection
---@field handshake HandshakeContext 当前连接独占的握手状态。
---@field connection_id integer Gateway 单调递增逻辑连接编号。
---@field fd integer Gateway 独占的底层 Socket fd；不传给业务。
---@field peer string Listener 收到的对端地址，供 Worker 接入 WebSocket 使用。
---@field transport GatewayTransport 当前传输类型。
---@field closed boolean 是否已从连接表摘除。
---@field read_started_ms? integer TCP 定长读取或 WebSocket Upgrade 的单调毫秒起点，nil 表示没有等待中的读取。
---@field last_message_at_ms? integer 握手确认或最近一条完整客户端业务消息的单调毫秒读数，用于判断业务空闲。

---@alias GatewayEventKind "open"|"ready"|"close"|"error"|"warning"

---@class GatewayEvent
---@field kind GatewayEventKind 连接生命周期、协议或资源边界事件类型。
---@field code? string 稳定诊断类别；不携带业务错误合同。
---@field message? string 面向运维的诊断文本，不作为业务响应。
---@field connection_id? integer 当前 Gateway 实例内的逻辑连接编号。

---@class GatewayStartConfig
---@field host? string 监听地址；缺省绑定 127.0.0.1。
---@field port integer 必需监听端口，范围 1..65535。
---@field transport? GatewayTransport 缺省 tcp；实例运行期间不切换。
---@field handler_service string 已注册的本地 Skynet Service 名，用于投递业务请求。
---@field descriptor_path string 宿主构建生成的 Protobuf descriptor 文件路径。
---@field registry_module string 已生成的协议 registry 模块名。
---@field protocol_version integer Envelope 使用的协议版本。
---@field read_timeout_ms? integer TCP 定长读取或 WebSocket Upgrade 的读取上限，单位毫秒；默认 30000。
---@field idle_timeout_ms? integer 客户端完整业务消息空闲上限，单位毫秒；默认 300000；WebSocket ping/pong 和服务端 Push 不重置。
---@field handshake_timeout_ms? integer 从连接登记起算的握手总期限，单位毫秒；默认 10000。
---@field max_clients integer 宿主显式提供的实例接纳配额，正整数；包含尚未完成握手的连接。
---@field worker_count? integer Worker 数；缺省取当前 Node 的 thread，范围为 1 到 thread。

--- 通过 normalize_config 校验的配置，默认值已经补齐。
---@class GatewayConfig
---@field host string 监听地址。
---@field port integer 必需监听端口，范围 1..65535。
---@field transport GatewayTransport 缺省 tcp；实例运行期间不切换。
---@field handler_service string 已注册的本地 Skynet Service 名，用于投递业务请求。
---@field descriptor_path string 宿主构建生成的 Protobuf descriptor 文件路径。
---@field registry_module string 已生成的协议 registry 模块名。
---@field protocol_version integer Envelope 使用的协议版本。
---@field read_timeout_ms integer TCP 定长读取或 WebSocket Upgrade 的读取上限，单位毫秒。
---@field idle_timeout_ms integer 客户端完整业务消息空闲上限，单位毫秒。
---@field handshake_timeout_ms integer 从连接登记起算的握手总期限，单位毫秒。
---@field max_clients integer 宿主显式提供的实例接纳配额，正整数；包含尚未完成握手的连接。
---@field worker_count integer Worker 数。

---@class GatewayStartResult
---@field address string 实际监听地址。
---@field port integer 实际监听端口。
---@field transport GatewayTransport 实例使用的传输协议。

---@class GatewayStopResult
---@field closed_connections integer 本次 stop 由各 Worker 首次摘除并提交关闭的连接总数。

---@class GatewayOutboundMessage
---@field gateway_epoch string Gateway 启动时生成的身份，拒绝前一实例迟到的响应。
---@field connection_id integer 正数由 Gateway 路由给所属 Worker，0 表示广播给实例内已就绪连接。
---@field command_id integer registry 中声明 response_type 的正整数命令 ID。
---@field data table 已构造的业务 response 或主动 Push message；Gateway 只负责编码。

---@class GatewayCloseRequest
---@field gateway_epoch string Gateway 启动时生成的身份，用于拒绝旧实例的迟到关闭命令。
---@field connection_id integer 当前实例的逻辑连接编号；不是底层 fd。
