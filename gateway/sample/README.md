# Gateway 多 Worker 双玩家 Sample

从空目录搭建、生成协议、启动与故障实验见[从零掌握 Gateway](从零掌握gateway.md)。

源码包含 proto/world.proto、skynet_config.lua、service/gateway_lab.lua 和 client.mjs。构建产物写入 FlyWow 的 build/gateway-new-sample。WebSocket 与 TCP 使用相同业务协议和真实握手，默认端口 19021，两个 Worker，全实例两个连接名额。

客户端依次支持 websocket、tcp、tcp-failures 三个模式。教程提供完整环境设置、构建命令和运行顺序。

Worker 将请求直接交给 Handler；Handler 保存 Gateway handle，并把单播、Push、广播和关闭统一交给该入口。Gateway 按连接编号定位 Worker，宿主无需维护连接到 source 的映射。

自动集成验证入口为 `python3 /absolute/path/to/flywow/gateway/tests/run_gateway_sample.py`，可从任意目录调用。它生成协议后启动并回收自己的测试进程，依次检查 WebSocket、TCP 与配额／超时场景。
