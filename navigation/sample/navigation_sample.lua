-- 通过公开 Lua API 加载地图、规划并提交一次单位移动，然后释放 Context。
local skynet = require "skynet"
--- 在示例 Service 中加载地图、规划路线并验证一次推进，最后释放会话。
---@return nil 示例结果通过日志和进程退出码报告。
local function run_navigation_sample()
    local bmap_path = assert(os.getenv("FLYWOW_NAVIGATION_SAMPLE_MAP"))
    local navigation = require "flywow_navigation"
    local map = assert((navigation.load_map(bmap_path)).value)
    assert(map.map_id == 17)

    assert((navigation.load_navigation_profiles({
        {unit_id = 1, radius_mm = 0, max_step_mm = 1000, max_slope_permille = 1000},
    })).value)
    local context = assert((navigation.new_context(map.map_id)).value)

    local start = {x_mm = 750, y_mm = 0, z_mm = 750}
    local target = {x_mm = 1750, y_mm = 0, z_mm = 1750}
    assert((context:place_unit(1, 7, start)).value)

    -- 保存 find_path 的执行结果；失败码保留给当前调用流程处理。
    local path_result = context:find_path(1, start, target, 7)
    local path, path_error = path_result.value, not path_result.ok and path_result or nil
    assert(path and path_error == nil and (path:count()).value > 1 and (path:status()).value == "reached")

    -- 保存 advance_path 的执行结果；失败码保留给当前调用流程处理。
    local movement_result = context:advance_path({
        unit_id          = 1,     -- 选择启动时登记的导航体型。
        unit_instance_id = 7,     -- 对应刚登记占位的实体。
        distance_mm      = 10000, -- 本次提供足以走完示例路线的毫米预算。
        path             = path,  -- 消费前一步规划的路线游标。
        from_world       = start, -- 推进前已提交的世界位置。
    })
    local movement, movement_error = movement_result.value, not movement_result.ok and movement_result or nil
    assert(movement and movement_error == nil)
    assert(movement.status == "reached" and movement.moved)
    assert(movement.position.x_mm == target.x_mm and movement.position.z_mm == target.z_mm)

    print(string.format("map_id=%d map_version=%d path_points=%d movement=%s",
        map.map_id, map.map_version, (path:count()).value, movement.status))
    assert((context:release_unit(7)).value)
    context:close()
end
skynet.start(function()
    local ok, message = xpcall(run_navigation_sample, debug.traceback)
    if ok then
        print("FLYWOW_NAVIGATION_SAMPLE_OK")
    else
        skynet.error("FLYWOW_NAVIGATION_SAMPLE_FAILED: " .. tostring(message))
    end

    io.stdout:flush()
    io.stderr:flush()
    os.exit(ok and 0 or 1)
end)
