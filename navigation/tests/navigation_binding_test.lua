--- 职责：对真实 Native/Lua ABI 验证加载、路径、Context 隔离及关闭失败。
--- 边界：独立测试；只读取调用方生成的测试 BMAP，不需要业务或 Skynet Service。
--- 输入：框架根、Native 目录、BMAP 路径；输出：断言通过标记，失败退出非零。
package.path = arg[1] .. "/navigation/lualib/?.lua;" .. package.path
package.cpath = arg[2] .. "/?.so;" .. package.cpath

local navigation = require "flywow_navigation"

-- 直接 Native 与 Lua Wrapper 必须共享同一合同；参数错误只返回一个失败结果。
local native = require "flywow_navigation_native"
for name, method in pairs(native) do
    local returned = table.pack(method()) -- 缺少必填参数，覆盖每个模块入口的验证失败。
    assert(returned.n == 1, name .. " must return exactly one result")
    assert(returned[1].ok == false and returned[1].code == "INVALID_ARGUMENT")
    assert(returned[1].value == nil and type(returned[1].message) == "string")
end

--- 超限文件在分配文件缓冲前拒绝；这里只读 sparse 文件的长度，不消费 128 MiB。
-- 保存 load_map 的执行结果；失败码保留给当前调用流程处理。
local oversized_result = navigation.load_map(arg[4])
local oversized, size_error = oversized_result.value, not oversized_result.ok and oversized_result or nil
assert(oversized == nil and size_error.code == "BMAP_SIZE_OVERFLOW")
-- 保存 load_map 的执行结果；失败码保留给当前调用流程处理。
local loaded_result = navigation.load_map(arg[3])
local loaded, load_error = loaded_result.value, not loaded_result.ok and loaded_result or nil
assert(loaded, load_error and load_error.message)
assert(loaded.map_id == 17 and loaded.map_version == 2)

--- Navigation 配置与 UnitProfile 分离；稀疏 ID 排序后可查，重复 ID 拒绝替换。
local profiles =
{
    {
        unit_id = 10000,
        radius_mm = 300,
        max_step_mm = 1000,
        max_slope_permille = 1000,
    },
    {
        unit_id = 1,
        radius_mm = 0,
        max_step_mm = 1000,
        max_slope_permille = 1000,
        area_cost_permille = { [0] = 2000 },
        area_allowed = { [0] = 0 }, -- 数字 0 按原 Lua 真值规则为允许。
    },
}
profiles.source = false -- 命名字段不属于稠密 NavigationProfile 数组。
-- 保存 load_navigation_profiles 的执行结果；失败码保留给当前调用流程处理。
local empty_profiles_result = navigation.load_navigation_profiles({})
local empty_profiles, empty_error = empty_profiles_result.value, not empty_profiles_result.ok and empty_profiles_result or nil
assert(empty_profiles == nil and empty_error.code == "INVALID_ARGUMENT")
-- 保存 load_navigation_profiles 的执行结果；失败码保留给当前调用流程处理。
local sparse_profiles_result = navigation.load_navigation_profiles({
    [1] = profiles[1],
    [3] = profiles[2],
})
local sparse_profiles, sparse_error = sparse_profiles_result.value, not sparse_profiles_result.ok and sparse_profiles_result or nil
assert(sparse_profiles == nil and sparse_error.code == "INVALID_ARGUMENT")
-- 保存 load_navigation_profiles 的执行结果；失败码保留给当前调用流程处理。
local duplicate_profiles_result = navigation.load_navigation_profiles({ profiles[2], profiles[2] })
local duplicate_profiles, duplicate_error = duplicate_profiles_result.value, not duplicate_profiles_result.ok and duplicate_profiles_result or nil
assert(duplicate_profiles == nil and duplicate_error.code == "INVALID_AGENT")
-- 保存 load_navigation_profiles 的执行结果；失败码保留给当前调用流程处理。
local invalid_profiles_result = navigation.load_navigation_profiles({
    { unit_id = 1, radius_mm = "invalid", max_step_mm = 1000, max_slope_permille = 1000 },
})
local invalid_profiles, invalid_profile_error = invalid_profiles_result.value, not invalid_profiles_result.ok and invalid_profiles_result or nil
assert(invalid_profiles == nil and invalid_profile_error.code == "INVALID_ARGUMENT")

