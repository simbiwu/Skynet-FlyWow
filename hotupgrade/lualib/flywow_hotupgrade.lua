--- 现存 Service 的登记与原地更新；所有业务对象、快照和模块表仅留在本 Lua State。
local skynet = require "skynet" -- 提供当前 Service 的 RPC、协议分发和协程等待接口。
local skynet_require = require "skynet.require" -- 用于判断当前 require 是否由 Skynet 协程加载器执行。
local flywow_result = require "flywow_result" -- 构造本模块统一返回的成功/失败结果表。
local hotupgrade_common = require "flywow_hotupgrade_common" -- 提供协议号、root_path 环境变量和状态快照上限。
local hotupgrade_native = require "flywow_hotupgrade_native" -- Native 返回跟随符号链接后的真实路径；本模块据此确认文件仍在宿主目录内。
local hotupgrade_module_patch = require "flywow_hotupgrade_module_patch" -- 暂存、提交和恢复普通模块的导出字段。
-- 对宿主公开的受管理 Service 创建、登记与模块 require 入口。
local M =
{
    patching = false, -- Prepare 到 Finish/Abort 期间为 true，业务入口据此拒绝新请求。
}
-- 模块级私有状态表保存本 Lua State 共用的登记、当前批次和模块加载记录。
local module_state =
{
    hotupgrade_handle     = nil,                              -- 首次跨 Service RPC 时取得；宿主必须先完成控制面初始化。
    registration_config   = nil,                              -- 本 Lua State 的回调配置；登记结果单独保存在 registration_accepted。
    registration_accepted = nil,                              -- registration_config 设置后，nil 表示登记 RPC 在途；true 表示登记已确认，false 表示登记失败或未获确认。
    registration_waiters  = {},                               -- register_service 的 RPC 等待期间暂停的 require 协程；收到答复后唤醒并清空。
    active_batch          = nil,                              -- 当前批次的恢复数据保留至 finish/abort 确认完成。
    declared_modules      = {},                               -- 本 State 已声明模块的加载参数，按宿主相对文件路径索引。。
    module_loads          = {},                               -- 正在首次加载的模块；同名并发 require 等它完成后再检查模块结果。
    module_sources        = setmetatable({}, {__mode = "k"}), -- 已确认模块导出表到真实文件路径的弱映射，不延长模块表生命周期。
}

---@class FlyWowHotUpgradeNewModuleContext
---@field owner thread 当前 Update 协程；只允许此协程执行声明清单内的新模块加载。
---@field names table<string, string> 缓存别名到宿主相对文件路径的映射；识别别名冲突，并只放行已核验的清单文件。

---@class FlyWowHotUpgradeServiceBatch
---@field batch_id string Controller 为本次发布生成的身份；用于拒绝其他批次的控制命令。
---@field new_module_context? FlyWowHotUpgradeNewModuleContext 本批 Service Patch 允许首次加载的模块名及执行 Update 的协程；hotupgrade.require 用它拒绝其他新依赖，候选检查结束后清除。
---@field module_stage? FlyWowHotUpgradeModuleStage 已提交普通模块的线上表和旧导出；保留至 Finish 或 Abort。
---@field service_rollback? FlyWowHotUpgradeServiceRollback 开始写入 Service 状态或函数前保存的旧状态和旧函数。

local require_module -- 公共 require 和 new_modules 复用已验证身份的同一加载流程。

-- 文件顶部 require 不执行 RPC；宿主启动入口先初始化唯一控制 Service。
--- 获取宿主启动时创建的唯一 HotUpgrade Controller handle，并在本 State 缓存。
--- 首次调用通过 skynet.uniqueservice 取得 handle，可能 yield；后续直接返回缓存值。
---@return integer handle 原生唯一控制 Service handle。
local function get_hotupgrade_handle()
    if not module_state.hotupgrade_handle then
        module_state.hotupgrade_handle = skynet.uniqueservice("flywow_hotupgrade_service")
    end
    return module_state.hotupgrade_handle
end

---@class FlyWowHotUpgradeModuleIdentity
---@field require_name string 调用方使用的原始 require 名。
---@field source_path string package.path 首次搜索到的 Lua 文件路径。
---@field resolved_path string Native 解析后的真实绝对路径，用于核验缓存来源。
---@field canonical_name string 去掉 .lua 并将 / 转为点得到的本地缓存别名。
---@field host_relative_path string 相对 root_path 的真实文件路径；登记和发布匹配使用这个路径。

