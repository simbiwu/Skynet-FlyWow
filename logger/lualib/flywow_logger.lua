--- 职责：每个 Lua State 的 skynet.error 级别适配与 Logger 刷新接口。
--- Native Logger 负责写盘；本模块只解析、限长、过滤和异步转发，不持有文件。
--- 由 logger/lualib/flywow_logger_preload.lua 自动安装，业务不必逐个 require。
local skynet = require "skynet"
local result = require "flywow_result"

-- Logger 独占的本机协议号；原生 PTYPE_TEXT 始终作为正文处理。
local LOGGER_PROTOCOL = 100
local MAX_MESSAGE_SIZE = 8192

-- 与 logger/native/flywow_logger.h 的 kCommand* 常量保持一致；这些字符是 Lua/Native 共用的内部消息合同。
local LOGGER_COMMAND_LOG = "L"
local LOGGER_COMMAND_REGISTER = "R"
local LOGGER_COMMAND_UNREGISTER = "U"
local LOGGER_COMMAND_FLUSH = "F"

-- 数值与 Native LogLevel 枚举对应；越大越严重，并参与本地过滤和 Native 写盘等级识别。
local LOG_LEVELS =
{
    debug  = 0, -- 对应 Native LogLevel::kDebug，最低严重等级。
    normal = 1, -- 对应 Native LogLevel::kNormal，常规运行日志。
    error  = 2, -- 对应 Native LogLevel::kError，错误日志且为默认等级。
}

-- 与 Native kMaxServiceNameSize 保持相同上限；两种语言各自校验自己的消息入口。
local MAX_SERVICE_NAME_SIZE = 128

-- 安装标志只属于当前 Lua State。
local logger = {}
local logger_is_installed = false -- 当前 State 完成入口替换后置 true，后续 install 直接返回。

--- 仅启用 Logger 时准备协议；直接 flush 与 install 共用 Skynet 注册表。
---@return FlyWowResult<nil> result 已注册成功；编号被其它协议占用时返回失败。
local function prepare_protocol()
    local registered = skynet._proto[LOGGER_PROTOCOL]
    if registered then
        if registered.name == "flywow_logger" and skynet._proto.flywow_logger == registered then
            return result.success()
        end
        return result.failure("LOGGER_PROTOCOL_CONFLICT", "Logger 协议号 100 已被占用")
    end
    if skynet._proto.flywow_logger then
        return result.failure("LOGGER_PROTOCOL_CONFLICT", "Logger 协议名称已被占用")
    end

    -- 名称与编号均空闲后才注册本 State 的原始字节协议。
    skynet.register_protocol
    {
        name   = "flywow_logger", -- 本 State 发送时使用的协议名。
        id     = LOGGER_PROTOCOL, -- 与 Native callback 约定的消息号。
        pack   = function(text) -- 保持命令和正文原始字节。
            return text
        end,
        unpack = skynet.tostring, -- 将 Native 回复缓冲转为字符串。
    }
    return result.success()
end

