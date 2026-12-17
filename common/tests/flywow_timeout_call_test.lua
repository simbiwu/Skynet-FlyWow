--- 通过两个真实 Skynet Service 验证超时调用，使用显式放行控制迟到回复的顺序。
local skynet = require "skynet"
require "skynet.manager"
local common = require "flywow_common"
local role = ... -- 同一入口分别运行测试驱动和被调服务。

--- 被调服务暂存一次回复，直到调用方结束等待后才提交。
---@return nil 安装消息入口后继续由 Skynet 调度。
local function start_peer()
    local pending -- hold 保存的应答函数，只在 release 时消费一次。
    skynet.dispatch("lua", function(_, _, command, ...)
        if command == "hold" then
            pending = skynet.response()
        elseif command == "release" then
            assert(pending(true, "late"))
            pending = nil
            skynet.retpack("current")
        elseif command == "fail" then
            skynet.response()(false)
        else
            skynet.retpack(...)
        end
    end)
end

--- 核对 RPC 失败合同，避免把合法的 false 或 nil 业务值视为失败。
---@param result FlyWowResult<table> 本次调用的外层结果。
---@param code string 预期稳定错误码。
---@return nil 合同不符时中止测试。
local function expect_failure(result, code)
    assert(not result.ok and result.code == code, tostring(result.code))
end

--- 调用真实对端，验证传参与回包的数量、失败分类以及超时后的会话隔离。
---@return nil 全部断言通过后输出完成标记。
local function run_tests()
    local peer = skynet.newservice("flywow_timeout_call_test", "peer")
    local echo = common.timeout_call(2000, peer, "lua", "echo", false, nil, "ok", nil)
    assert(echo.ok and echo.value.n == 4)
    assert(echo.value[1] == false and echo.value[2] == nil and echo.value[3] == "ok" and echo.value[4] == nil)
    local empty = common.timeout_call(2000, peer, "lua", "echo")
    local single = common.timeout_call(2000, peer, "lua", "echo", nil)
    assert(empty.ok and empty.value.n == 0 and single.ok and single.value.n == 1)

    -- 非法期限不能进入计时器。
    for _, invalid in ipairs({false, 0, -1, 1.5, 21474836471, math.maxinteger}) do
        expect_failure(common.timeout_call(invalid, peer, "lua", "echo"), "CALL_TIMEOUT_INVALID")
    end

    -- 区分本地协议异常、无效地址和远端错误，避免误报为等待超时。
    expect_failure(common.timeout_call(2000, peer, "unknown_protocol"), "CALL_FAILED")
    expect_failure(common.timeout_call(2000, ".missing_peer", "lua", "echo"), "CALL_SEND_FAILED")
    expect_failure(common.timeout_call(2000, peer, "lua", "fail"), "CALL_REMOTE_ERROR")

    -- 对端在下一次调用中先回复过期请求，当前调用只能收到自己的结果。
    local started = skynet.now()
    expect_failure(common.timeout_call(11, peer, "lua", "hold"), "CALL_TIMEOUT")
    assert(skynet.now() - started >= 2)
    local current = common.timeout_call(2000, peer, "lua", "release")
    assert(current.ok and current.value[1] == "current")
    print("FLYWOW_TIMEOUT_CALL_OK")
end

skynet.start(function()
    if role == "peer" then
        start_peer()
        return
    end

    -- 无论断言是否通过都终止本次独立测试进程，验收以完成标记为准。
    local ok, message = xpcall(run_tests, debug.traceback)
    if not ok then
        print(message)
    end
    skynet.abort()
end)