assert((navigation.load_navigation_profiles(profiles)).value)
local first = assert((navigation.new_context(17)).value)
local second = assert((navigation.new_context(17)).value)
assert((first:unit_radius_mm(1)).value == 0)
assert((first:unit_radius_mm(10000)).value == 300)

local updated_profiles = {
    {
        unit_id = 1,
        radius_mm = 100,
        max_step_mm = 1000,
        max_slope_permille = 1000,
        area_cost_permille = { [0] = 2000 },
        area_allowed = { [0] = 0 },
    },
    profiles[1],
}
-- 活跃会话必须保持原占位规则，不能只保证本次读取快照仍有效。
-- 保存 load_navigation_profiles 的执行结果；失败码保留给当前调用流程处理。
local denied_profiles_result = navigation.load_navigation_profiles(updated_profiles)
local denied_profiles, denied_profile_error = denied_profiles_result.value, not denied_profiles_result.ok and denied_profiles_result or nil
assert(denied_profiles == nil and denied_profile_error.code == "PROFILES_IN_USE")
assert((first:unit_radius_mm(1)).value == 0)
assert((first:map_version()).value == 2)
local start = { x_mm = 750, y_mm = 0, z_mm = 750 }
local goal = { x_mm = 1750, y_mm = 0, z_mm = 1750 }
-- 第三个参数控制地面查询。无效值在创建会话前拒绝，空中限制不影响地面。
for _, limits in ipairs({ { nodes = 0 }, { expanded = 65536 }, { nodes = "1" } }) do
    local invalid = navigation.new_context(17, nil, limits)
    assert(not invalid.ok and invalid.code == "INVALID_ARGUMENT")
end
local limited = assert(navigation.new_context(17, nil, { expanded = 1 }).value)
local exhausted = limited:find_path(1, start, goal, 1, true)
assert(not exhausted.ok and exhausted.code == "SEARCH_BUDGET_EXCEEDED" and exhausted.value == nil)
assert(limited:find_path(1, start, start, 1).ok)
assert(limited:close().ok)
local sparse = assert(navigation.new_context(17, { nodes = 1 }, { nodes = 1 }).value)
local ranged = sparse:find_path_to_range(1, start, goal, 0, 1, true)
assert(not ranged.ok and ranged.code == "SEARCH_BUDGET_EXCEEDED")
assert(sparse:close().ok)
local air_only_limit = assert(navigation.new_context(17, { expanded = 1 }).value)
assert(air_only_limit:find_path(1, start, goal, 1).ok)
assert(air_only_limit:close().ok)

