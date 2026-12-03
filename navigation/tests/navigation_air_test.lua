--- 职责：真实固定 Lua ABI 下验证可选加载、空中完整调用链、错误返回与释放。
local root, native_dir, bmap_path, airnav_path = ...
package.path = root .. "/navigation/lualib/?.lua;" .. package.path
package.cpath = native_dir .. "/?.so;" .. package.cpath

local navigation = require "flywow_navigation"

---@param x integer 世界 X，单位毫米。
---@param y integer 世界高度，单位毫米。
---@param z integer 世界 Z，单位毫米。
---@return FlyWowNavigationPosition position 调用方持有的世界毫米位置。
local function position(x, y, z)
    return { x_mm = x, y_mm = y, z_mm = z }
end

---@param value any 失败调用提取的 value，必须为 nil。
---@param err FlyWowResult<any>? 统一失败结果，包含稳定 code。
---@param code string 本场景预期的错误码。
---@return nil 无返回值；断言不符时终止测试。
local function error_code(value, err, code)
    assert(value == nil and err.code == code, err and err.code or "unexpected success")
end

assert((navigation.load_map(bmap_path, airnav_path)).value)
local context = assert((navigation.new_context(17)).value)
-- 保存 find_path 的执行结果；失败码保留给当前调用流程处理。
local ground_value_result = context:find_path(1, position(250, 0, 250), position(750, 0, 250), 1)
local ground_value, ground_error = ground_value_result.value, not ground_value_result.ok and ground_value_result or nil
error_code(ground_value, ground_error, "INVALID_AGENT")

assert((context:set_air_obstacle
{
    handle = 1,
    min    = position(200, 800, 1700),
    max    = position(300, 1200, 1800),
}).value)
local path = assert((context:find_air_path
{
    start          = position(250, 1000, 1750),
    target         = position(2750, 1000, 1750),
    flight_y_mm    = 1000,
    body           = { radius_mm = 50, half_height_mm = 200 },
    exclude_handle = 1,
}).value)
assert((path:count()).value > 2)
-- 改变登记体积，使其与 Path 固定尺寸不符；失败仍须报告真实登记中心。
local changed_body = context:set_air_obstacle {
    handle = 1, -- 已登记对象；只调整半径，不移动中心。
    min = position(150, 800, 1650), -- 新下界，与 Path 的半径 50 不匹配。
    max = position(350, 1200, 1850), -- 新上界，中心仍为 (250,1000,1750)。
}
assert(changed_body.ok)
local rejected = context:advance_air_path { handle = 1, path = path, distance_mm = 100 }
assert(rejected.ok == false and rejected.code == "INVALID_ARGUMENT")
assert(rejected.position == nil and rejected.value == nil)
assert(rejected.details.position.x_mm == 250 and rejected.details.position.y_mm == 1000
    and rejected.details.position.z_mm == 1750)
local restored_body = context:set_air_obstacle {
    handle = 1, -- 恢复原 Path 对应体积，后续继续同一条路径。
    min = position(200, 800, 1700), -- 原始下界。
    max = position(300, 1200, 1800), -- 原始上界。
}
assert(restored_body.ok)

local reached = false
for _ = 1, 100 do
    local result = assert((context:advance_air_path { handle = 1, path = path, distance_mm = 100 }).value)
    if result.status == "reached" then
        reached = true
        break
    end
    assert(result.status == "moving")
end

assert(reached)

local result = assert((context:sweep_air
{
    from           = position(250, 10100, 1750),
    to             = position(2750, 10100, 1750),
    body           = { radius_mm = 50, half_height_mm = 200 },
    exclude_handle = 1,
}).value)
assert(result.kind == "static" and result.time_numerator and result.time_denominator)

-- 保存 Navigation 的执行结果；失败码保留给当前调用流程处理。
local value_result = context:move_air { handle = 1, target = position(250, 1000, 1750) }
local value, err = value_result.value, not value_result.ok and value_result or nil
error_code(value, err, "BLOCKED")
assert((context:remove_air_obstacle { handle = 1 }).value)
assert((context:remove_air_obstacle { handle = 1 }).value)
-- 保存 Navigation 的执行结果；失败码保留给当前调用流程处理。
local value_result = context:set_air_obstacle { handle = 0, min = position(0, 0, 0), max = position(1, 1, 1) }
value, err = value_result.value, not value_result.ok and value_result or nil
error_code(value, err, "INVALID_ARGUMENT")
-- 保存 load_map 的执行结果；失败码保留给当前调用流程处理。
local value_result = navigation.load_map(bmap_path, airnav_path .. ".missing")
value, err = value_result.value, not value_result.ok and value_result or nil
error_code(value, err, "IO_ERROR")
-- 保存 load_map 的执行结果；失败码保留给当前调用流程处理。
local value_result = navigation.load_map(bmap_path, "")
value, err = value_result.value, not value_result.ok and value_result or nil
error_code(value, err, "INVALID_ARGUMENT")

assert((navigation.load_map(bmap_path)).value)
local old = assert((context:sweep_air
{
    from = position(250, 1000, 1750),
    to   = position(2750, 1000, 1750),
    body = { radius_mm = 0, half_height_mm = 0 },
}).value)
assert(old.kind == "static")

local fresh = assert((navigation.new_context(17, { buckets = 2 })).value)
-- 保存 Navigation 的执行结果；失败码保留给当前调用流程处理。
local value_result = fresh:sweep_air
{
    from = position(250, 1000, 1750),
    to   = position(2750, 1000, 1750),
    body = { radius_mm = 0, half_height_mm = 0 },
}
value, err = value_result.value, not value_result.ok and value_result or nil
error_code(value, err, "QUERY_BUDGET_EXCEEDED")

context:close()
context:close()
-- 保存 Navigation 的执行结果；失败码保留给当前调用流程处理。
local value_result = context:remove_air_obstacle { handle = 1 }
value, err = value_result.value, not value_result.ok and value_result or nil
error_code(value, err, "CONTEXT_CLOSED")
fresh:close()
collectgarbage("collect")
print("FLYWOW_AIR_BINDING_OK")
