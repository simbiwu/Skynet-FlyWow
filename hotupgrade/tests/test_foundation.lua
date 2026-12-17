require "hotupgrade_test_result" -- 测试开始时加载结果断言工具，候选与替身执行时不额外触发 require。
--- 普通 Lua 状态图、模块身份、状态迁移与安全点失败合同。
local patch = require "flywow_hotupgrade_module_patch"
local flywow_result = require "flywow_result" -- 统一结果表模块；本测试先核对它的 success/failure 结构。
local common = require "flywow_hotupgrade_common" -- HotUpgrade 公共常量与源码规范化函数。
local success = flywow_result.success({service_handle = 42}) -- success 构造的 FlyWowResult，用于断言 value 与错误字段的形状。
assert(success.ok and success.value.service_handle == 42 and success.code == nil and success.details == nil)
local failure = flywow_result.failure("HU_FIXTURE_FAILED", "fixture failed", {cause_code = "HU_FIXTURE_CAUSE"}) -- 隔离 require 失败时捕获的错误值。
assert(not failure.ok and failure.code == "HU_FIXTURE_FAILED" and failure.message == "fixture failed")
assert(failure.value == nil and failure.details.cause_code == "HU_FIXTURE_CAUSE")
for _, prefix in ipairs({"", "\239\187\191", "#!/usr/bin/env lua\n", "\239\187\191#!/usr/bin/env lua\r\n"}) do
    assert(assert(load(common.normalize_source(prefix .. "return 42"), "@header.lua", "t"))() == 42)
    local _, message = load(common.normalize_source(prefix .. "\nlocal ="), "@header.lua", "t") -- 语法错误文本，用于确认源码前缀规范化后的行号。
    local expected_line = prefix:find("\n", 1, true) and 3 or 2 -- 当前输入前缀对应的实际错误行号。
    assert(message and message:find("header.lua:" .. expected_line .. ":", 1, true), message)
end
assert(load(common.normalize_source("\239\187\191#only comment"), "@header.lua", "t"))
assert(not load(common.normalize_source("\239\187xreturn {}"), "@header.lua", "t"))
local graph = {nested = {count = 7}} -- 含共享子表的数据图，snapshot 必须保留其引用关系。
graph.self = graph
graph.shared = graph.nested
local snapshot_result = patch.snapshot_state(graph) -- 从 graph 生成的统一结果快照。
assert(snapshot_result.ok)
local snapshot = snapshot_result.value
assert(snapshot ~= graph and snapshot.self == snapshot and snapshot.shared == snapshot.nested)
snapshot.nested.count = 8
assert(graph.nested.count == 7)
assert(patch.restore_state(snapshot, graph).ok)
assert(graph.self == graph and graph.nested.count == 8 and graph.shared == graph.nested)
-- 状态图验证失败时，现有根表和已引用的子表都保留原值。
local previous_nested = graph.nested -- 恢复前已被线上状态引用的子表。
assert(patch.restore_state({nested = {count = 9}, resource = io.stdout}, graph).code == "HU_STATE_COPY_FAILED")
assert(graph.nested == previous_nested and graph.shared == previous_nested and graph.self == graph)
assert(previous_nested.count == 8 and graph.resource == nil)
assert(patch.snapshot_state({resource = io.stdout}).code == "HU_STATE_COPY_FAILED")
assert(patch.snapshot_state(setmetatable({}, {})).code == "HU_STATE_COPY_FAILED")

local old_state = {count = 7} -- 故意导出私有表本身，验证框架额外隔离。
local live = -- package.loaded 中当前模块的线上导出表，候选提交只能原地替换字段。
{
    value = function() return old_state.count end,
    export_state = function() return old_state end,
    import_state = function(state) old_state = state; return require("flywow_result").success() end,
    removed = true,
}
local cached = live.value -- 提交前缓存的 live.value 函数引用，验证更新不会重绑旧引用。
package.loaded.logic = live
local source = [[
local result = require "flywow_result"
local count = 0
return {
    value = function() return count + 1 end,
    export_state = function() return {count = count} end,
    import_state = function(state)
        count = state.count
        state.count = 999
        return require("flywow_result").success()
    end,
    added = 42,
}
]]
local staged = patch.stage({{name = "logic", source = source}}) -- logic 模块的候选暂存结果，后续依次提交并完成。
assert(staged.ok, staged.message)
assert(live.value() == 7 and old_state.count == 7)
assert(patch.commit(staged.value).ok)
assert(package.loaded.logic == live and live.value() == 8 and cached() == 7)
assert(live.added == 42 and live.removed == nil)
assert(patch.abort(staged.value).ok)
assert(live.value == cached and live.removed and live.added == nil)

local dependency_name = "hotupgrade_stage_dependency_fixture" -- 普通候选源码通过原生 require 引用的依赖名。
local loaded_dependency = {ready = true} -- 模拟依赖模块导出值，检查候选加载期间是否保留其初始化结果。
package.loaded[dependency_name] = nil
package.preload[dependency_name] = function()
    return loaded_dependency
