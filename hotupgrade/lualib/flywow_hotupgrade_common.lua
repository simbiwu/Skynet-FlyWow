-- HotUpgrade Lua 模块共用的协议、配置、文件头处理和候选代码异常转换。
local flywow_result = require "flywow_result" -- 构造包含阶段错误码和实际根因的失败结果。
local M =
{
    ROOT_PATH_ENV      = "flywow_hotupgrade_root_path", -- Controller 发布的进程内宿主根路径；所有目标 State 共用。
    PROTOCOL_ID        = 20,                            -- 所有 HotUpgrade Lua State 注册的 Skynet 协议 ID。
    MAX_STATE_DEPTH    = 128,                           -- 默认状态恢复快照的嵌套深度上限。
    MAX_STATE_FIELDS   = 10000,                         -- 默认状态恢复快照的字段数上限。
}

--- 移除 Lua 文件开头的 UTF-8 BOM 和首行 shebang，返回可交给 load 编译的文本。
--- 保留首行换行位置，确保编译错误行号仍对应原文件。
---@param source string 从正式文件或发布包读取的 Lua 源码文本；本函数只清理交给 load 的编译文本，不改磁盘文件。
---@return string source 可直接交给 load 的源码
function M.normalize_source(source)
    if source:sub(1, 3) == "\239\187\191" then
        source = source:sub(4)
    end

    -- BOM 清理后再移除首行 shebang，同时保留原源码行号。
    if source:sub(1, 1) == "#" then
        -- 首行内容可能是 shebang；保留它原来的换行符，让 load 报告的行号与磁盘文件一致。
        local newline = source:find("\n", 1, true)
        source = newline and source:sub(newline) or "\n"
    end
    return source
end

--- Service Patch、候选模块或受控 require 执行抛错后，保留调用阶段和本次异常携带的结构化 HotUpgrade 根因。
---@param stage_code string 捕获异常的调用方所属阶段的错误码，作为返回结果的 code。
---@param thrown any pcall 返回的异常值；结构化失败保留原结果，普通 Lua 异常保留文本。
---@return FlyWowResult<nil> 阶段失败结果；结构化根因保存在 details.cause 与 cause_code。
function M.failure_from_lua_error(stage_code, thrown)
    -- 异常转成文本后，保留结构化根因；普通 Lua 错误不推测机器错误码。
    -- 业务候选可以抛出结构化失败；原始 cause 保留完整诊断，不解析文案。
    if type(thrown) == "table" and thrown.ok == false then
        return flywow_result.failure(stage_code, thrown.message,
            {cause_code = thrown.code, cause = thrown})
    end
    return flywow_result.failure(stage_code, tostring(thrown))
end

return M
