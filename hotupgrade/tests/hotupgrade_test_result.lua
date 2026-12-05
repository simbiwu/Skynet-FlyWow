--- 行为测试从统一结果中取载荷；任何无效结果都会立即使测试失败。
local M = {}
--- 执行公开 API 并检查结果；测试需要失败异常时抛出原结果，保留机器码。
---@param fn function 被测公开 API。
---@param ... any 测试输入，保留中间 nil。
---@return any 成功载荷；失败抛出结构化结果供现有故障场景检查。
function M.call(fn, ...)
    local answer = fn(...)
    assert(type(answer) == "table" and type(answer.ok) == "boolean", "API 必须返回 FlyWowResult")
    if not answer.ok then
        assert(type(answer.code) == "string")
        error(setmetatable(answer, {__tostring = function(value) return value.code .. ": " .. tostring(value.message) end}), 0)
    end
    return answer.value
end
--- 文件行为测试检查 Native 结果并取值；失败时返回 nil 和完整错误供调用方断言。
---@param fn function Native 文件 API。
---@param ... any 文件 API 的根路径及相对路径等参数。
---@return any 成功载荷，包括合法 false；失败为 nil。
---@return table? 失败时的完整结果。
function M.native(fn, ...)
    local answer = fn(...)
    assert(type(answer) == "table" and type(answer.ok) == "boolean", "Native 必须返回 FlyWowResult")
    if answer.ok then
        return answer.value
    end
    assert(type(answer.code) == "string")
    return nil, answer
end
return M