local placed = assert((first:place_unit(1, 1, { x_mm = 751, y_mm = 91, z_mm = 752 })).value)
assert(placed.x_mm == 751 and placed.y_mm == 0 and placed.z_mm == 752)
local moved = assert((first:move_unit(1, 1, placed, { x_mm = 754, y_mm = -91, z_mm = 755 })).value)
assert(moved.x_mm == 754 and moved.y_mm == 0 and moved.z_mm == 755)
assert((first:set_cell_rule(1, 1, "block")).value)
-- 保存 place_unit 的执行结果；失败码保留给当前调用流程处理。
local blocked_start_result = first:place_unit(1, 2, start)
local blocked_start, blocked_start_error = blocked_start_result.value, not blocked_start_result.ok and blocked_start_result or nil
assert(blocked_start == nil and blocked_start_error.code == "MOVE_BLOCKED")
assert((second:place_unit(1, 1, start)).value)
assert((second:place_unit(1, 2, start)).value) -- 未设置规则时沿用默认允许重叠。
assert((first:set_cell_rule(1, 1, "allow")).value)
assert((first:place_unit(1, 3, start)).value)
assert((first:set_cell_rule(1, 1, "default")).value)
assert((first:place_unit(1, 4, start)).value)
assert((first:set_cell_rule(3, 3, "block")).value)
assert((first:place_unit(1, 5, goal)).value)
-- 保存 place_unit 的执行结果；失败码保留给当前调用流程处理。
local blocked_result = first:place_unit(1, 6, goal)
local blocked, block_error = blocked_result.value, not blocked_result.ok and blocked_result or nil
assert(blocked == nil and block_error.code == "MOVE_BLOCKED")
assert((first:release_unit(5)).value)
-- 保存 set_cell_rule 的执行结果；失败码保留给当前调用流程处理。
local bad_rule_result = first:set_cell_rule(3, 3, "invalid")
local bad_rule, bad_rule_error = bad_rule_result.value, not bad_rule_result.ok and bad_rule_result or nil
assert(bad_rule == nil and bad_rule_error.code == "INVALID_ARGUMENT")
-- 保存 set_cell_rule 的执行结果；失败码保留给当前调用流程处理。
local outside_result = first:set_cell_rule(5, 5, "block")
local outside, outside_error = outside_result.value, not outside_result.ok and outside_result or nil
assert(outside == nil and outside_error.code == "OUT_OF_BOUNDS")
-- 保存 find_path 的执行结果；失败码保留给当前调用流程处理。
local path_result = first:find_path(1, start, goal, 1)
local path, path_error = path_result.value, not path_result.ok and path_result or nil
assert(path, path_error and path_error.message)
assert((path:count()).value >= 2 and (path:length_mm()).value > 0)
assert((path:world_point(1)).value.x_mm == start.x_mm)
-- 保存 world_point 的执行结果；失败码保留给当前调用流程处理。
local invalid_point_result = path:world_point(0)
local invalid_point, point_error = invalid_point_result.value, not invalid_point_result.ok and invalid_point_result or nil
assert(invalid_point == nil)
assert(point_error.code == "INVALID_ARGUMENT")

local ok, map_error = pcall(navigation.load_map, 123)
assert(ok)
assert(not map_error.ok and map_error.value == nil)
assert(map_error.code == "INVALID_ARGUMENT")

local id_ok, map_id_error = pcall(navigation.new_context, 0)
assert(id_ok)
assert(not map_id_error.ok and map_id_error.value == nil)
assert(map_id_error.code == "INVALID_ARGUMENT")

-- 保存 load_map 的执行结果；失败码保留给当前调用流程处理。
local replacement_map_result = navigation.load_map(arg[5])
local replacement_map, replacement_error = replacement_map_result.value, not replacement_map_result.ok and replacement_map_result or nil
assert(replacement_map, replacement_error and replacement_error.message)
assert(replacement_map.map_id == 17 and replacement_map.map_version == 3)
assert((first:map_version()).value == 2) -- 已有 Context 固定旧地图。

-- 保存 query_cell 的执行结果；失败码保留给当前调用流程处理。
local old_map_query_result = navigation.query_cell(17, 2, start)
local old_map_query, old_map_error = old_map_query_result.value, not old_map_query_result.ok and old_map_query_result or nil
assert(old_map_query == nil and old_map_error.code == "MAP_VERSION_MISMATCH")
assert((navigation.query_cell(17, 3, start)).value.walkable)