--- 按传入的 require 名找到 Lua 文件并确认其位于宿主 root_path 内。
---@param name string 调用方传入的 require 名；本函数用它在 package.path 查找 Lua 文件。
---@return FlyWowResult<FlyWowHotUpgradeModuleIdentity> 成功载荷为文件身份；路径、配置或来源不合法时返回稳定 HU 错误。
local function resolve_module_identity(name)
    -- Controller 初始化后发布的宿主根目录；缺失时不能确认模块文件归属。
    local root_path = skynet.getenv(hotupgrade_common.ROOT_PATH_ENV)
    if type(root_path) ~= "string" or root_path == "" then
        return flywow_result.failure("HU_NOT_INITIALIZED", "须先初始化 Controller，再声明可更新模块")
    end

    -- 用原始 require 名按当前 package.path 找文件，并拒绝 preload 伪装成可更新文件。
    local source_path, search_failure = package.searchpath(name, package.path)
    if not source_path then
        return flywow_result.failure("HU_INVALID_PATH", tostring(search_failure or ("无法定位模块: " .. name)))
    end
    if package.preload[name] ~= nil then
        return flywow_result.failure("HU_INVALID_PATH", "可更新模块不支持 package.preload: " .. name)
    end

    -- Native 跟随符号链接得到文件真实路径；后续确认文件在 root_path 内并登记模块名时都使用它。
    -- Native 的路径解析结果；失败原样提供机器码，成功路径用于宿主边界校验。
    local resolved_path_result = hotupgrade_native.resolve(source_path)
    local resolved_path = resolved_path_result.value
    local resolve_failure = not resolved_path_result.ok and resolved_path_result or nil
    if not resolved_path then
        local code = type(resolve_failure) == "table" and resolve_failure.code or "HU_INVALID_PATH"
        local message = type(resolve_failure) == "table" and resolve_failure.message or tostring(resolve_failure)
        return flywow_result.failure(code, message)
    end

    -- 拼出宿主根目录前缀并确认真实文件位于该目录内，拒绝通过符号链接越出 root_path 的文件。
    local root_prefix = root_path == "/" and "/" or root_path .. "/"
    if resolved_path:sub(1, #root_prefix) ~= root_prefix then
        return flywow_result.failure("HU_INVALID_PATH", "模块文件不在 root_path 内: " .. resolved_path)
    end

    -- 检查真实路径仍在宿主根目录内，再从相对 Lua 文件路径生成 Controller 模块名。
    local host_relative_path = resolved_path:sub(#root_prefix + 1)
    if host_relative_path:sub(-4) ~= ".lua" or host_relative_path:find("\\", 1, true) then
        return flywow_result.failure("HU_INVALID_PATH", "模块必须对应宿主目录中的 Lua 文件: " .. host_relative_path)
    end

    -- 从已确认位于 root_path 内的相对 Lua 路径生成统一模块名。
    local canonical_name = host_relative_path:sub(1, -5):gsub("/", ".")
    if canonical_name == "" then
        return flywow_result.failure("HU_INVALID_PATH", "模块文件路径无效")
    end

    return flywow_result.success(
    {
        require_name       = name,               -- 原始 require 名，用来执行加载器。
        source_path        = source_path,        -- package.path 找到的原始路径，作为加载器参数。
        resolved_path      = resolved_path,      -- 规范化绝对路径，用来核对实际加载来源。
        canonical_name     = canonical_name,     -- 向本 State 的 package.loaded 添加的点号别名。
        host_relative_path = host_relative_path, -- Controller 按宿主相对路径匹配发布文件。
    })
end

-- 与 Controller Service 使用同一原生消息协议；不建立独立协议/RPC 模块。
skynet.register_protocol({name = "hotupgrade", id = hotupgrade_common.PROTOCOL_ID, pack = skynet.pack, unpack = skynet.unpack})

--- 公开创建与取消入口调用 Controller；RPC 异常转换为统一结果，不解析错误文本。
---@param command string Controller 的创建、唯一创建或取消命令。
---@param request table 已整理的命令参数；由 Controller 验证业务字段。
---@return FlyWowResult<any> Controller 结果或 HU_RPC_FAILED；调用可能 yield。
local function call_controller(command, request)
    -- 获取控制面 handle 也可能调用原生 uniqueservice，须在同一异常边界内。
    local called, answer = pcall(function()
        return skynet.call(get_hotupgrade_handle(), "hotupgrade", command, request)
    end)
    if not called then
        return flywow_result.failure("HU_RPC_FAILED", tostring(answer))
    end
    return answer
end

--- 通过 Controller 记录并调用 Skynet newservice 创建受管理 Service。
--- 创建 RPC 可能 yield；成功返回 handle 的结果，失败保留 Controller 诊断或报告 RPC 异常。
---@param service_name string 要启动的 Skynet Service 入口名，例如 player_service；Controller 原样传给 skynet.newservice。
---@param ... any 传给新 Service 的入口参数；Controller 不解析，原样交给 skynet.newservice。
---@return FlyWowResult<integer> 成功载荷为 Service handle；失败为 Controller 错误或 HU_RPC_FAILED。
function M.newservice(service_name, ...)
    -- table.pack 保留参数总数和中间的 nil，Controller 会原样转给 skynet.newservice。
    -- Controller 返回创建记录中的 handle；公开入口将其作为成功载荷返回。
    local answer = call_controller("newservice",
        {service_name = service_name, arguments = table.pack(...)})
    if not answer.ok then
        return answer
    end
    return flywow_result.success(answer.value.service_handle)
end

--- 按 Controller 内的逻辑名创建或复用受管理 Service；同名并发调用会等待同一次创建结果。
--- 本地唯一名等待和创建可能 yield；全局唯一形式返回失败结果。
---@param name_or_global string|boolean 本地唯一时传 Service 逻辑名；传 true 表示不支持的全局唯一形式。
---@param ... any 除第一个参数外的原生启动参数；仅首次创建时生效，Controller 原样转交 Skynet。
---@return FlyWowResult<integer> 成功载荷为 Service handle；失败为 Controller 错误或 HU_RPC_FAILED。
function M.uniqueservice(name_or_global, ...)
    -- 保留调用方全部启动参数及 nil 位置，原样交给 Controller 查找或创建唯一 Service。
    local arguments = table.pack(...)
    -- true 重载表示 Skynet 全局唯一名；否则只按 Controller 内的逻辑名查找。
    local global = name_or_global == true
    -- Skynet 的全局唯一重载把 Service 名放在可变参数首位；本模块拒绝该重载，但仍按原生签名取出名字。
    local name = name_or_global
    if global then
        name = arguments[1]
        arguments = table.pack(table.unpack(arguments, 2, arguments.n))
    end

    -- 调用 Controller 查询或创建唯一 Service；返回统一结果，RPC 异常在 call_controller 中捕获。
    -- Controller 用 FlyWowResult 返回唯一 Service handle；创建失败保留原结果，成功提取 handle。
    local answer = call_controller("uniqueservice",
        {
            service_name = name,     -- Controller 内复用或创建的 Service 逻辑名。
            global       = global,   -- 保留原生重载标记；Controller 会明确拒绝全局唯一形式。
            arguments    = arguments, -- 除名字外的原生启动参数及 nil 位置，按原顺序传给 Skynet。
        })
    if not answer.ok then
        return answer
    end
    return flywow_result.success(answer.value.service_handle)
end

--- 通知 Controller 终止尚未登记的受管理 Service，并删除它的创建记录。
--- 只有原创建者能取消；未知 handle、已登记实例和非创建者都会得到失败结果。
---@param service_handle integer hotupgrade.newservice 返回的目标 handle；Controller 用它找到创建记录并核对创建者。
---@return FlyWowResult<nil> 取消结果。
function M.cancel_service_creation(service_handle)
    return call_controller("cancel_service_creation",
        {service_handle = service_handle})
end

--- 用本批保存的状态快照和旧函数恢复当前 Service。
---@param batch FlyWowHotUpgradeServiceBatch 当前 Service 的本批恢复记录；本函数读取 old_state、old_functions 和 Service 恢复回调。
---@return FlyWowResult<nil> 恢复成功；回调拒绝或抛错时返回 HU_RECOVERY_REQUIRED。
local function restore_service(batch)
    -- 尚未触及线上 Service 状态时无需恢复；否则先恢复状态，再恢复业务函数引用。
    local service_rollback = batch.service_rollback
    if not service_rollback then
        return flywow_result.success()
    end

    -- 恢复使用登记时确定的回调和原业务函数表。
    local service_update = module_state.registration_config.service_update
    local restore_result = flywow_result.success()

    -- 自定义或默认状态恢复失败时保留结果，但仍继续装回所有旧函数。
    if service_rollback.restore_state then
        if service_update.restore then
            local called, accepted = pcall(service_update.restore,
                service_update.state, service_rollback.old_state)
            if not called then
                restore_result = flywow_result.failure("HU_RECOVERY_REQUIRED", tostring(accepted))
            elseif type(accepted) ~= "table" or type(accepted.ok) ~= "boolean" then
                restore_result = flywow_result.failure("HU_RECOVERY_REQUIRED", "Service restore 必须返回 FlyWowResult<nil>")
            elseif not accepted.ok then
                restore_result = flywow_result.failure("HU_RECOVERY_REQUIRED",
                    accepted.message or accepted.code, {cause_code = accepted.code})
            end
        else
            restore_result = hotupgrade_module_patch.restore_state(
                service_rollback.old_state, service_update.state)
        end
    end

    -- 旧状态恢复完成后，再恢复原函数引用并保留 functions 表身份。
    for name, fn in pairs(service_rollback.old_functions) do
        rawset(service_update.functions, name, fn)
    end
    return restore_result
end

--- 释放当前 Service 的批次、模块 Stage 和恢复快照，并重新开放业务入口。
---@return nil
local function close_batch()
    module_state.active_batch = nil
    M.patching = false
end

--- 尝试恢复当前 Service 的普通模块导出、私有状态和业务函数。
--- 恢复完成或失败都会关闭本地批次；恢复失败通过 HU_RECOVERY_REQUIRED 报告。
---@param batch FlyWowHotUpgradeServiceBatch Controller 要求回退的本地批次；本函数读取其模块 Stage 和 Service 恢复记录。
---@return FlyWowResult<nil> 成功表示本地恢复完成；失败以 HU_RECOVERY_REQUIRED 报告全部恢复错误。
local function abort_batch(batch)
    -- 先尝试恢复 Service 私有状态，再恢复模块导出；一个失败也继续另一项。
    -- 汇总 Service 状态和模块导出的恢复错误；一项失败也继续尝试另一项。
    local errors = {}
    -- Service 私有状态恢复是否成功及其错误原因，供最终失败结果报告。
    local service_restore_result = restore_service(batch)
    if not service_restore_result.ok then
        errors[#errors + 1] = service_restore_result.message
    end

    -- Service 私有状态恢复后，再恢复本批已提交的普通模块导出。
    if batch.module_stage then
        -- 模块导出恢复结果；失败时记录错误并继续结束本地批次。
        local restored = hotupgrade_module_patch.abort(batch.module_stage)
        if not restored.ok then
            errors[#errors + 1] = restored.message
        end
    end

    -- 恢复尝试结束后清除本地批次并重新开放业务入口；即使部分恢复失败也要结束本次 Abort。
    -- 恢复失败原因合并到结果的 message，供 Controller 和宿主定位未恢复对象。
    close_batch()
    if #errors > 0 then
        return flywow_result.failure("HU_RECOVERY_REQUIRED", table.concat(errors, "; "))
    end
    return flywow_result.success()
end

---@class FlyWowHotUpgradeServicePatchDefinition
---@field new_modules? string[] .patch 构建函数返回表的 new_modules 数组；列出本批首次加载的依赖，它们从下一批普通模块 Stage 起参与候选匹配。
---@field update_state? fun() .patch 构建函数返回表的 update_state 回调；Update 提交时原地修改其捕获的现存 state，不得 yield 或产生外部副作用。
---@field replace_functions? table<string, function> .patch 构建函数返回表的 replace_functions 表；列出本批替换的现有业务函数，未列出的字段保持原样。

---@class FlyWowHotUpgradeServiceRollback
---@field restore_state boolean 本次提交会执行状态迁移；即使旧快照为 nil 或 false，Abort 仍须调用恢复。
---@field old_functions table<string, function> 本次替换前的函数；Abort 时逐项装回原业务函数表。
---@field old_state any 自定义或默认 snapshot 返回的旧状态载荷；允许 nil 或 false。

---@class FlyWowHotUpgradeStagedServicePatch: FlyWowHotUpgradeServicePatchDefinition
---@field rollback? FlyWowHotUpgradeServiceRollback 改写状态或函数前交给批次；仅声明依赖时没有恢复数据。

--- 执行 Service .patch 构建回调，校验更新定义并保存恢复快照。
---@param service_patch_source string Controller 固定读取并发送的 Service .patch 源码。
---@return FlyWowResult<FlyWowHotUpgradeStagedServicePatch> 成功载荷为提交记录；构建代码抛错或返回字段类型无效时返回 HU_SERVICE_STAGE_FAILED。
local function stage_service_patch(service_patch_source)
    -- 编译并执行受信 Patch 构建代码；这里只生成定义，不改动线上状态。
    local chunk, compile_failure = load(
        hotupgrade_common.normalize_source(service_patch_source), "=Service Patch", "t", _G)
    if not chunk then
        return flywow_result.failure("HU_SERVICE_STAGE_FAILED", tostring(compile_failure))
    end

    -- 源码编译成功后才执行候选 chunk，取得构建函数并生成本批定义。
    local service_update = module_state.registration_config.service_update
    local build_succeeded, build_patch = pcall(chunk)
    if not build_succeeded then
        return hotupgrade_common.failure_from_lua_error("HU_SERVICE_STAGE_FAILED", build_patch)
    end
    if type(build_patch) ~= "function" then
        return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "Service Patch 必须返回构建函数")
    end

    -- 候选 chunk 返回构建函数后，以现存 Service 状态生成更新定义。
    local definition_succeeded, patch_definition = pcall(build_patch, service_update.state)
    if not definition_succeeded then
        return hotupgrade_common.failure_from_lua_error("HU_SERVICE_STAGE_FAILED", patch_definition)
    end
    -- 校验状态回调、函数替换表和新模块清单的结构，拒绝不完整 Patch。
    if type(patch_definition) ~= "table" or getmetatable(patch_definition) ~= nil then
        return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "Service 构建结果必须是普通表")
    end

    -- 固定构建函数返回的字段引用；后续回调即使重设原定义字段，也只提交这里校验过的内容。
    local update_state      = patch_definition.update_state      -- 提交时迁移现存状态的回调。
    local replace_functions = patch_definition.replace_functions -- 要校验、备份并安装的函数清单。
    local new_modules       = patch_definition.new_modules       -- 提交前需要首次加载的依赖名。
    if update_state ~= nil and type(update_state) ~= "function" then
        return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "update_state 必须是函数")
    end
    if replace_functions ~= nil and (type(replace_functions) ~= "table"
        or getmetatable(replace_functions) ~= nil) then
        return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "replace_functions 必须是普通表")
    end

    -- 基础更新回调和替换表通过后，校验可选的新模块声明数组。
    if new_modules ~= nil then
        if type(new_modules) ~= "table" or getmetatable(new_modules) ~= nil then
            return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "new_modules 必须是普通数组")
        end
        local item_count = 0
        local last_index = 0
        for index, module_name in pairs(new_modules) do
            if math.type(index) ~= "integer" or index <= 0 or type(module_name) ~= "string" or module_name == "" then
                return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "new_modules 必须是非空模块名组成的连续数组")
            end
            item_count = item_count + 1
            last_index = math.max(last_index, index)
        end
        if item_count ~= last_index then
            return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "new_modules 必须是连续数组")
        end
    end

    -- 各更新字段的结构已通过校验；拒绝没有任何实际更新内容的定义。
    -- 只有写状态或替换函数才需要 Abort 数据；仅声明依赖的 Patch 不分配恢复记录。
    local replaces_functions = replace_functions and next(replace_functions) ~= nil
    if not (update_state or replaces_functions
        or (new_modules and next(new_modules))) then
        return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "Service Patch 没有更新内容")
    end

    -- 先检查每个替换目标并保存原函数；有状态迁移时再保存可独立恢复的快照。
    local service_rollback
    if update_state or replaces_functions then
        service_rollback =
        {
            restore_state = update_state ~= nil, -- 即使合法快照为 nil 或 false，状态迁移也需要恢复。
            old_functions = {},                                  -- 仅保存将被替换的原函数，Abort 时原样装回。
        }
        for name, replacement_function in pairs(replace_functions or {}) do
            -- 按 Patch 指定的字段读取线上函数，用于验证替换目标并保存恢复引用。
            local old_function = rawget(service_update.functions, name)
            if type(name) ~= "string" or type(replacement_function) ~= "function"
                or type(old_function) ~= "function" then
                return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "只能直接替换现有业务函数")
            end
            service_rollback.old_functions[name] = old_function
        end
    end

    -- 只在 Patch 会改状态时保存旧快照；恢复根据 update_state 判断是否使用它。
    if update_state then
        if service_update.snapshot then
            local snapshot_called, snapshot_result = pcall(service_update.snapshot, service_update.state)
            if not snapshot_called then
                return flywow_result.failure("HU_SERVICE_STAGE_FAILED", tostring(snapshot_result))
            end
            if type(snapshot_result) ~= "table" or type(snapshot_result.ok) ~= "boolean" then
                return flywow_result.failure("HU_SERVICE_STAGE_FAILED", "自定义 snapshot 必须返回 FlyWowResult<any>")
            end
            if not snapshot_result.ok then
                return flywow_result.failure("HU_SERVICE_STAGE_FAILED",
                    snapshot_result.message or snapshot_result.code, {cause_code = snapshot_result.code})
            end
            service_rollback.old_state = snapshot_result.value
        else
            local snapshot_result = hotupgrade_module_patch.snapshot_state(service_update.state)
            if not snapshot_result.ok then
                return flywow_result.failure("HU_SERVICE_STAGE_FAILED", snapshot_result.message,
                    {cause_code = snapshot_result.code})
            end
            service_rollback.old_state = snapshot_result.value
        end
    end

    -- 后续加载和安装复用已校验的字段；旧数据只在首次写入前交给本地批次。
    return flywow_result.success(
    {
        update_state      = update_state,      -- 提交时调用的状态迁移回调。
        replace_functions = replace_functions, -- 提交时安装的函数，与保存旧函数时使用同一个清单。
        new_modules       = new_modules,       -- 完整校验过、需要先加载的依赖名。
        rollback          = service_rollback,  -- Abort 恢复状态和函数的数据；仅声明依赖时为 nil。
    })
