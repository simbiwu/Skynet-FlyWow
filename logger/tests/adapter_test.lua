-- 职责：隔离验证 Lua 适配器的发送预算、参数语义与刷新失败结果。
local root = assert(arg[1])
package.path = root .. "/logger/lualib/?.lua;" .. root .. "/common/lualib/?.lua;" .. package.path
local sent = {}
local reply = "OK"
local enabled = false
local mock =
{
    getenv = function(key) -- 配置替身，控制是否启用 Logger。
        if key == "logservice" then
            return enabled and "flywow_logger" or "logger"
        end
        return "debug"
    end,
    _proto = {}, -- 当前测试 State 的协议注册表。
    register_protocol = function(protocol) -- 模拟 Skynet 注册并拒绝编号重复。
        assert(protocol.id == 100)
        local registry = package.loaded.skynet._proto
        assert(not registry[100])
        registry[100] = protocol
        registry[protocol.name] = protocol
    end,
    send = function(_, protocol, body) -- 收集实际适配器发送的完整字节。
        assert(protocol == "flywow_logger")
        sent[#sent + 1] = body
    end,
    call = function() -- 注入刷新成功、拒绝或 RPC 异常。
        if reply == "throw" then
            error("service dead")
        end
        return reply
    end,
    exit = function() end, -- 测试不退出解释器。
}
package.loaded.skynet = mock
local logger = require "flywow_logger"
assert(mock._proto[100] == nil)
assert(logger.install().ok and logger.flush().ok)
assert(mock._proto[100] == nil)
enabled = true
mock._proto[100] = {name = "other"}
assert(logger.install().code == "LOGGER_PROTOCOL_CONFLICT")
mock._proto[100] = nil
assert(logger.flush().ok) -- 未 install 也可准备协议。
assert(logger.install().ok)
assert(logger.install().ok)
mock.error("nil", nil, "normal")
assert(sent[#sent] == "L1nil nil")
-- 精确预算不能误报截断，超出一个分隔符也必须标记。
mock.error(string.rep("x", 8192), "normal")
assert(#sent[#sent] == 8194)
mock.error(string.rep("x", 8192), "", "normal")
assert(sent[#sent]:sub(-#" [TRUNCATED]") == " [TRUNCATED]")
local converted = 0
local value = setmetatable({}, {__tostring = function() -- 验证截断后仍执行参数的转换。
    converted = converted + 1
    return "tail"
end})
mock.error(string.rep("x", 100000), value, "normal")
assert(converted == 1)
assert(#sent[#sent] == 2 + 8192 + #" [TRUNCATED]")
assert(logger.flush().ok)
reply = "ERROR"
assert(logger.flush().code == "LOGGER_FLUSH_FAILED")
reply = "throw"
assert(logger.flush().code == "LOGGER_RPC_FAILED")
print("LOGGER_ADAPTER_OK")