end
local dependency_stage = patch.stage({{name = "logic", source = [[
local dependency = require("hotupgrade_stage_dependency_fixture")
error("stage failed after loading dependency")
]]}})
assert(not dependency_stage.ok and live.value() == 7)
assert(package.loaded[dependency_name] == loaded_dependency)
package.loaded[dependency_name] = nil
package.preload[dependency_name] = nil

local failed = patch.stage({{name = "logic", source = "error('stage failed')"}}) -- 候选执行抛错时得到的 Stage 失败结果。
assert(not failed.ok and live.value() == 7)
failed = patch.stage({{name = "logic", source = "return {value=function() return 3 end, export_state=function() return {} end}"}})
assert(not failed.ok and live.value() == 7)
staged = patch.stage({{name = "logic", source = source}})
assert(staged.ok and patch.commit(staged.value).ok)
package.loaded.logic = {}
assert(patch.abort(staged.value).code == "HU_RECOVERY_REQUIRED")
package.loaded.logic = live
-- 无状态模块不需要钩子；多模块中一个 Stage 失败不能提前安装其他模块。
local simple = {value = function() return 1 end}
package.loaded.a = simple
package.loaded.b = {value = function() return 1 end}
local rejected = patch.stage({ -- 输入不合法时 Stage 返回的失败结果。
    {name = "a", source = "return {value = function() return 2 end}"},
    {name = "b", source = "error('second module failed')"},
})
assert(not rejected.ok and simple.value() == 1)
-- 多模块提交与恢复都使用同一批记录，保留各模块根表和旧字段引用。
local second = package.loaded.b
local old_first_value = simple.value -- Stage 前第一个线上模块的字段快照。
local old_second_value = second.value -- Stage 前第二个线上模块的字段快照。
local combined = patch.stage({ -- 同时暂存多个模块的候选结果，用于验证批次整体提交和恢复。
    {name = "b", source = "return {value = function() return 20 end, added = true}"},
    {name = "a", source = "return {value = function() return 10 end}"},
})
assert(combined.ok)
-- 后一个目标的缓存身份变化时，Commit 必须在安装第一个目标前拒绝整批。
package.loaded.a = {}
assert(patch.commit(combined.value).code == "HU_MODULE_COMMIT_FAILED")
assert(second.value == old_second_value and second.added == nil)
package.loaded.a = simple
assert(patch.commit(combined.value).ok)
assert(package.loaded.a == simple and package.loaded.b == second)
assert(simple.value() == 10 and second.value() == 20 and second.added)
assert(patch.abort(combined.value).ok)
assert(simple.value == old_first_value and second.value == old_second_value and second.added == nil)
package.loaded.a = {export_state = function() return {old = true} end, import_state = function() return require("flywow_result").success() end}
local reset_state = patch.stage({{name = "a", source = "return {}"}}) -- 不提供可迁移状态钩子的候选 Stage 结果。
assert(reset_state.ok and type(package.loaded.a.export_state) == "function")
package.loaded.a = {
    value = function() return 1 end,
    export_state = function() return {} end,
    import_state = function() return require("flywow_result").success() end,
}
assert(not patch.stage({{name = "a", source = [[return {
    value = function() return 2 end,
    export_state = function() return {} end,
    import_state = function() error("import failed") end,
}]]}}).ok)
local before_corrupt_import = package.loaded.a -- 导入失败前 package.loaded 中的模块表身份。
local corrupt_candidate = patch.stage({{name = "a", source = [[
local M = {config = {}}
M.export_state = function() return {} end
M.import_state = function()
    M.config.root = M
    return require("flywow_result").success()
end
return M
]]}})
assert(not corrupt_candidate.ok and corrupt_candidate.message:find("根导出表", 1, true))
assert(package.loaded.a == before_corrupt_import)
local retried = patch.stage({{name = "a", source = [[return {
    value = function() return 2 end,
    export_state = function() return {} end,
    import_state = function() return require("flywow_result").success() end,
}]]}})
assert(retried.ok and package.loaded.a == before_corrupt_import and package.loaded.a.value() == 1)
-- 嵌套配置、辅助函数、共享与循环图均按完整新版本安装；回滚必须找回原引用。
local old_config = {max_level = 50, items = {sword = {attack = 10}}}
local old_helper = {calculate = function(value) return value end} -- 线上状态中保存的辅助函数对象，默认数据快照不支持时应显式处理。
local nested_live = {config = old_config, helper = old_helper, removed = true} -- 包含共享配置和辅助函数的线上模块根表。
local nested_name = "hotupgrade_nested_fixture" -- 复杂嵌套状态 fixture 对应的模块名。
assert(package.loaded[nested_name] == nil)
package.loaded[nested_name] = nested_live
local nested_source = [[
local M = {}
M.config = {max_level = 100, items = {sword = {attack = 20}}, [1] = "index", [false] = true}
M.config.self = M.config
M.alias = M.config.items
M.helper = {calculate = function(value) return value * 2 end}
function M.get_max_level() return M.config.max_level end
return M
]]
local nested_stage = patch.stage({{name = nested_name, source = nested_source}}) -- 嵌套配置候选的 Stage 结果。
assert(nested_stage.ok, nested_stage.message)
assert(nested_live.config == old_config and old_config.max_level == 50)
assert(patch.commit(nested_stage.value).ok)
assert(package.loaded[nested_name] == nested_live and nested_live.config ~= old_config)
assert(nested_live.config.max_level == 100 and nested_live.config.items.sword.attack == 20)
assert(nested_live.config.self == nested_live.config and nested_live.alias == nested_live.config.items)
assert(nested_live.config[1] == "index" and nested_live.config[false] == true)
assert(nested_live.helper.calculate(3) == 6 and nested_live.get_max_level() == 100)
assert(nested_live.removed == nil and old_config.max_level == 50)
assert(patch.abort(nested_stage.value).ok)
assert(package.loaded[nested_name] == nested_live and nested_live.config == old_config)
assert(nested_live.helper == old_helper and nested_live.removed and nested_live.alias == nil)
assert(nested_live.get_max_level == nil)