end

--- 构建 Service Patch、校验 new_modules 清单并执行对应首次加载登记。
---@param new_module_names table<string, string> Update 建立的空清单；本函数按缓存别名保存已核验的文件路径，供首次加载检查。
---@param service_patch_source? string 当前目标的 Service .patch 源码；nil 表示本批不更新 Service 状态或函数。
---@return FlyWowResult<FlyWowHotUpgradeStagedServicePatch|nil> 没有 Service Patch 时成功载荷为 nil；否则返回本次提交定义和恢复材料，失败时保留具体错误码。
local function stage_service_patch_and_new_modules(new_module_names, service_patch_source)
    if not service_patch_source then
        return flywow_result.success()
    end

    -- 先完整构建并验证清单，再解析所有模块身份，避免边加载边发现重复项。
    local service_patch_result = stage_service_patch(service_patch_source)
    if not service_patch_result.ok then
        return service_patch_result
    end

    -- Service Patch 构建成功后，解析并登记它声明的新模块清单。
    local service_patch = service_patch_result.value
    local identities = {}
    for _, name in ipairs(service_patch.new_modules or {}) do
        local identity_result = resolve_module_identity(name)
        if not identity_result.ok then
            return identity_result
        end
        local identity = identity_result.value
        if new_module_names[identity.canonical_name] then
            return flywow_result.failure("HU_DUPLICATE_MODULE",
                "new_modules 重复使用缓存别名: " .. identity.canonical_name)
        end
        new_module_names[identity.canonical_name] = identity.host_relative_path
        identities[#identities + 1] = identity
    end

    -- 确认所有声明名都指向不同文件后才开始加载；这样重复声明不会留下已加载一部分的结果。
    for _, identity in ipairs(identities) do
        local load_result = require_module(identity)
        if not load_result.ok then
            return flywow_result.failure("HU_NEW_MODULE_FAILED", load_result.message,
                {cause_code = load_result.details and load_result.details.cause_code or load_result.code})
        end
    end
    return flywow_result.success(service_patch)
end

---@alias FlyWowHotUpgradeServiceCommand
---| "prepare"
---| "update"
---| "abort"
---| "finish"

--- 在本 Service 建立本批记录并设置 patching，阻止新的业务请求进入。
--- 随后调用 before_upgrade 等业务 queue 安全点；该回调可能 yield，失败留给 Controller Abort。
---@param request FlyWowHotUpgradeControlRequest Controller 发来的 Prepare 请求；本函数读取 batch_id 创建本地批次记录。
---@return FlyWowResult<nil> 回调失败或未确认安全点时保留批次记录，交由现有 Abort 收尾
local function prepare_batch(request)
    -- active_batch 是当前 Service 的本地记录；request 的身份来自 Controller，回调与业务对象仍只留在此 Lua State。
    if module_state.active_batch then
        return flywow_result.failure("HU_UPGRADE_BUSY", "当前批次已在处理中")
    end

    -- 活动批次持有本次更新的恢复数据；先建立记录，再等待业务安全点。
    module_state.active_batch =
    {
        batch_id = request.batch_id, -- Controller 为本次发布生成的身份，后续控制命令必须一致。
        new_module_context = nil, -- 仅 Update 期间临时保存新模块清单；Prepare 与收尾阶段没有加载权限。
    }
    M.patching = true

    -- 业务安全点回调的执行状态和返回值；未明确确认安全点时本批不能进入 Update。
    local prepare_succeeded, prepare_result = pcall(module_state.registration_config.before_upgrade)

    if not prepare_succeeded then
        return flywow_result.failure("HU_PREPARE_FAILED", tostring(prepare_result))
    end
    if type(prepare_result) ~= "boolean" then
        return flywow_result.failure("HU_PREPARE_FAILED", "before_upgrade 必须返回 boolean")
    end
    if not prepare_result then
        return flywow_result.failure("HU_SAFEPOINT_REQUIRED", "before_upgrade 未确认业务安全点")
    end
    return flywow_result.success()
end

--- 根据 Controller 发送的候选源码准备普通模块和 Service 状态更新，再同步提交它们。
--- 新增模块的加载/登记可能 yield；失败时保留 Stage 与旧状态供 Abort 恢复。
---@param batch FlyWowHotUpgradeServiceBatch Prepare 已建立的本地批次；本函数把模块 Stage 和 Service 恢复记录写入其中。
---@param request FlyWowHotUpgradeControlRequest Controller 发给当前 Service 的 Update 内容；modules 保存普通模块名和源码，service_patch_source 保存可选的 Service .patch 源码。
---@return FlyWowResult<nil> 成功完成本 Service 的候选提交；失败保留恢复记录，交由 Abort 处理
local function update_batch(batch, request)
    -- request.modules 和 service_patch_source 是 Controller 为本批固定读取的候选输入。
    -- Controller 在 Prepare 收口时已固定普通候选；new_modules 在这里才首次加载并登记，从下一批 Stage 起才会匹配。
    -- 清单从构建 Service Patch 前生效，供本协程检查新依赖；普通候选 Stage 结束后撤销。
    local new_module_context =
    {
        owner = coroutine.running(), -- 只有当前 Update 协程可以使用这份新模块清单。
        names = {},                  -- Service Patch 核验后的缓存别名和文件路径；首次加载时两者都须匹配。
    }
    batch.new_module_context = new_module_context

    -- Service Patch 构建和 new_modules 登记结果；失败时直接撤销本协程的首次加载权限。
    local service_patch_result = stage_service_patch_and_new_modules(new_module_context.names, request.service_patch_source)
    if not service_patch_result.ok then
        batch.new_module_context = nil
        return service_patch_result
    end

    -- 当前 Service 的提交定义和恢复材料；本批没有匹配的 Service Patch 时为 nil。
    local service_patch = service_patch_result.value

    if #request.modules > 0 then
        -- 候选可能加载清单内的新模块，保留当前协程的授权直至 Stage 返回。
        local module_result = hotupgrade_module_patch.stage(request.modules, module_state.declared_modules)
        batch.new_module_context = nil
        if not module_result.ok then
            return module_result
        end

        -- 整批核对根表后安装候选字段；提交成功后仅保留 Abort 所需旧导出。
        local module_stage = module_result.value
        local commit_result = hotupgrade_module_patch.commit(module_stage)
        if not commit_result.ok then
            return flywow_result.failure("HU_ACTIVATE_FAILED", commit_result.message)
        end
        batch.module_stage = module_stage
    else
        -- 纯 Service Patch 或新模块登记没有普通候选，直接结束加载授权。
        batch.new_module_context = nil
    end

    -- update_state、函数安装或 after_upgrade 可能抛错；捕获后返回 HU_ACTIVATE_FAILED，由 Controller 执行 Abort。
    local activation_succeeded, after_upgrade_result = pcall(function()
        if service_patch then
            -- Service Patch 只改 state/functions 的字段，保留业务代码已持有的两张根表。
            local service_update = module_state.registration_config.service_update
            -- 写入前保留旧数据；迁移和函数安装使用 Stage 固定的引用。
            batch.service_rollback = service_patch.rollback
            if service_patch.update_state then
                service_patch.update_state()
            end

            -- name 是 Patch 指定的业务函数字段，fn 是准备安装的新实现。
            for name, fn in pairs(service_patch.replace_functions or {}) do
                rawset(service_update.functions, name, fn)
            end
        end

        if module_state.registration_config.after_upgrade then
            return module_state.registration_config.after_upgrade()
        end
    end)

    if not activation_succeeded then
        return flywow_result.failure("HU_ACTIVATE_FAILED", tostring(after_upgrade_result))
    end
    if module_state.registration_config.after_upgrade and type(after_upgrade_result) ~= "boolean" then
        return flywow_result.failure("HU_ACTIVATE_FAILED", "after_upgrade 必须返回 boolean")
    end
    if module_state.registration_config.after_upgrade and not after_upgrade_result then
        return flywow_result.failure("HU_ACTIVATE_FAILED", "after_upgrade 拒绝更新")
    end

    return flywow_result.success()
end

--- 核对消息来源和批次身份后，将 prepare、update、abort、finish 分派到本地对应步骤。
--- 本函数不实现阶段细节；阶段结果和可能的 yield 原样返回给 RPC 分发器。
---@param command FlyWowHotUpgradeServiceCommand Controller 发来的阶段名，只接受 prepare、update、abort 或 finish。
---@param request FlyWowHotUpgradeControlRequest Controller 发来的批次 ID 及 Update 候选；本函数将其交给对应阶段处理。
---@param source integer Skynet 消息头提供的调用方 handle；本函数用它确认请求来自宿主 Controller。
---@return FlyWowResult<nil> Prepare/Update/Abort 可能 yield；阶段错误原样返回，异常交由 dispatch_upgrade_command 转换。
local function handle_upgrade(command, request, source)
    -- 先核验 Controller 来源；批次身份由 Controller 生成，再与本地批次记录比对。
    if source ~= module_state.hotupgrade_handle then
        return flywow_result.failure("HU_UNAUTHORIZED", "控制来源不匹配")
    end

    if command ~= "prepare" and command ~= "update" and command ~= "abort" and command ~= "finish" then
        return flywow_result.failure("HU_UNKNOWN_COMMAND", tostring(command))
    end

    -- Controller 可能在目标自行清理控制异常后发送 Abort；没有活动批次就无需再次恢复。
    local batch = module_state.active_batch
    if command == "abort" and not batch then
        return flywow_result.success()
    end

    if batch and batch.batch_id ~= request.batch_id then
        return flywow_result.failure("HU_STALE_BATCH", "控制命令与活动批次不匹配")
    end
    if command == "prepare" then
        return prepare_batch(request)
    end
    if not batch then
        return flywow_result.failure("HU_STALE_BATCH", "未取得本批次安全点")
    end

    if command == "abort" then
        return abort_batch(batch)
    end

    if command == "update" then
        return update_batch(batch, request)
    end

    -- 全部目标 Update 成功后，Finish 只释放本批恢复材料并开放业务入口。
    close_batch()
    return flywow_result.success()
end

--- 接收原生 hotupgrade 协议消息，调用 handle_upgrade 并把 FlyWowResult 回给 RPC 调用方。
--- 控制处理异常由这里转换为失败结果，并按当前发布阶段执行既有清理。
---@param session integer Skynet 消息头中的 RPC session；为 0 时表示调用方不等待回包。
---@param source integer Skynet 消息头中的真实发送方 handle；传给 handle_upgrade 核对 Controller 身份。
---@param command FlyWowHotUpgradeServiceCommand RPC 解包得到的热更阶段名，随后传给 handle_upgrade 分派。
---@param request FlyWowHotUpgradeControlRequest RPC 解包得到的批次请求；包含批次身份，Update 时还携带候选源码。
---@return nil 回复 FlyWowResult<any>；异常转换沿用 HU_CONTROL_FAILED 和原有 Abort/Finish 清理
local function dispatch_upgrade_command(session, source, command, request)
    -- handle_upgrade 或业务回调可能抛错；转换为 HU_CONTROL_FAILED 后按命令决定回滚或只清理已完成记录。
    local control_succeeded, control_result = pcall(handle_upgrade, command, request, source)
    if not control_succeeded then
        -- 异常也必须结束本批；Finish 已越过发布决定，只释放快照而不回滚。
        -- 保存触发清理的原始异常；若 Abort 也失败，会把两项错误都放进回复 details。
        local original = flywow_result.failure("HU_CONTROL_FAILED", tostring(control_result))
        -- 当前仍未结束的本地批次；Finish 异常只能释放记录，不能回滚已发布更新。
        local batch = module_state.active_batch
        if batch and command ~= "finish" then
            control_result = abort_batch(batch)
            if control_result.ok then
                control_result = original
            else
                control_result.details =
                {
                    original_error = original, -- Abort 也失败时保留最初控制异常，供管理端诊断。
                }
            end
        else
            if batch then
                close_batch()
            end
            control_result = original
        end
    end

    -- 控制命令的状态清理完成后，只向真实请求会话返回结果。
    if session ~= 0 then
        skynet.retpack(control_result)
    end
end

---@class FlyWowHotUpgradeServiceUpdate
---@field state table 现存 Service 私有状态表；更新只改其字段，不替换该表。
---@field functions table Service 原有业务函数表；Patch 只替换本次列出的现有函数字段。
---@field snapshot? fun(state:table):FlyWowResult<any> 更新前生成与线上对象隔离的恢复快照；与 restore 成对提供。
---@field restore? fun(state:table, old_state:any):FlyWowResult<nil> 提交失败时同步恢复快照；失败结果或抛错映射为 HU_RECOVERY_REQUIRED，仍结束本批次记录。

---@class FlyWowHotUpgradeRegistration
---@field service_update? FlyWowHotUpgradeServiceUpdate 可选 Service 内部状态/函数更新入口
---@field before_upgrade fun():boolean 注册必填；每次 Prepare 设置 patching 后调用，允许 yield；须通过业务自己的 queue 确认此前业务结束。true 才允许 Update，false 拒绝并 Abort；抛错转换为 HU_PREPARE_FAILED
---@field after_upgrade? fun():boolean Update 内 Activate 提交模块与 Service 状态后、finish 前调用；true 确认提交，false 拒绝并触发恢复；返回非 boolean 或抛错转换为 HU_ACTIVATE_FAILED

--- 在当前 Lua State 登记本 Service 的模块清单和可选状态更新回调。
--- 登记会向 Controller 发 RPC，可能 yield；返回成功前宿主不能把 Service 标为 READY。
---@param registration FlyWowHotUpgradeRegistration 当前 Service 启动代码准备的登记表；Controller 用 before_upgrade 排空业务，并保存可选的 service_update、after_upgrade。
---@return FlyWowResult<nil> 登记结果
function M.register_service(registration)
    -- 固定本 State 的登记回调后，Controller RPC 会 yield。
    -- 期间到达的并发 require 暂停在 registration_waiters，等待登记结果后继续或失败返回。
    -- 先检查必需回调、可选 Service Patch 接口及其类型；检查全部通过后才注册消息处理器和保存配置。
    if module_state.registration_config then
        return flywow_result.failure("HU_DUPLICATE_SERVICE", "当前 State 已登记")
    end

    if type(registration) ~= "table" then
        return flywow_result.failure("HU_INVALID_OPTIONS", "Service 登记参数无效")
    end
    if type(registration.before_upgrade) ~= "function" then
        return flywow_result.failure("HU_INVALID_OPTIONS", "before_upgrade 必须为函数")
    end

    if registration.after_upgrade ~= nil and type(registration.after_upgrade) ~= "function" then
        return flywow_result.failure("HU_INVALID_OPTIONS", "after_upgrade 必须为函数")
    end

    -- 本次登记要保存在当前 State 的业务更新入口；Controller 只接收它是否存在。
    local service_update = registration.service_update
    if service_update ~= nil then
        if type(service_update) ~= "table" or type(service_update.state) ~= "table"
            or type(service_update.functions) ~= "table" or getmetatable(service_update.functions) ~= nil then
            return flywow_result.failure("HU_INVALID_OPTIONS", "Service 更新入口需要私有 state 与现有函数表")
        end

        -- 标记宿主是否提供自定义快照和恢复；两者必须成对出现。
        local custom = service_update.snapshot ~= nil or service_update.restore ~= nil
        if custom and (type(service_update.snapshot) ~= "function" or type(service_update.restore) ~= "function") then
            return flywow_result.failure("HU_INVALID_OPTIONS", "自定义快照、恢复必须成对提供")
        end

        if not custom and getmetatable(service_update.state) ~= nil then
            return flywow_result.failure("HU_INVALID_OPTIONS", "特殊状态对象需要自定义快照与恢复")
        end
    end

    if next(module_state.module_loads) then
        return flywow_result.failure("HU_LIFECYCLE_PENDING", "本 State 仍有模块首次加载，完成后再登记 Service")
    end

    -- 回调和 Service Patch 配置检查通过后，保存配置、注册消息处理器，再向 Controller 登记模块清单。
    module_state.registration_config = registration
    skynet.dispatch("hotupgrade", dispatch_upgrade_command)
    -- 登记只需要文件路径集合；排序和数组下标不参与目标匹配。
    local module_paths = {}
    for host_relative_path in pairs(module_state.declared_modules) do
        module_paths[host_relative_path] = true
    end

    -- 将已声明路径与本 State 的 Service Patch 能力一起提交，Controller 不接收业务状态。
    local metadata =
    {
        module_paths       = module_paths,          -- 宿主相对文件路径集合；Controller 用它匹配本批普通候选。
        has_service_update = service_update ~= nil, -- Service 是否提供应用和恢复 Service Patch 的本地接口。
    }
    -- Controller 登记 RPC 是否正常返回，以及它对本 State 登记请求的答复。
    local registration_call_succeeded, registration_response = pcall(
        skynet.call, get_hotupgrade_handle(), "hotupgrade", "register", metadata)
    -- 先保存 Controller 的最终答复；等待中的 require 恢复后会据此决定是否继续加载。
    local response_is_result = type(registration_response) == "table"
        and type(registration_response.ok) == "boolean"
    module_state.registration_accepted = registration_call_succeeded and response_is_result
        and registration_response.ok == true
    -- Controller 答复已固定；唤醒所有因本次登记尚未完成而暂停的 require 协程。
    -- 每个等待者会读取同一个 registration_accepted，再决定继续加载还是报告登记失败。
    for _, waiting_require_thread in ipairs(module_state.registration_waiters) do
        skynet.wakeup(waiting_require_thread)
    end

    -- 全部等待者都已收到唤醒；清空数组，避免继续持有已经恢复的协程。
    module_state.registration_waiters = {}
    -- RPC 失败可能意味着 Controller 已登记；保持本 State 配置，要求宿主终止未 READY 的启动。
    if not registration_call_succeeded or not response_is_result then
        return flywow_result.failure("HU_RPC_FAILED", tostring(registration_response))
    end
    return registration_response
end

--- 调用原生 require 并验证模块表确实来自已解析的 Lua 文件。
---@param module_identity FlyWowHotUpgradeModuleIdentity 已核实的文件身份；用于核对加载来源。
---@param module_load_attempt table 本次加载记录；本函数写入模块表、路径及新增来源映射标记。
---@return FlyWowResult<nil> 验证成功；Native 来源或导出不符时返回对应 HU 错误。
local function load_module_exports(module_identity, module_load_attempt)
    -- 读取本次确认的文件身份与缓存快照，先拒绝来源不明或别名占用。
    local require_name = module_identity.require_name
    local resolved_path = module_identity.resolved_path
    local canonical_name = module_identity.canonical_name
    module_load_attempt.module_exports = module_load_attempt.cache_snapshot.module
    if module_load_attempt.cache_snapshot.module ~= nil
        and (type(module_load_attempt.cache_snapshot.module) ~= "table"
            or module_state.module_sources[module_load_attempt.cache_snapshot.module] ~= resolved_path) then
        return flywow_result.failure("HU_INVALID_PATH",
            "无法确认缓存模块来源，须先通过 hotupgrade.require 加载: " .. require_name)
    end
    if package.preload[canonical_name] ~= nil or package.preload[require_name] ~= nil then
        return flywow_result.failure("HU_DUPLICATE_MODULE",
            "模块名称已被 package.preload 占用: " .. canonical_name)
    end

    -- 若别名已占用，它必须与上面已核对来源的原名缓存指向同一张表。
    local cached_alias = module_load_attempt.cache_snapshot.canonical_alias
    if cached_alias ~= nil and not rawequal(cached_alias, module_load_attempt.cache_snapshot.module) then
        return flywow_result.failure("HU_DUPLICATE_MODULE",
            "模块路径登记名已被其他模块占用: " .. canonical_name)
    end

    -- package.loaded 没有该模块时才调用原生 require；随后检查返回值是 table，且真实文件位于 root_path。
    if module_load_attempt.module_exports == nil then
        local require_succeeded, module_exports, loader_path = pcall(require, require_name)
        if not require_succeeded then
            return hotupgrade_common.failure_from_lua_error("HU_MODULE_LOAD_FAILED", module_exports)
        end
        module_load_attempt.module_exports = module_exports
        if type(module_exports) ~= "table" then
            return flywow_result.failure("HU_MODULE_EXPORTS_INVALID", "可更新模块必须返回 table")
        end
        if loader_path ~= nil then
            if type(loader_path) ~= "string" then
                return flywow_result.failure("HU_INVALID_PATH", "原生 require 返回了无效模块路径: " .. require_name)
            end
            -- 加载器返回路径的规范化结果；只与首次搜索固定的路径比较。
            local actual_path_result = hotupgrade_native.resolve(loader_path)
            local actual_path = actual_path_result.value
            local path_failure = not actual_path_result.ok and actual_path_result or nil
            if actual_path ~= resolved_path then
                local message = type(path_failure) == "table" and path_failure.message or tostring(path_failure)
                return flywow_result.failure("HU_INVALID_PATH",
                    "模块加载来源与 package.path 不一致: " .. require_name .. ": " .. message)
            end
        else
            if require ~= skynet_require.require then
                return flywow_result.failure("HU_INVALID_PATH",
                    "加载器未提供可确认的模块来源: " .. require_name)
            end
        end
        -- 只有来源和缓存别名全部匹配后才记录新模块表的来源。
        local previous_source = module_state.module_sources[module_exports]
        if previous_source ~= nil and previous_source ~= resolved_path then
            return flywow_result.failure("HU_DUPLICATE_MODULE", "同一模块表已对应其他文件: " .. require_name)
        end
        if package.preload[require_name] ~= nil or package.preload[canonical_name] ~= nil then
            return flywow_result.failure("HU_DUPLICATE_MODULE",
                "模块名称已被 package.preload 占用: " .. canonical_name)
        end
        local canonical_cache = package.loaded[canonical_name]
        if canonical_cache ~= nil and not rawequal(canonical_cache, module_exports) then
            return flywow_result.failure("HU_DUPLICATE_MODULE",
                "模块路径登记名已被其他模块占用: " .. canonical_name)
        end
        module_load_attempt.loader_path = loader_path
        if previous_source == nil then
            module_state.module_sources[module_exports] = resolved_path
            module_load_attempt.source_mapping_added = true
        end
    end
    return flywow_result.success()
end

--- 完成模块首次加载、许可和登记，并在失败时回退本次缓存变更。
---@param module_identity FlyWowHotUpgradeModuleIdentity 已确认的模块文件身份；用于统一登记名和来源检查。
---@param authorized_batch_id? string 当前协程获准登记该新模块的批次 ID；nil 走普通加载路径。
---@return FlyWowResult<table> 成功载荷为模块表；许可、加载或登记失败返回稳定 HU 错误。
local function load_and_register_module(module_identity, authorized_batch_id)
    -- 原名和别名用于本地缓存，许可和声明始终使用同一个文件路径。
    local require_name = module_identity.require_name
    local canonical_name = module_identity.canonical_name
    local host_relative_path = module_identity.host_relative_path
    local module_load_attempt =
    {
        loader_path              = nil,   -- 加载器提供且已校验的路径；缺失时使用身份记录中的搜索路径。
        permit_id                = nil,   -- Controller 发放的首次加载许可；失败或完成后会消费/取消。
        cache_snapshot           = nil,   -- require 前两个 package.loaded 槽的值；失败时原样恢复。
        module_exports           = nil,   -- 本次加载得到的模块表；登记失败时用于撤销来源映射。
        source_mapping_added     = false, -- 本次是否新增模块表到路径映射；仅撤销本次新增项。
        module_declaration_added = false, -- 本次是否新增模块登记；失败时仅删除本次登记。
    }
    local result = flywow_result.success()

    -- 已登记 Service 的普通首次加载先申请许可；本批清单新模块走专用登记通道。
    if module_state.registration_config and not module_state.declared_modules[host_relative_path]
        and not authorized_batch_id then
        local called, answer = pcall(skynet.call, get_hotupgrade_handle(), "hotupgrade",
            "begin_module_load", {host_relative_path = host_relative_path})
        if not called then
            result = flywow_result.failure("HU_RPC_FAILED", tostring(answer))
        elseif type(answer) ~= "table" or type(answer.ok) ~= "boolean" then
            result = flywow_result.failure("HU_RPC_FAILED", "begin_module_load 返回无效结果")
        elseif not answer.ok then
            result = answer
        elseif type(answer.value) ~= "table" or type(answer.value.permit_id) ~= "string" then
            result = flywow_result.failure("HU_RPC_FAILED", "begin_module_load 未返回许可 ID")
        else
            module_load_attempt.permit_id = answer.value.permit_id
        end
    end

    -- 许可成功后保存两个缓存槽，再验证并加载模块；后续失败据此原样回退。
    if result.ok then
        module_load_attempt.cache_snapshot =
        {
            module          = package.loaded[require_name],   -- 调用方原始 require 名对应的缓存值。
            canonical_alias = package.loaded[canonical_name], -- FlyWow 统一模块名对应的缓存值。
        }
        result = load_module_exports(module_identity, module_load_attempt)
    end

    -- 先写好本地缓存和模块声明，再向 Controller 登记，避免远端先看到尚未完成的加载。
    if result.ok then
        package.loaded[canonical_name] = module_load_attempt.module_exports
        if not module_state.declared_modules[host_relative_path] then
            module_state.declared_modules[host_relative_path] =
                {name = require_name, path = module_load_attempt.loader_path or module_identity.source_path}
            module_load_attempt.module_declaration_added = true
        end

        local command
        local request
        -- 按本次取得的普通许可或 Update 授权选择登记命令。
        if module_load_attempt.permit_id then
            command = "register_module"
            request =
            {
                host_relative_path = host_relative_path,             -- 与申请许可时相同的宿主相对文件路径。
                permit_id          = module_load_attempt.permit_id, -- 本次普通首次加载对应的许可 ID。
            }
        elseif authorized_batch_id and module_load_attempt.module_declaration_added then
            command = "register_new_module"
            request =
            {
                batch_id           = authorized_batch_id, -- 限定新模块登记属于当前 Update 批次。
                host_relative_path = host_relative_path,  -- 本批 Service Patch 放行的宿主相对文件路径。
            }
        end
        if command then
            local called, answer = pcall(skynet.call, get_hotupgrade_handle(), "hotupgrade", command, request)
            if not called then
                result = flywow_result.failure("HU_RPC_FAILED", tostring(answer))
            elseif type(answer) ~= "table" or type(answer.ok) ~= "boolean" then
                result = flywow_result.failure("HU_RPC_FAILED", command .. " 返回无效结果")
            else
                result = answer
            end
        end
    end

    if result.ok then
        return flywow_result.success(module_load_attempt.module_exports)
    end

    -- 登记失败时回退缓存、来源映射和本地声明，并尽力取消仍在途的许可。
    if module_load_attempt.cache_snapshot then
        package.loaded[require_name] = module_load_attempt.cache_snapshot.module
        package.loaded[canonical_name] = module_load_attempt.cache_snapshot.canonical_alias
    end

    -- 缓存恢复后，逐项撤销本次加载新增的来源映射与模块声明。
    if module_load_attempt.source_mapping_added then
        module_state.module_sources[module_load_attempt.module_exports] = nil
    end

    -- 来源映射恢复后，再移除本次添加的本地模块声明。
    if module_load_attempt.module_declaration_added then
        module_state.declared_modules[host_relative_path] = nil
    end

    -- package.loaded、来源映射和模块声明已回退；若许可尚未消费，再请求 Controller 删除它。
    if module_load_attempt.permit_id then
        pcall(skynet.call, get_hotupgrade_handle(), "hotupgrade",
            "cancel_module_load", {host_relative_path = host_relative_path, permit_id = module_load_attempt.permit_id})
    end
    return result
end

--- 已验证身份的首次加载与登记；等待许可或同模块加载时可能 yield。
---@param module_identity FlyWowHotUpgradeModuleIdentity 已找到并校验的文件身份；用于登记统一模块名。
---@return FlyWowResult<table> 成功载荷为稳定模块表；加载或许可失败以 HU 错误结果返回。
require_module = function(module_identity)
    local canonical_name = module_identity.canonical_name -- 本地等待和循环加载检测按同一缓存槽协调。
    local host_relative_path = module_identity.host_relative_path -- 本批授权及本地声明按精确的文件路径判断。
    -- 仅本批 Update 协程可为清单中的模块走批次登记通道。
    local batch = module_state.active_batch
    local new_module_context = batch and batch.new_module_context
    local authorized_batch_id
    if new_module_context and new_module_context.owner == coroutine.running() then
        if new_module_context.names[canonical_name] == host_relative_path then
            authorized_batch_id = batch.batch_id
        elseif not module_state.declared_modules[host_relative_path] then
            return flywow_result.failure("HU_NEW_MODULE_NOT_DECLARED",
                "新模块依赖未列入 new_modules: " .. canonical_name)
        end
    end

    if module_state.registration_config then
        if module_state.registration_accepted == nil then
            -- register_service 的 skynet.call 尚未返回，登记成败仍未知。
            -- 暂停当前 require，避免在 Controller 确认登记前加载并暴露模块。
            local waiting_require_thread = coroutine.running()
            module_state.registration_waiters[#module_state.registration_waiters + 1] = waiting_require_thread
            skynet.wait(waiting_require_thread)
        end
        if module_state.registration_accepted ~= true then
            return flywow_result.failure("HU_SERVICE_NOT_REGISTERED", "首次登记失败，须终止本次启动")
        end
    end

    local module_load = module_state.module_loads[canonical_name]
    if module_load then
        local thread = coroutine.running()
        if authorized_batch_id and module_load.owner ~= thread then
            return flywow_result.failure("HU_MODULE_LOADING", "新模块正由其他协程加载: " .. canonical_name)
        end
        if module_load.owner == thread then
            return flywow_result.failure("HU_MODULE_LOADING", "不支持循环声明: " .. canonical_name)
        end
        module_load.waiters[#module_load.waiters + 1] = thread
        skynet.wait(thread)
        return require_module(module_identity)
    end

    -- 已声明模块的原名缓存；来源和别名均有效时直接返回，不创建首次加载记录。
    local cached = package.loaded[module_identity.require_name]
    if module_state.declared_modules[host_relative_path] and type(cached) == "table"
        and module_state.module_sources[cached] == module_identity.resolved_path
        and rawequal(package.loaded[canonical_name], cached)
        and package.preload[module_identity.require_name] == nil and package.preload[canonical_name] == nil then
        return flywow_result.success(cached)
    end

    module_load =
    {
        owner    = coroutine.running(), -- 当前负责完成首次加载的协程；同协程递归加载会被拒绝。
        waiters  = {},                  -- 等待该模块加载结果的其他协程；加载完成后逐个唤醒。
    }
    module_state.module_loads[canonical_name] = module_load
    local result = load_and_register_module(module_identity, authorized_batch_id)
    module_state.module_loads[canonical_name] = nil
    for _, thread in ipairs(module_load.waiters) do
        skynet.wakeup(thread)
    end
    return result
end

--- 加载并登记一个普通 Lua 模块，返回当前 Lua State 的模块导出表。
--- 首次加载、许可或并发等待可能 yield；成功返回稳定模块表，失败返回结构化诊断。
---@param name string 调用方原有的 require 模块名；本函数用 package.path 定位文件，再向 Controller 登记统一模块名。
---@return FlyWowResult<table> 成功载荷为稳定模块表；失败保留加载或登记诊断，可能 yield。
function M.require(name)
    -- 检查公开入口的模块名参数，随后确认模块名对应的真实文件身份。
    if type(name) ~= "string" or name == "" then
        return flywow_result.failure("HU_INVALID_REQUEST", "模块名无效")
    end

    -- 参数形状通过后解析模块真实路径与统一身份，再进入受控加载和登记。
    local identity_result = resolve_module_identity(name)
    if not identity_result.ok then
        return identity_result
    end

    -- 身份校验通过后才加载并登记模块；原样传递加载和登记结果。
    return require_module(identity_result.value)
end

return M
