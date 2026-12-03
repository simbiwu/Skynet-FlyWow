--- FlyWow 模块间共享的结果表合同；业务载荷由 value 承载，错误诊断由 details 承载。
---@class FlyWowResult<T>
---@field ok boolean 必须先判断成功与否；value 为 nil 不代表失败。
---@field value? T 所属 API 的成功载荷，可能为 nil；引用对象仍按所属 API 管理。
---@field code? string 失败的稳定机器错误码；成功不生成该字段。
---@field message? string 可选失败诊断，不能解析文案决定业务流程。
---@field details? table 模块专属失败诊断；不能视为自动回滚。

---@class FlyWowSuccess<T>:FlyWowResult<T>
---@field ok true 成功分支，即使 T 为 nil 也成立。
---@field value T 构造时传入的原始载荷，调用方拥有结果表。

---@class FlyWowFailure:FlyWowResult<nil>
---@field ok false 失败分支。
---@field code string 所属模块定义的稳定机器错误码。

local M = {}

--- 构造成功结果；value 可为 nil，调用方以 ok 判断成功。
---@generic T
---@param value? T 成功载荷
---@return FlyWowSuccess<T> result ok 为 true；调用方从 value 取得载荷。
function M.success(value)
    return {ok = true, value = value}
end

--- 构造失败结果；code 稳定，message 仅用于诊断。
---@param code string 所属模块定义的稳定错误码
---@param message? string 可选诊断文本；省略时不生成 message 字段。
---@param details? table 模块专属的结构化诊断
---@return FlyWowFailure failure ok 为 false；调用方按 code 分支，message 和 details 用于排查。
function M.failure(code, message, details)
    return {ok = false, code = code, message = message, details = details}
end

--- 将 Result 转成日志文本；Worker 本地结果和跨 Service 收到的结果都可使用。
---@generic T
---@param result FlyWowResult<T> 需要记录的结果。
---@return string 成功时返回 "ok"；失败时返回错误码和诊断消息。
function M.to_string(result)
    if result.ok then
        return "ok"
    end

    return string.format("%s: %s", result.code, result.message)
end

return M
