--- 职责：独立演示加载、障碍、寻路、推进、升降及扫掠；不接 Battle 或弹丸效果。
--- 调用：固定 Skynet Lua 执行本文件，四个位置参数为 FlyWow 根、Native 目录、BMAP、airnav。
--- 示例坐标来自共享 17/v2 golden 地图；失败立即终止，不隐式重试或自动重规划。
local root, native_dir, bmap_path, airnav_path = ...
assert(root and native_dir and bmap_path and airnav_path, "需要四个显式路径参数")
package.path = root .. "/navigation/lualib/?.lua;" .. package.path
package.cpath = native_dir .. "/?.so;" .. package.cpath
local navigation = require "flywow_navigation"

--- 将共享地图示例中的三个毫米坐标组成 NAV 请求位置。
---@param x integer 共享地图上的世界 X，单位毫米。
---@param y integer 盒体中心的世界高度，单位毫米。
---@param z integer 共享地图上的世界 Z，单位毫米。
---@return FlyWowNavigationPosition 世界毫米位置，直接传给导航接口。
local function position(x, y, z)
    return { x_mm = x, y_mm = y, z_mm = z }
end

assert((navigation.load_map(bmap_path, airnav_path)).value)

local context = assert((navigation.new_context(17)).value)
assert((context:set_air_obstacle
{
    handle = 1, -- 实体句柄，后续规划时排除自身盒体。
    min    = position(200, 800, 1700), -- 已登记盒体的世界毫米下界。
    max    = position(300, 1200, 1800), -- 已登记盒体的世界毫米上界。
}).value)
local path = assert((context:find_air_path
{
    start          = position(250, 1000, 1750), -- 由初始盒体中心开始规划。
    target         = position(2750, 1000, 1750), -- 建筑另一侧的目标中心。
    flight_y_mm    = 1000, -- 保持在指定世界毫米高度规划。
    body           = { radius_mm = 50, half_height_mm = 200 }, -- 对应已登记盒体的水平半径和垂直半高。
    exclude_handle = 1, -- 忽略正在移动的实体自身。
}).value)

for _ = 1, 100 do
    -- 保存 Navigation 的执行结果；失败码保留给当前调用流程处理。
    local result_result = context:advance_air_path { handle = 1, path = path, distance_mm = 100 }
    local result, err = result_result.value, not result_result.ok and result_result or nil
    assert(result, err and err.code)
    assert(result.status ~= "blocked", "动态阻挡需由调用者决定重规划")
    if result.status == "reached" then
        break
    end
end

--- 已到建筑另一侧，调用者决定上升；move 全段通过才提交。
local raised = assert((context:move_air { handle = 1, target = position(2750, 14000, 1750) }).value)
local sweep = assert((context:sweep_air
{
    from           = raised, -- 从上升后已提交的位置开始扫掠。
    to             = position(250, 14000, 1750), -- 在新高度扫回建筑另一侧。
    body           = { radius_mm = 50, half_height_mm = 200 }, -- 对应已登记盒体的水平半径和垂直半高。
    exclude_handle = 1, -- 忽略正在移动的实体自身。
}).value)
assert(sweep.kind == "clear")
assert((context:remove_air_obstacle { handle = 1 }).value)
context:close()
print("FLYWOW_AIR_EXAMPLE_OK")
