--- 职责：在标准 loader 执行业务脚本前安装日志适配；每个 Lua State 独立执行一次。
--- 首次 require 的源是 logger/lualib/flywow_logger.lua，人工维护；不存在 Lua Binding .so。
--- Native Service 由 scripts/build_flywow.sh 生成 build/native/flywow_logger.so，Skynet cpath 加载。
--- 接入配置先设置模块路径与 preload，业务无需重复 require；不写盘、不启动第二个 Logger。
-- loader 在业务入口前安装适配器；分级日志经独立协议异步投递到 .logger。
local installed = require("flywow_logger").install()
if not installed.ok then
    -- loader 启动边界终止无效配置，业务 API 自身不抛普通失败。
    error(installed.message)
end