-- 保存 close 的执行结果；失败码保留给当前调用流程处理。
local close_result = first:close()
assert(close_result.ok == true and close_result.value == nil)
assert(first:close().ok == true)
-- 保存 find_path 的执行结果；失败码保留给当前调用流程处理。
local closed_result = first:find_path(1, start, goal, 1)
local closed, closed_error = closed_result.value, not closed_result.ok and closed_result or nil
assert(closed == nil and closed_error.code == "CONTEXT_CLOSED")
assert((second:release_unit(1)).value)
second:close()
assert((navigation.load_navigation_profiles(updated_profiles)).value)
local updated_context = assert((navigation.new_context(17)).value)
assert((updated_context:unit_radius_mm(1)).value == 100)
updated_context:close()
assert((navigation.load_navigation_profiles(profiles)).value)

-- 真实调用覆盖 record 中的 Path userdata、推进结果和 Range 查询，确保迁移保持合同。
local third = assert((navigation.new_context(17)).value)
assert((third:map_version()).value == 3)
assert((third:cell_size_mm()).value == 500)

assert((third:place_unit(1, 7, start)).value)
local third_path = assert((third:find_path(1, start, goal, 7)).value)
local paused = assert((third:advance_path({
    unit_id          = 1,
    unit_instance_id = 7,
    distance_mm = 0,
    path        = third_path,
    from_world  = start,
})).value)
assert(paused.status == "moving" and not paused.moved and paused.consumed_mm == 0)

local advanced = assert((third:advance_path({
    unit_id          = 1,
    unit_instance_id = 7,
    distance_mm = 5000,
    path        = third_path,
    from_world  = start,
})).value)
assert(advanced.status == "reached" and advanced.moved)
assert(advanced.position.x_mm == goal.x_mm and advanced.position.y_mm == 0)

assert((third:move_unit(1, 7, goal, goal)).value)
assert(((third:find_path_to_range(1, goal, start, 500, 7)).value:count()).value > 0)
-- 保存 advance_path 的执行结果；失败码保留给当前调用流程处理。
local wrong_path_result = third:advance_path({
    unit_id          = 1,
    unit_instance_id = 7,
    distance_mm = 10,
    path        = third,
    from_world  = goal,
})
local wrong_path, wrong_path_error = wrong_path_result.value, not wrong_path_result.ok and wrong_path_result or nil
assert(wrong_path == nil and wrong_path_error.code == "INVALID_ARGUMENT")
assert((third:release_unit(7)).value)
third:close()
assert((third_path:count()).value > 0) -- immutable Path 不依赖 Context 的动态内存。
local path_meta = getmetatable(third_path)
path_meta.__gc(third_path)
path_meta.__gc(third_path) -- 重复 GC 不允许二次析构 Native Path。
-- 保存 count 的执行结果；失败码保留给当前调用流程处理。
local dead_path_result = third_path:count()
local dead_path, dead_path_error = dead_path_result.value, not dead_path_result.ok and dead_path_result or nil
assert(dead_path == nil and dead_path_error.code == "INVALID_ARGUMENT")
-- 未显式 close 的会话由 GC 注销；独立 Path 不应阻止换表。
local gc_context = assert((navigation.new_context(17)).value)
gc_context = nil
collectgarbage("collect")
assert((navigation.load_navigation_profiles(updated_profiles)).value)

-- 非法预算不能留下阻止换表的会话。
-- 保存 new_context 的执行结果；失败码保留给当前调用流程处理。
local invalid_context_result = navigation.new_context(17, { nodes = 0 })
local invalid_context, invalid_context_error = invalid_context_result.value, not invalid_context_result.ok and invalid_context_result or nil
assert(invalid_context == nil and invalid_context_error.code == "INVALID_ARGUMENT")
-- 保存 new_context 的执行结果；失败码保留给当前调用流程处理。
local oversized_context_result = navigation.new_context(17, { nodes = 8193 })
local oversized_context, oversized_context_error = oversized_context_result.value, not oversized_context_result.ok and oversized_context_result or nil
assert(oversized_context == nil and oversized_context_error.code == "INVALID_ARGUMENT")
assert((navigation.load_navigation_profiles(profiles)).value)
collectgarbage("collect")
print("FLYWOW_NAVIGATION_BINDING_OK")