--- 解析 skynet.error 的最后一个等级参数并异步发送。
--- 未传等级默认 error；其余参数转成字符串后用一个空格连接。
--- Native 消息格式为命令字符、等级数字、正文；等级与正文之间不插入分隔符。
---@param min_level integer install 从配置解析出的最低严重等级；低于此等级的日志直接丢弃。
---@return fun(...) adapter 替换当前 Lua State 的 skynet.error，过滤后异步投递。
local function make_adapter(min_level)
    return function(...) -- VARARG_ALLOWED WHY: 保持 skynet.error 的未知参数个数与 nil 兼容。
        -- 取出可选等级；等级参数不再作为正文发送。
        local log_arguments = table.pack(...)
        local level = LOG_LEVELS[log_arguments[log_arguments.n]]
        if level ~= nil then
            log_arguments.n = log_arguments.n - 1
        else
            level = LOG_LEVELS.error
        end

        if level < min_level then
            return
        end

        -- 先得到正文，再一次性拼成 L+等级+正文，避免 Skynet 多参数拼接产生额外空格。
        local message_parts = {} -- 按参数顺序保存正文片段，包含显式传入的 nil。
        local remaining = MAX_MESSAGE_SIZE -- 只累计正文预算内的片段，避免完整拼接超长参数。
        local truncated = false -- 仍转换后续参数，保留 __tostring 的既有调用语义。
        for i = 1, log_arguments.n do
            local text = tostring(log_arguments[i])
            local separator = i > 1 and 1 or 0 -- 拼接分隔符也占正文预算。
            if #text + separator > remaining then
                truncated = true
            end
            if remaining > 0 then
                if separator == 1 then
                    message_parts[#message_parts + 1] = " "
                    remaining = remaining - 1
                end
                local kept = math.min(#text, remaining)
                message_parts[#message_parts + 1] = text:sub(1, kept)
                remaining = remaining - kept
            end
        end
        local body = table.concat(message_parts)
        if truncated then
            body = body .. " [TRUNCATED]"
        end
        skynet.send(".logger", "flywow_logger", LOGGER_COMMAND_LOG .. tostring(level) .. body)
    end
end

--- 安装当前 Lua State 的适配；只在配置 logservice=flywow_logger 时生效，重复安装无副作用。
--- Service 名来自标准 loader 的 SERVICE_NAME；注销在正常 skynet.exit 时发送。
--- 不 yield，不修改其他 Service 的 Lua State；异常退出记录由有界登记表限制内存。
--- 无效级别返回 LOGGER_INVALID_LEVEL；不修改日志入口。
---@return FlyWowResult<nil> result 安装成功或未启用时成功；非法配置或协议冲突返回失败。
function logger.install()
    if logger_is_installed then
        return result.success()
    end

    if skynet.getenv("logservice") ~= "flywow_logger" then
        return result.success()
    end

    -- 第一阶段：读取当前进程的最低日志级别。
    local configured_level = skynet.getenv("flywow_logger_level")
    local level_name = configured_level or "normal"
    local min_level = LOG_LEVELS[level_name]
    if min_level == nil then
        return result.failure("LOGGER_INVALID_LEVEL", "invalid flywow_logger_level")
    end

    -- 在发消息前确认协议可用，冲突不安装适配器或发起刷新。
    local prepared = prepare_protocol()
    if not prepared.ok then
        return prepared
    end

    -- 第二阶段：登记当前 Service，让 Native 日志包含可读名称和 source handle。
    local service_name = tostring(SERVICE_NAME or "unknown"):sub(1, MAX_SERVICE_NAME_SIZE)
    skynet.send(".logger", "flywow_logger", LOGGER_COMMAND_REGISTER .. service_name)

    -- 第三阶段：替换当前 Lua State 的入口，同时保存原始退出函数。
    skynet.error = make_adapter(min_level)

    local original_exit = skynet.exit
    --- 正常退出前注销名称；不等待 Logger，名称消息与本 Service 日志保持发送顺序。
    skynet.exit = function()
        -- 注销只清理 Logger 的来源登记，不等待 Logger，也不改变 Skynet 退出流程。
        skynet.send(".logger", "flywow_logger", LOGGER_COMMAND_UNREGISTER)
        return original_exit()
    end

    -- 日志和退出入口都已安装，后续 install 可直接返回。
    logger_is_installed = true
    return result.success()
end

--- 刷新已接收日志；会 yield，不能替代全进程静止屏障。
---@return FlyWowResult<nil> result 未启用或刷新成功时成功；协议冲突、调用或写盘失败带稳定错误码。
function logger.flush()
    if skynet.getenv("logservice") ~= "flywow_logger" then
        return result.success()
    end

    -- 在发消息前确认协议可用，冲突不安装适配器或发起刷新。
    local prepared = prepare_protocol()
    if not prepared.ok then
        return prepared
    end

    -- 原生 RPC 是异常边界；把服务退出与写盘失败转换为统一结果。
    local ok, reply = pcall(skynet.call, ".logger", "flywow_logger", LOGGER_COMMAND_FLUSH)
    if not ok then
        return result.failure("LOGGER_RPC_FAILED", tostring(reply))
    end
    if reply ~= "OK" then
        return result.failure("LOGGER_FLUSH_FAILED", "Logger file flush failed")
    end
    return result.success()
end

return logger