for _, invalid_source in ipairs({
    "return setmetatable({}, {})",
    "return {[1] = true}",
    "return {config = setmetatable({}, {})}",
    "return {config = {inner = setmetatable({}, {})}}",
    "return {config = {[{}] = true}}",
    "return {config = {resource = io.stdout}}",
    "return {config = {worker = coroutine.create(function() end)}}",
    "local M = {}; M.config = {deep = {root = M}}; return M",
}) do
    local invalid = patch.stage({{name = nested_name, source = invalid_source}}) -- 导入状态不合法的候选结果。
    assert(not invalid.ok)
    assert(package.loaded[nested_name] == nested_live and nested_live.config == old_config)
    assert(nested_live.helper == old_helper and nested_live.removed)
end
local scalar_stage = patch.stage({{name = nested_name, source = "return {config = 100}"}}) -- 导出字段类型不匹配时的候选 Stage 结果。
assert(scalar_stage.ok and patch.commit(scalar_stage.value).ok and nested_live.config == 100)
assert(patch.abort(scalar_stage.value).ok and nested_live.config == old_config)
local root_reference = patch.stage({{name = nested_name, -- 候选对模块根表身份的直接引用，用于验证候选隔离规则。
    source = "local M = {}; M.config = {root = M}; return M"}})
