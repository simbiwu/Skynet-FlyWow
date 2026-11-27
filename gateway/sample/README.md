# Gateway 多 Worker 双玩家 Sample

从空目录搭建、生成协议、启动与故障实验见[从零掌握 Gateway](从零掌握gateway.md)。

源码包含 proto/world.proto、skynet_config.lua、service/gateway_lab.lua 和 client.mjs。构建产物写入 FlyWow 的 build/gateway-new-sample。WebSocket 与 TCP 使用相同业务协议和真实握手，默认端口 19021，两个 Worker，全实例两个连接名额。

客户端依次支持 websocket、tcp、tcp-failures 三个模式。教程提供完整环境设置、构建命令和运行顺序。
