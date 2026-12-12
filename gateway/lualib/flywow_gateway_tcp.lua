--- Gateway TCP 字节收发。使用 Worker 持有的连接记录，读写两字节大端长度头的帧。
local flywow_common = require "flywow_common"
local socket = require "skynet.socket"
local flywow_result = require "flywow_result"

local M = {}

--- 在单次定长读前登记期限；等待期间连接被摘除时不再更新期限。
---@param connection GatewayConnection Worker 持有的 TCP 连接，本函数读取 fd。
---@param size integer 本次需要读取的字节数，长度头固定两字节，正文长度由已验证的长度头提供。
---@param update_deadline fun(connection: GatewayConnection, read_started_ms: integer) Worker 提供的读取期限更新入口。
---@return string|nil 完整字节；EOF 或等待期间连接已关闭时返回 nil。Socket 读取可能 yield。
local function read_exact(connection, size, update_deadline)
    update_deadline(connection, flywow_common.now_ms())
    local received_bytes = socket.read(connection.fd, size) -- 本次定长读取的完整字节，断开时可能返回 false。

    -- 超时或 stop 可能在读取期间摘除连接，恢复后不能重新登记期限。
    if connection.closed then
        return nil
    end

    -- 恢复后到下一次读之前没有等待点，后续读取直接替换期限，退出则由摘除入口删堆项。
    return received_bytes or nil
end

--- 读取完整 TCP 帧；先检查长度头，再按已接受的长度等待帧体。读取可能 yield。
---@param connection GatewayConnection Worker 持有的 TCP 连接，提供 fd 和读取恢复时的关闭状态。
---@param max_frame_bytes integer Gateway 允许的最大帧体字节数，由现有公共帧长上限提供。
---@param expected_size? integer Worker 在握手阶段给出的固定帧体长度；业务阶段省略。
---@param update_deadline fun(connection: GatewayConnection, read_started_ms: integer) Worker 提供的期限更新入口，帧头和帧体分别计时。
---@return FlyWowResult<string|nil> 成功 value 为帧体；EOF 或连接已关闭时成功 value 为 nil；非法长度返回 FRAME_LIMIT。
function M.read_frame(connection, max_frame_bytes, expected_size, update_deadline)
    local header = read_exact(connection, 2, update_deadline)
    if not header then
        return flywow_result.success()
    end

    -- >I2 按网络大端序读取两字节无符号长度，长度不含头部自身。
    -- 握手期必须匹配当前阶段的固定长度，检查在读取帧体前完成。
    local size = string.unpack(">I2", header)
    if size < 1 or size > max_frame_bytes or (expected_size and size ~= expected_size) then
        return flywow_result.failure("FRAME_LIMIT", "invalid TCP frame length")
    end

    return flywow_result.success(read_exact(connection, size, update_deadline))
end

--- Worker 在发送前封帧，广播的所有接收者共用同一份不可变字节。
---@param bytes string 已检查长度的握手响应或 Envelope，长度不含帧头。
---@return string frame 两字节大端长度和正文拼接成的完整 TCP 帧。
function M.pack_frame(bytes)
    return string.pack(">I2", #bytes) .. bytes
end

--- 将已封好的帧提交给当前连接，写入不等待对端接收。
---@param connection GatewayConnection Worker 当前持有的目标连接，使用其 fd 写入。
---@param frame string pack_frame 生成的完整帧，禁止再次添加长度头。
---@return FlyWowResult<nil> result 原生拒绝或异常时返回 TRANSPORT_WRITE_FAILED。
function M.write_packed(connection, frame)
    local ok, accepted = pcall(socket.write, connection.fd, frame)
    if not ok or accepted == false then
        return flywow_result.failure("TRANSPORT_WRITE_FAILED",
            ok and "transport rejected frame" or tostring(accepted))
    end
    return flywow_result.success()
end

--- 直接发送一条未封帧的 TCP 消息，供握手等单次写入使用。
---@param connection GatewayConnection 当前 Worker 持有的发送目标。
---@param bytes string 调用方已经检查长度的帧体。
---@return FlyWowResult<nil> result 返回本地 Socket 的提交结果。
function M.write_frame(connection, bytes)
    return M.write_packed(connection, M.pack_frame(bytes))
end

return M