assert(not root_reference.ok and root_reference.message:find("根导出表", 1, true))
-- 成功 finish 后，下一次 Stage 也能够校验并回滚已经在线的嵌套循环图。
nested_stage = patch.stage({{name = nested_name, source = nested_source}})
assert(nested_stage.ok and patch.commit(nested_stage.value).ok)
local installed_config = nested_live.config -- Commit 后安装到 live 上的配置字段引用。
nested_stage = patch.stage({{name = nested_name, source = "return {config = {max_level = 200}}"}})
assert(nested_stage.ok and patch.commit(nested_stage.value).ok)
assert(nested_live.helper == nil and nested_live.config.max_level == 200)
assert(patch.abort(nested_stage.value).ok)
assert(nested_live.config == installed_config and nested_live.config.self == installed_config)
assert(nested_live.helper.calculate(3) == 6)
package.loaded[nested_name] = nil
-- 独立 Lua 验证首次模块声明的本地加载记录：许可先于模块执行，失败回退缓存/来源/声明并释放许可。
local original_path = package.path
package.path = "build/hotupgrade-tests/host/lualib/?.lua;" .. package.path
local original_require = require -- 替换前的 Lua 全局 require 函数。
local permits = {} -- 测试 RPC 层已发放的模块许可记录。
local permit_sequence = 0 -- 模拟 Controller 逐次递增的许可编号。
local begin_count = 0 -- 测试中 begin_module_load 被调用的次数。
local fail_registration = false -- 控制登记 RPC 是否注入失败的测试开关。
local unique_calls = 0 -- 模拟 uniqueservice 被调用次数，验证并发创建只启动一次。
local last_loaded_value -- 最近一次原生 require 返回的依赖导出表。
local new_module_registrations = {} -- 模拟 Controller 收到的新模块登记请求记录。
local active_new_module_batch -- 测试当前开放的新模块登记批次身份。
local fail_new_module_registration  = false -- 模拟本批新模块登记失败，验证缓存和来源回退。
local pause_new_module_registration = false -- 暂停顶层新模块登记，验证 Update 在登记完成前不会进入普通模块 Stage。
local pause_service_registration    = false -- 暂停 Service 登记 RPC，制造其他协程并发 require 的窗口。
local fail_service_registration     = false -- 模拟 Service 登记失败，验证等待者醒来后拒绝加载。
local registration_wake_results     = {}    -- 测试调度器唤醒登记等待协程后的执行结果。
local forwarded = {} -- 跨 Service 转发到 Controller 的请求参数记录。
local control_dispatch -- 模拟 Service 注册后安装的热更协议回调。
local control_answer -- retpack 替身捕获的控制命令结果。
package.loaded.skynet =
{
    uniqueservice = function(name)
        assert(name == "flywow_hotupgrade_service")
        unique_calls = unique_calls + 1
        return 99
    end,
    register_protocol = function() end,
    dispatch = function(protocol, callback)
        assert(protocol == "hotupgrade")
        control_dispatch = callback
    end,
    retpack = function(answer) control_answer = answer end,
    pack = function() end,
    unpack = function() end,
    wait = function(thread)
        assert(thread == coroutine.running())
        coroutine.yield()
    end,
    wakeup = function(thread)
        registration_wake_results[thread] = table.pack(coroutine.resume(thread))
    end,
    getenv = function() return "build/hotupgrade-tests/host" end,
    call = function(hotupgrade_service_handle, _protocol, command, request)
        assert(hotupgrade_service_handle == 99)
        if command == "register" then
            if pause_service_registration then
                coroutine.yield()
            end
            if fail_service_registration then
                error("injected service registration RPC failure")
            end
            return {ok = true}
        elseif command == "newservice" or command == "uniqueservice" then
            forwarded[command] = request
            return {ok = true, value = {service_handle = command == "newservice" and 101 or 102}}
        elseif command == "cancel_service_creation" then
            forwarded.cancel = request
            return {ok = true}
        elseif command == "begin_module_load" then
            if fail_registration == "permit" then
                return {ok = false, code = "HU_FIXTURE_PERMIT_FAILED"}
            end
            begin_count = begin_count + 1
            permit_sequence = permit_sequence + 1
            local id = tostring(permit_sequence) -- 模拟许可 RPC 生成的唯一 permit_id。
            permits[id] = request.host_relative_path
            return {ok = true, value = {permit_id = id}}
        elseif command == "register_module" then
            assert(permits[request.permit_id] == request.host_relative_path)
            -- 从登记文件路径计算本地别名，验证发 RPC 前已发布同一个模块表。
            local cache_alias = request.host_relative_path:sub(1, -5):gsub("/", ".")
            assert(package.loaded[cache_alias] ~= nil)
            if request.host_relative_path == "lualib/hotupgrade_extra.lua" then
                assert(package.loaded.hotupgrade_extra == package.loaded[cache_alias])
                last_loaded_value = package.loaded.hotupgrade_extra
            end
            if fail_registration == "rpc" then
                error("injected registration RPC failure")
            elseif fail_registration == "register" then
                return {ok = false, message = "injected registration failure"}
            end
            permits[request.permit_id] = nil
            return {ok = true}
        elseif command == "register_new_module" then
            if pause_new_module_registration and request.host_relative_path == "lualib/hotupgrade_new_rules.lua" then
                coroutine.yield()
            end
            assert(request.batch_id == active_new_module_batch)
            if fail_new_module_registration then
                return {ok = false, message = "injected new module registration failure"}
            end
            new_module_registrations[#new_module_registrations + 1] = request.host_relative_path
            return {ok = true}
        elseif command == "cancel_module_load" then
            assert(permits[request.permit_id] == request.host_relative_path)
            permits[request.permit_id] = nil
            return {ok = true}
        end
        error("unexpected mock command: " .. command)
    end,
}
package.loaded["skynet.require"] = {require = original_require}
package.loaded.flywow_hotupgrade_native = {resolve = function(path) return flywow_result.success(path) end}
local hotupgrade = require "flywow_hotupgrade" -- 当前独立 Lua State 的受控模块加载和登记 API。
assert(unique_calls == 0, "文件顶部加载公开入口不能查询 Controller")
-- 直接验证公开合同：正常失败不抛错，创建成功载荷不再要求调用方理解 Controller record。
local invalid_name = hotupgrade.require(false) -- 非法模块名的公开失败结果。
assert(not invalid_name.ok and invalid_name.code == "HU_INVALID_REQUEST")
local direct_creation = hotupgrade.newservice("fixture_service") -- 受管理创建的公开成功载荷。
assert(direct_creation.ok and direct_creation.value == 101)
local original_rpc = package.loaded.skynet.call -- 临时模拟原生 RPC 抛错，验证边界转换。
package.loaded.skynet.call = function() error("fixture RPC failed") end
local failed_creation = hotupgrade.newservice("fixture_service") -- RPC 异常转换后的正常失败。
package.loaded.skynet.call = original_rpc
assert(not failed_creation.ok and failed_creation.code == "HU_RPC_FAILED")

assert(package.loaded.hotupgrade_test_result.call(hotupgrade.newservice, "fixture_service", "first", nil, "last") == 101)
assert(unique_calls == 1)
assert(forwarded.newservice.service_name == "fixture_service")
assert(forwarded.newservice.arguments.n == 3 and forwarded.newservice.arguments[1] == "first"
    and forwarded.newservice.arguments[2] == nil and forwarded.newservice.arguments[3] == "last")
assert(package.loaded.hotupgrade_test_result.call(hotupgrade.uniqueservice, "fixture_unique", "one", nil, "three") == 102)
assert(forwarded.uniqueservice.service_name == "fixture_unique" and not forwarded.uniqueservice.global)
assert(forwarded.uniqueservice.arguments.n == 3 and forwarded.uniqueservice.arguments[2] == nil)
assert(package.loaded.hotupgrade_test_result.call(hotupgrade.uniqueservice, true, "global_name", "arg") == 102)
assert(forwarded.uniqueservice.global and forwarded.uniqueservice.service_name == "global_name")
assert(forwarded.uniqueservice.arguments.n == 1 and forwarded.uniqueservice.arguments[1] == "arg")
assert(hotupgrade.cancel_service_creation(101).ok and forwarded.cancel.service_handle == 101)
assert(unique_calls == 1, "controller lookup happens exactly once per Lua State")
local registration = {} -- 本次提交给 register_service 的配置对象。
local missing_before_upgrade = hotupgrade.register_service(registration) -- 缺少必需回调时 register_service 的拒绝结果。
assert(not missing_before_upgrade.ok and missing_before_upgrade.code == "HU_INVALID_OPTIONS")
registration.before_upgrade = function() return true end
registration.service_update = false
local invalid_service_update = hotupgrade.register_service(registration) -- service_update 配置不合法时的登记拒绝结果。
assert(not invalid_service_update.ok and invalid_service_update.code == "HU_INVALID_OPTIONS")
registration.service_update = nil
local registration_module_path = "build/hotupgrade-tests/host/lualib/hotupgrade_registration_waiter.lua" -- 跨协程登记测试生成的 Lua 文件路径。
local registration_module_file = assert(io.open(registration_module_path, "wb")) -- 写入该测试模块源码的文件句柄。
assert(registration_module_file:write("return {value = function() return 7 end}"))
assert(registration_module_file:close())
pause_service_registration = true
local registered -- 首次 register_service 的返回结果。
local registration_thread = coroutine.create(function() -- 执行首次 require/Service 登记的主协程。
    registered = hotupgrade.register_service(registration)
end)
assert(coroutine.resume(registration_thread) and coroutine.status(registration_thread) == "suspended")
pause_service_registration = false
local registration_module -- 首次登记成功后加载得到的模块导出表。
local registration_waiter = coroutine.create(function() -- 在登记 RPC 未完成时并发 require 的等待协程。
    registration_module = package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_registration_waiter")
end)
assert(coroutine.resume(registration_waiter) and coroutine.status(registration_waiter) == "suspended")
assert(begin_count == 0, "登记结果未确定前 require 不应申请普通模块许可")
assert(coroutine.resume(registration_thread) and coroutine.status(registration_thread) == "dead")
assert(registered.ok, tostring(registered.code) .. ": " .. tostring(registered.message))
local registration_wake_result = registration_wake_results[registration_waiter] -- 登记完成后唤醒等待协程得到的结果。
assert(registration_wake_result and registration_wake_result[1]
    and coroutine.status(registration_waiter) == "dead")
assert(registration_module.value() == 7 and begin_count == 1)
print("HOTUPGRADE_SERVICE_REGISTRATION_WAIT_OK")
assert(os.remove(registration_module_path))
package.loaded.hotupgrade_registration_waiter = nil
package.loaded["lualib.hotupgrade_registration_waiter"] = nil
--- 通过 register_service 安装的协议回调发送控制请求，并返回 retpack 捕获的结果。
---@param command string prepare、update、abort 或 finish；本函数把它发送给测试 Service 接收器。
---@param batch_number integer 用于构造不同批次 ID 的编号。
---@param extra? table 本场景附加的控制内容；本函数合并到基础请求后发送。
---@return table 控制消息处理器回复的阶段结果。
local function target_control(command, batch_number, extra)
    local request = {batch_id = "fixture:" .. batch_number, modules = {}} -- 发送给模拟 Controller 的控制请求，带批次身份和模块列表。
    for name, value in pairs(extra or {}) do
        request[name] = value
    end

    -- 通过已登记的控制回调发送请求，捕获阶段结果供场景断言。
    control_dispatch(1, 99, command, request)
    return control_answer
end
registration.before_upgrade = function() return false end
assert(target_control("prepare", 1).code == "HU_SAFEPOINT_REQUIRED" and hotupgrade.patching)
assert(target_control("abort", 1).ok and not hotupgrade.patching)
registration.before_upgrade = function() error("unsafe") end
assert(target_control("prepare", 2).code == "HU_PREPARE_FAILED" and hotupgrade.patching)
assert(target_control("abort", 2).ok and not hotupgrade.patching)
registration.before_upgrade = function()
    assert(hotupgrade.patching)
    coroutine.yield()
    return true
end
local preparing = coroutine.create(function() assert(target_control("prepare", 3).ok) end) -- 执行 prepare 控制命令的协程，用于验证协议状态推进。
assert(coroutine.resume(preparing) and hotupgrade.patching)
assert(coroutine.status(preparing) == "suspended")
assert(coroutine.resume(preparing) and coroutine.status(preparing) == "dead")
local update_steps = {} -- 按顺序记录候选 stage、commit 和 finish 调用。
local original_stage = patch.stage -- 替换前的模块 Stage 函数，测试后恢复。
local original_commit = patch.commit -- 替换前的模块 Commit 函数，测试后恢复。
patch.stage = function(entries)
    update_steps[#update_steps + 1] = "stage"
    return original_stage(entries)
end
patch.commit = function(stage)
    update_steps[#update_steps + 1] = "commit"
    return original_commit(stage)
end
registration.after_upgrade = function()
    update_steps[#update_steps + 1] = "after_upgrade"
    return true
end
-- 提供一个真实候选，验证有普通模块时仍先 Stage 与 Commit，再执行检查回调。
local ordinary_update =
{
    modules = -- 提供一个已在线的普通模块，让 Update 真正进入 Stage。
    {
        {name = "logic", host_relative_path = "logic.lua", source = source}, -- 已有线上模块和本轮候选源码。
    },
}
assert(target_control("update", 3, ordinary_update).ok and hotupgrade.patching)
patch.stage = original_stage
patch.commit = original_commit
registration.after_upgrade = nil
assert(table.concat(update_steps, ",") == "stage,commit,after_upgrade")
assert(target_control("finish", 3).ok and not hotupgrade.patching)
assert(target_control("update", 3).code == "HU_STALE_BATCH")
registration.before_upgrade = function() return true end
assert(target_control("prepare", 5).ok)
assert(target_control("abort", 3).code == "HU_STALE_BATCH" and hotupgrade.patching)
-- 模拟 Update 发生未被阶段内部捕获的异常，验证目标自行收尾后 Controller 仍可确认 Abort。
patch.stage = function() error("injected stage exception") end
assert(target_control("update", 5, ordinary_update).code == "HU_CONTROL_FAILED" and not hotupgrade.patching)
patch.stage = original_stage
assert(target_control("abort", 5).ok and not hotupgrade.patching)
assert(target_control("stage", 6).code == "HU_UNKNOWN_COMMAND")
assert(target_control("activate", 6).code == "HU_UNKNOWN_COMMAND")
for _, failure in ipairs({"execute", "path", "register", "rpc"}) do
    _G.require = function(name)
        assert(next(permits), "实际模块执行前必须已取得许可")
        if failure == "execute" then
            package.loaded[name] = {}
            error("injected module failure")
        end
        local value, path = original_require(name) -- 原生 require 返回的模块导出值。
        return value, failure == "path" and "other.lua" or path
    end
    fail_registration = failure
    local loaded_ok = pcall(package.loaded.hotupgrade_test_result.call, hotupgrade.require, "hotupgrade_extra") -- 首次受控加载的 pcall 成功标志。
    _G.require = original_require
    assert(not loaded_ok and next(permits) == nil)
    assert(package.loaded.hotupgrade_extra == nil and package.loaded["lualib.hotupgrade_extra"] == nil)
end
-- 许可拒绝发生在缓存快照之前，两个缓存槽都必须保留原值。
fail_registration = "permit"
local permit_rejected_cache = {} -- 许可拒绝场景下的预存 package.loaded 值快照。
package.loaded.hotupgrade_extra = permit_rejected_cache
package.loaded["lualib.hotupgrade_extra"] = permit_rejected_cache
assert(not pcall(package.loaded.hotupgrade_test_result.call, hotupgrade.require, "hotupgrade_extra"))
assert(package.loaded.hotupgrade_extra == permit_rejected_cache)
assert(package.loaded["lualib.hotupgrade_extra"] == permit_rejected_cache)
package.loaded.hotupgrade_extra = nil
package.loaded["lualib.hotupgrade_extra"] = nil
fail_registration = false
-- 登记失败后新增的来源记录也必须撤销；不能把留下的表当成合法既有缓存。
package.loaded.hotupgrade_extra = last_loaded_value
local loaded_ok, load_error = pcall(package.loaded.hotupgrade_test_result.call, hotupgrade.require, "hotupgrade_extra") -- 首次受控加载的 pcall 成功标志。
assert(not loaded_ok and tostring(load_error):find("HU_INVALID_PATH", 1, true), tostring(loaded_ok) .. ": " .. tostring(load_error))
assert(package.loaded.hotupgrade_extra == last_loaded_value and next(permits) == nil)
package.loaded.hotupgrade_extra = nil
fail_registration = false
local declarations_before = begin_count -- 加载额外模块之前 Controller 已登记模块的数量。
local extra = package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_extra") -- 通过受控 require 加载的额外模块。
assert(extra.value() == 1 and begin_count == declarations_before + 1 and next(permits) == nil)
assert(package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_extra") == extra and begin_count == declarations_before + 1)
assert(package.loaded["lualib.hotupgrade_extra"] == extra)

-- 双缓存命中时也不得覆盖其他加载器占用的别名。
package.preload["lualib.hotupgrade_extra"] = function() return {} end
local conflict = hotupgrade.require("hotupgrade_extra")
assert(not conflict.ok and conflict.code == "HU_DUPLICATE_MODULE")
package.preload["lualib.hotupgrade_extra"] = nil

-- 别名丢失后应复用原导出表，不能再次向 Controller 申请许可。
package.loaded["lualib.hotupgrade_extra"] = nil
assert(package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_extra") == extra)
assert(package.loaded["lualib.hotupgrade_extra"] == extra and begin_count == declarations_before + 1)

local original_value = extra.value -- extra 模块加载前保存的业务字段值。
assert(target_control("prepare", 7).ok)
-- 候选代码验证首次 require 的参数，然后安装不同的业务函数。
local extra_module_source = [[
    local name, path = ...
    assert(name == "hotupgrade_extra")
    assert(path == "build/hotupgrade-tests/host/lualib/hotupgrade_extra.lua")
    return {value = function() return 2 end}
]]
control_dispatch(1, 99, "update", {
    batch_id = "fixture:7", -- 与前一条 Prepare 对应的活动批次。
    modules  =              -- 本次替换的候选模块，用于验证原始加载参数和缓存身份。
    {
        {
            name               = "lualib.hotupgrade_extra",     -- 目标 State 中的缓存别名。
            host_relative_path = "lualib/hotupgrade_extra.lua", -- 目标根据这个文件路径读取首次加载参数。
            source             = extra_module_source,         -- Update 在目标 State 执行的候选源码。
        },
    },
})
assert(control_answer.ok, control_answer.message)
assert(extra.value() == 2 and package.loaded.hotupgrade_extra == extra)
assert(package.loaded["lualib.hotupgrade_extra"] == extra)
assert(target_control("abort", 7).ok and extra.value == original_value)

--- 把测试用 Lua 依赖写入正式目录，供 new_modules 加载场景使用。
---@param name string 测试模块名；本函数在 lualib 下创建同名 Lua 文件。
---@param source string 测试模块源码；本函数完整写入新文件。
---@return nil 无返回值；场景断言或文件操作失败会终止测试。
local function write_new_module_fixture(name, source)
    local output = assert(io.open("build/hotupgrade-tests/host/lualib/" .. name .. ".lua", "wb")) -- 生成新模块 fixture 时打开的输出文件句柄。
    assert(output:write(source) and output:close())
end
write_new_module_fixture("hotupgrade_new_dependency", "return {value = function() return 40 end}")
write_new_module_fixture("hotupgrade_new_rules", [[
local hotupgrade = require "flywow_hotupgrade"
local dependency = package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_new_dependency")
return {value = function() return dependency.value() + 2 end}
]])
write_new_module_fixture("hotupgrade_early_module", "return {value = 1}")
write_new_module_fixture("hotupgrade_unlisted_dependency", "return {value = 1}")
write_new_module_fixture("hotupgrade_bad_new_parent", [[
local hotupgrade = require "flywow_hotupgrade"
return package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_unlisted_dependency")
]])
registration.service_update = {state = {}, functions = {}}
local declarations_before_new_modules = begin_count -- 登记新增依赖前已声明模块数量，验证新增模块不会混入普通登记。
active_new_module_batch = "fixture:8"
assert(target_control("prepare", 8).ok)
local new_module_service_patch_source = [[return function()
    return {new_modules = {"hotupgrade_new_rules", "hotupgrade_new_dependency"}}
end]]
local new_module_update -- 首次 Update 协程返回的结果；恢复后由主测试协程检查。
local staged_calls = 0   -- 统计登记窗口前后的 Stage 次数，确认只在新模块登记成功后执行。
patch.stage = function(...)
    staged_calls = staged_calls + 1
    -- 候选执行期间仍使用本批声明权限；清单外加载不能走普通许可。
    local permits_before_stage = begin_count
    local loaded           -- 清单外模块是否意外加载成功。
    local undeclared_error -- 首次 Update 上下文拒绝清单外模块的结构化错误。
    loaded, undeclared_error = pcall(package.loaded.hotupgrade_test_result.call, hotupgrade.require, "hotupgrade_early_module")
    assert(not loaded and tostring(undeclared_error):find("HU_NEW_MODULE_NOT_DECLARED", 1, true))
    assert(begin_count == permits_before_stage)
    return original_stage(...)
end
pause_new_module_registration = true
local updating = coroutine.create(function() -- 执行 Update 协程；新模块登记 yield 期间确认普通模块 Stage 尚未开始。
    new_module_update = target_control("update", 8,
    {
        modules              = ordinary_update.modules,           -- 需要等新模块登记完成的普通候选。
        service_patch_source = new_module_service_patch_source,    -- 声明本批要首次加载的新依赖。
    })
end)
local update_resumed -- 首次 Update 协程是否正常执行到暂停点。
local update_failure -- 协程恢复失败时的诊断，供断言报告。
update_resumed, update_failure = coroutine.resume(updating)
assert(update_resumed and coroutine.status(updating) == "suspended", tostring(update_failure) .. ": " .. tostring(new_module_update and new_module_update.message))
assert(staged_calls == 0)
pause_new_module_registration = false
assert(coroutine.resume(updating) and coroutine.status(updating) == "dead")
assert(staged_calls == 1)
patch.stage = original_stage
assert(new_module_update.ok, tostring(new_module_update.code) .. ": " .. tostring(new_module_update.message))
assert(begin_count == declarations_before_new_modules)
assert(table.concat(new_module_registrations, ",") == "lualib/hotupgrade_new_dependency.lua,lualib/hotupgrade_new_rules.lua")
assert(package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_new_rules").value() == 42)
assert(target_control("finish", 8).ok)
active_new_module_batch = "fixture:9"
assert(target_control("prepare", 9).ok)
local early_service_patch_source = [[return function()
    local hotupgrade = require "flywow_hotupgrade"
    package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_early_module")
    return {new_modules = {"hotupgrade_early_module"}}
end]]
local early_result = target_control("update", 9, {service_patch_source = early_service_patch_source}) -- 新模块登记窗口开放前发送 Update 的失败结果。
assert(not early_result.ok and early_result.code == "HU_SERVICE_STAGE_FAILED")
assert(early_result.details and early_result.details.cause_code == "HU_NEW_MODULE_NOT_DECLARED", tostring(early_result.message) .. ": " .. tostring(early_result.details and early_result.details.cause_code))
assert(target_control("abort", 9).ok)
active_new_module_batch = "fixture:10"
assert(target_control("prepare", 10).ok)
local undeclared_result = target_control("update", 10, -- 候选尝试加载未声明模块时的失败结果。
    {service_patch_source = [[return function() return {new_modules = {"hotupgrade_bad_new_parent"}} end]]})
assert(not undeclared_result.ok and undeclared_result.code == "HU_NEW_MODULE_FAILED")
assert(undeclared_result.details.cause_code == "HU_NEW_MODULE_NOT_DECLARED")
assert(begin_count == declarations_before_new_modules)
assert(target_control("abort", 10).ok)
-- 新模块登记失败时撤销本次两个缓存键；此前已成功登记的模块仍可复用。
active_new_module_batch = "fixture:11"
assert(target_control("prepare", 11).ok)
fail_new_module_registration = true
local rejected_new_module = target_control("update", 11, -- 新模块登记 RPC 被注入失败后的 Update 结果。
    {service_patch_source = [[return function() return {new_modules = {"hotupgrade_early_module"}} end]]})
fail_new_module_registration = false
assert(rejected_new_module.code == "HU_NEW_MODULE_FAILED")
assert(package.loaded.hotupgrade_early_module == nil and package.loaded["lualib.hotupgrade_early_module"] == nil)
assert(target_control("abort", 11).ok)
-- 登记失败已回退缓存；Abort 清理批次上下文后，保留在测试目录的文件可普通重试。
local declarations_before_retry = begin_count -- 失败前的许可计数，用于确认重试重新申请。
local retried_new_module = package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_early_module") -- 夹具文件仍在，重试普通首次加载。
assert(retried_new_module.value == 1 and begin_count == declarations_before_retry + 1 and next(permits) == nil)
assert(package.loaded.hotupgrade_early_module == retried_new_module)
assert(package.loaded["lualib.hotupgrade_early_module"] == retried_new_module)
assert(package.loaded.hotupgrade_test_result.call(hotupgrade.require, "hotupgrade_new_rules").value() == 42)
for _, name in ipairs({"hotupgrade_new_dependency", "hotupgrade_new_rules", "hotupgrade_early_module",
    "hotupgrade_unlisted_dependency", "hotupgrade_bad_new_parent"}) do
    assert(os.remove("build/hotupgrade-tests/host/lualib/" .. name .. ".lua"))
end
registration.service_update = nil

-- 新 Lua State 的登记 RPC 失败后，已等待的首次 require 必须醒来并拒绝加载。
local registration_module_file = assert(io.open(registration_module_path, "wb")) -- 写入该测试模块源码的文件句柄。
assert(registration_module_file:write("return {value = function() return 7 end}"))
assert(registration_module_file:close())
local isolated_hotupgrade = assert(loadfile("hotupgrade/lualib/flywow_hotupgrade.lua", "t", _ENV))() -- 用独立环境重新加载的 HotUpgrade API，避免污染已运行的测试 State。
fail_service_registration = true
pause_service_registration = true
local failed_registration -- 被暂停或注入失败的 Service 登记 RPC 结果。
local failed_registration_thread = coroutine.create(function() -- 执行失败登记的 require 协程。
    failed_registration = isolated_hotupgrade.register_service({before_upgrade = function() return true end})
end)
assert(coroutine.resume(failed_registration_thread) and coroutine.status(failed_registration_thread) == "suspended")
pause_service_registration = false
local failed_require_error -- 等待登记失败的普通 require 协程捕获的错误。
local failed_require_thread = coroutine.create(function() -- 执行上述失败 require 的协程句柄。
    local loaded, failure = pcall(package.loaded.hotupgrade_test_result.call, isolated_hotupgrade.require, "hotupgrade_registration_waiter") -- 隔离 HotUpgrade 实例的 require 是否成功。
    assert(not loaded)
    failed_require_error = failure
end)
local begin_count_before_failed_registration = begin_count -- 失败登记发生前 Controller 许可请求计数，用于验证清理。
assert(coroutine.resume(failed_require_thread) and coroutine.status(failed_require_thread) == "suspended")
assert(coroutine.resume(failed_registration_thread) and coroutine.status(failed_registration_thread) == "dead")
assert(failed_registration.code == "HU_RPC_FAILED")
local failed_wake_result = registration_wake_results[failed_require_thread] -- 登记失败后被唤醒协程拿到的错误结果。
assert(failed_wake_result and failed_wake_result[1] and coroutine.status(failed_require_thread) == "dead")
assert(tostring(failed_require_error):find("HU_SERVICE_NOT_REGISTERED", 1, true))
assert(begin_count == begin_count_before_failed_registration)
assert(os.remove(registration_module_path))
print("HOTUPGRADE_SERVICE_REGISTRATION_FAILURE_OK")
package.path = original_path
print("HOTUPGRADE_FOUNDATION_LIFECYCLE_OK")
print("HOTUPGRADE_FOUNDATION_OK")
