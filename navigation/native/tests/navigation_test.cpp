// 职责：统一验证第二课 Agent/A*/Occupancy/Smoothing/Determinism/Concurrency 风险。
// 边界：Native Test；不启动 Skynet、不读 Unity Scene、不依赖真实 BMAP 文件。
// 输入/输出：内存 synthetic GridMap -> assert 或 ALL_TESTS_OK。
// 生命周期：每个 case 创建独立 map/context；并发 case 共享 const map 但 Context 独立。
// 不负责：不做性能结论，性能由 navigation_benchmark 单独记录条件。
#include "dynamic_occupancy.h"
#include "grid_map.h"
#include "grid_pathfinder.h"
#include "navigation_context.h"
#include "navigation_profile.h"
#include "navigation_profile_registry.h"

#include <cassert>
#include <cstdint>
#include <future>
#include <iostream>
#include <memory>
#include <thread>
#include <vector>

using namespace flywow_navigation;

namespace
{

// 创建全可走 synthetic map；origin 是毫米制世界原点，返回 immutable shared owner。
std::shared_ptr<const GridMap> MakeMap(std::uint32_t width, std::uint32_t height,
                                       std::int32_t origin_x_mm = 0, std::int32_t origin_z_mm = 0)
{
    BMapMetadata meta;
    meta.map_id       = 9001;
    meta.map_version  = 1;
    meta.width        = width;
    meta.height       = height;
    meta.cell_size_mm = 500;
    meta.origin_x_mm  = origin_x_mm;
    meta.origin_z_mm  = origin_z_mm;

    std::vector<NavCell> cells(width * height);
    for (NavCell &cell : cells)
    {
        cell.flags           = kWalkableFlag;
        cell.height_mm       = 0;
        cell.area_type       = 0;
        cell.clearance_cells = 10;
    }
    return std::make_shared<const GridMap>(meta, std::move(cells));
}

// 构造带自定义 Cell 的地图，避免测试通过 const GridMap 后再修改共享资产。
std::shared_ptr<const GridMap> MakeMapFromCells(std::uint32_t width, std::uint32_t height,
                                                std::vector<NavCell> cells,
                                                std::int32_t         origin_x_mm = 0,
                                                std::int32_t         origin_z_mm = 0)
{
    BMapMetadata meta;
    meta.map_id       = 9002;
    meta.map_version  = 1;
    meta.width        = width;
    meta.height       = height;
    meta.cell_size_mm = 500;
    meta.origin_x_mm  = origin_x_mm;
    meta.origin_z_mm  = origin_z_mm;
    return std::make_shared<const GridMap>(meta, std::move(cells));
}

// 把测试 GridPos 转为 z-major 数组下标；调用者保证 x/z 在范围内。
std::size_t Idx(std::uint32_t width, int x, int z)
{
    return static_cast<std::size_t>(z) * width + x;
}

// 返回测试统一的小型地面 Agent；按值返回，不持有地图或共享状态。
NavigationProfile Small()
{
    NavigationProfile p  = makeDefaultNavigationProfile(1);
    p.radius_mm          = 200;
    p.max_step_mm        = 600;
    p.max_slope_permille = 1000;
    return p;
}

void testNavigationProfileRegistry()
{
    auto &registry = NavigationProfileRegistry::instance();

    std::vector<NavigationProfile> profiles;
    profiles.push_back(makeDefaultNavigationProfile(10000));
    profiles.push_back(makeDefaultNavigationProfile(1));
    profiles[0].radius_mm = 700;
    profiles[1].radius_mm = 100;
    const auto loaded     = registry.load(std::move(profiles));
    assert(loaded.ok());

    const auto old_snapshot = registry.snapshot();
    assert(old_snapshot != nullptr && old_snapshot->size() == 2);
    assert((*old_snapshot)[0].unit_id == 1 && (*old_snapshot)[0].radius_mm == 100);
    assert((*old_snapshot)[1].unit_id == 10000 && (*old_snapshot)[1].radius_mm == 700);

    std::vector<NavigationProfile> duplicate_profiles;
    duplicate_profiles.push_back(makeDefaultNavigationProfile(1));
    duplicate_profiles.push_back(makeDefaultNavigationProfile(1));
    const auto duplicate = registry.load(std::move(duplicate_profiles));
    assert(!duplicate.ok() && duplicate.error == NavError::kInvalidAgent);
    assert(registry.snapshot() == old_snapshot);

    std::vector<NavigationProfile> replacement;
    replacement.push_back(makeDefaultNavigationProfile(1));
    replacement[0].radius_mm = 250;
    const auto replaced      = registry.load(std::move(replacement));
    assert(replaced.ok());

    const auto current_snapshot = registry.snapshot();
    assert(current_snapshot != nullptr && current_snapshot != old_snapshot);
    assert(current_snapshot->size() == 1);
    assert((*current_snapshot)[0].unit_id == 1 && (*current_snapshot)[0].radius_mm == 250);
    assert((*old_snapshot)[0].radius_mm == 100); // 本次调用仍持有的快照不受原子替换影响。
}

// 验证已有占位、多 Context、转移 owner 与其它线程中的会话都阻止换表，析构后解除。
void testProfileReplacementWithActiveContexts()
{
    auto &registry        = NavigationProfileRegistry::instance(); // 公开入口使用的进程 Registry。
    auto  original        = makeDefaultNavigationProfile(1);       // 旧 footprint 的规则。
    original.radius_mm    = 100;
    auto replacement      = original; // 需要等待全部会话释放才能发布的新半径。
    replacement.radius_mm = 600;
    assert(registry.load({original}).ok());
    const auto snapshot = registry.snapshot(); // 拒绝发布时必须保留同一表。
    const auto map      = MakeMap(8, 8);       // 会话只共享不可变地图。
    {
        NavigationContext first(map);
        assert(first.occupancy().move({1}, original, {3, 3}).ok());
        {
            NavigationContext second(map);              // 空占位会话同样占用门禁。
            NavigationContext moved(std::move(second)); // 转移后仍只登记一个 owner。
            assert(registry.load({replacement}).error == NavError::kProfilesInUse);
            assert(registry.snapshot() == snapshot);
            assert(first.occupancy().firstOccupantAt({3, 3}).value == 1);
        }
        assert(registry.load({replacement}).error == NavError::kProfilesInUse);
    }
    assert(registry.load({replacement}).ok());
    assert((*registry.snapshot())[0].radius_mm == 600);

    // 工作线程完成构造后通知主线程；拒绝断言完成后才释放，避免依赖 sleep 猜测时序。
    std::promise<void> ready;   // 通知主线程：其它线程的 Context 已登记。
    std::promise<void> release; // 通知工作线程：主线程已完成发布拒绝检查。
    auto               ready_signal   = ready.get_future();
    auto               release_signal = release.get_future();
    std::thread        owner(
        [&]
        {
            NavigationContext context(map);
            ready.set_value();
            release_signal.wait();
        });
    ready_signal.wait();
    assert(registry.load({original}).error == NavError::kProfilesInUse);
    release.set_value();
    owner.join();
    assert(registry.load({original}).ok());
}

// C++ 调用者可直接构造 Profile；所有公开寻路入口仍须拒绝破坏启发式前提的低成本。
void testInvalidNativeProfiles()
{
    NavigationContext context(MakeMap(4, 4));
    auto              invalid = Small(); // 允许通行的 Area 不能比 A* 启发式使用的基础成本更便宜。
    invalid.area_cost_permille[0]        = 999;
    const auto            target_profile = Small(); // 目标本身合法，用于隔离移动者输入错误。
    const NavigationAgent mover{{1}, &invalid};
    const WorldPosition   start{750, 0, 750};
    const WorldPosition   goal{1250, 0, 1250};
    assert(GridPathfinder::findPathStatic(context, invalid, start, goal).error ==
           NavError::kInvalidAgent);
    assert(GridPathfinder::findPath(context, mover, start, goal, {}).error ==
           NavError::kInvalidAgent);
    assert(GridPathfinder::findPathToRange(context, mover, start, goal, 500, {}).error ==
           NavError::kInvalidAgent);
    assert(GridPathfinder::findPathToUnitRange(context, mover, start, target_profile, goal, {})
               .error == NavError::kInvalidAgent);
}

// 默认测试业务规则：目标 footprint 内只能出现移动者自己。
// query 中的指针由本次同步导航调用拥有；回调不保存、不分配、不 yield。
bool ExclusiveDynamicRule(void *, const DynamicNavigationQuery &query)
{
    if (query.agent == nullptr || query.agent->profile == nullptr || query.occupancy == nullptr)
    {
        return false;
    }
    return query.occupancy->forEachFootprintCell(*query.agent->profile, query.target,
                                                 [&](const GridPos &grid)
                                                 {
                                                     bool allowed = true;
                                                     query.occupancy->forEachOccupant(
                                                         grid,
                                                         [&](NavigationAgentHandle other)
                                                         {
                                                             if (other != query.agent->handle)
                                                             {
                                                                 allowed = false;
                                                                 return false;
                                                             }
                                                             return true;
                                                         });
                                                     return allowed;
                                                 });
}

// 构造无所有权的同步查询策略；策略只引用上面的纯函数回调。
DynamicNavigationPolicy ExclusivePolicy()
{
    return DynamicNavigationPolicy{nullptr, &ExclusiveDynamicRule};
}

// 业务允许多实体共存；地图级/Cell 级“禁止穿人”仍由底层先行检查。
bool SharedDynamicRule(void *, const DynamicNavigationQuery &query)
{
    return query.agent != nullptr && query.agent->profile != nullptr &&
           query.occupancy != nullptr &&
           query.occupancy->forEachFootprintCell(*query.agent->profile, query.target,
                                                 [](const GridPos &) { return true; });
}

// 返回无状态的“业务允许共存”策略；回调不拥有 query 中的指针。
DynamicNavigationPolicy SharedPolicy()
{
    return DynamicNavigationPolicy{nullptr, &SharedDynamicRule};
}

// 构造 Y=0 的毫米制测试世界位置；正式地表 Y 由 GridMap 输出。
WorldPosition P(int x_mm, int z_mm)
{
    return WorldPosition{x_mm, 0, z_mm};
}

// 断言两个 Path 的所有逻辑字段完全一致；失败终止当前 Test 进程。
void AssertSamePath(const Path &a, const Path &b)
{
    assert(a.count() == b.count());
    assert(a.lengthMm() == b.lengthMm());
    for (std::size_t i = 0; i < a.count(); ++i)
    {
        const auto &pa = a.worldPoint(i);
        const auto &pb = b.worldPoint(i);
        assert(pa.x_mm == pb.x_mm);
        assert(pa.y_mm == pb.y_mm);
        assert(pa.z_mm == pb.z_mm);
    }
}

// 锁定越界、不可走起点和不可走终点的稳定错误码。
void testBoundsAndBlockedEndpoints()
{
    auto                    map = MakeMap(5, 5);
    NavigationContext       ctx(map);
    const NavigationProfile p = Small();

    auto r = GridPathfinder::findPathStatic(ctx, p, P(-1, 250), P(2250, 2250));
    assert(!r.ok() && r.error == NavError::kOutOfBounds);

    r = GridPathfinder::findPathStatic(ctx, p, P(250, 250), P(2500, 250));
    assert(!r.ok() && r.error == NavError::kOutOfBounds);

    std::vector<NavCell> cells(25);
    for (auto &c : cells)
    {
        c.flags           = kWalkableFlag;
        c.clearance_cells = 10;
    }
    cells[Idx(5, 0, 0)].flags = 0;
    cells[Idx(5, 4, 4)].flags = 0;
    auto              blocked = MakeMapFromCells(5, 5, std::move(cells));
    NavigationContext blocked_ctx(blocked);

    r = GridPathfinder::findPathStatic(blocked_ctx, p, P(250, 250), P(1750, 1750));
    assert(!r.ok() && r.error == NavError::kStartNotNavigable);
    r = GridPathfinder::findPathStatic(blocked_ctx, p, P(750, 250), P(2250, 2250));
    assert(!r.ok() && r.error == NavError::kEndNotNavigable);
}

// 锁定直线成功、绕墙成功以及最终 Segment 复验。
void testStraightAndAroundWall()
{
    auto                    map = MakeMap(7, 5);
    NavigationContext       ctx(map);
    const NavigationProfile p = Small();
    auto straight             = GridPathfinder::findPathStatic(ctx, p, P(250, 1250), P(3250, 1250));
    assert(straight.ok());
    assert(straight.value.count() == 2); // 开阔直线的中间 Grid 点已被平滑掉。

    std::vector<NavCell> cells(35);
    for (auto &c : cells)
    {
        c.flags           = kWalkableFlag;
        c.clearance_cells = 10;
    }
    for (int z = 0; z < 4; ++z)
    {
        cells[Idx(7, 3, z)].flags = 0; // 墙在 z=4 留一个口。
    }
    auto              wall = MakeMapFromCells(7, 5, std::move(cells));
    NavigationContext wall_ctx(wall);
    auto around = GridPathfinder::findPathStatic(wall_ctx, p, P(250, 250), P(3250, 250));
    assert(around.ok());
    assert(around.value.count() >= 3);
    assert(GridPathfinder::validatePathStatic(wall_ctx, p, around.value).ok());
}

// A/B 位于同一 Cell 时不需要搜索多个 Node，但正式 Path 仍必须到达精确 B。
void testSameCellExactEndpoints()
{
    auto              map = MakeMap(2, 2);
    NavigationContext ctx(map);
    const auto result = GridPathfinder::findPathStatic(ctx, Small(), P(100, 100), P(400, 400));
    assert(result.ok() && result.value.count() == 2);
    assert(result.value.worldPoint(0).x_mm == 100);
    assert(result.value.worldPoint(0).z_mm == 100);
    assert(result.value.worldPoint(1).x_mm == 400);
    assert(result.value.worldPoint(1).z_mm == 400);
}

// 障碍迫使 A* 采用一条可被格心直线等成本替代的路线；实际端点偏移时直线会切入阻挡格。
std::shared_ptr<const GridMap> MakeOffCenterEndpointMap()
{
    std::vector<NavCell> cells(5 * 2);
    for (auto &cell : cells)
    {
        cell.flags           = kWalkableFlag;
        cell.clearance_cells = 10;
    }
    cells[Idx(5, 1, 1)].flags = 0;
    cells[Idx(5, 3, 0)].flags = 0;
    cells[Idx(5, 4, 0)].flags = 0;
    return MakeMapFromCells(5, 2, std::move(cells));
}

// 起点靠近格边时，实际直线会偏离已验证的格心路线；锚点后仍可走完静态路径。
void testOffCenterStartAdvancesOnStaticPath()
{
    const auto                    map = MakeOffCenterEndpointMap();
    NavigationContext             context(map);
    const NavigationProfile       profile = Small();
    const DynamicNavigationPolicy policy{};
    const WorldPosition           start = P(250, 499);
    const WorldPosition           goal  = P(2250, 750);
    const auto path = GridPathfinder::findPathStatic(context, profile, start, goal);
    assert(path.ok() && path.value.count() == 3);
    assert(path.value.worldPoint(0).z_mm == start.z_mm);
    assert(path.value.worldPoint(1).x_mm == 250 && path.value.worldPoint(1).z_mm == 250);
    assert(GridPathfinder::validatePathStatic(context, profile, path.value).ok());

    const NavigationAgent agent{NavigationAgentHandle{501}, &profile};
    assert(GridPathfinder::moveUnit(context, agent, start, start, policy).ok());
    PathFollowCursor cursor;
    const auto       advanced =
        GridPathfinder::advancePath(context, agent, path.value, cursor, start, 5000, policy);
    assert(advanced.ok() && advanced.value.status == PathAdvanceStatus::kReached);
    assert(advanced.value.position.x_mm == goal.x_mm && advanced.value.position.z_mm == goal.z_mm);
}

// 终点靠近格边时，实际直线会切入已阻挡格；终点格心锚定后仍可走完静态路径。
void testOffCenterGoalAdvancesOnStaticPath()
{
    const auto                    map = MakeOffCenterEndpointMap();
    NavigationContext             context(map);
    const NavigationProfile       profile = Small();
    const DynamicNavigationPolicy policy{};
    const WorldPosition           start = P(250, 250);
    const WorldPosition           goal  = P(2250, 501);
    const auto path = GridPathfinder::findPathStatic(context, profile, start, goal);
    assert(path.ok() && path.value.count() == 3);
    const auto &goal_anchor = path.value.worldPoint(path.value.count() - 2);
    assert(goal_anchor.x_mm == 2250 && goal_anchor.z_mm == 750);
    assert(path.value.worldPoint(path.value.count() - 1).x_mm == goal.x_mm);
    assert(path.value.worldPoint(path.value.count() - 1).z_mm == goal.z_mm);
    assert(GridPathfinder::validatePathStatic(context, profile, path.value).ok());

    const NavigationAgent agent{NavigationAgentHandle{502}, &profile};
    assert(GridPathfinder::moveUnit(context, agent, start, start, policy).ok());
    PathFollowCursor cursor;
    const auto       advanced =
        GridPathfinder::advancePath(context, agent, path.value, cursor, start, 5000, policy);
    assert(advanced.ok() && advanced.value.status == PathAdvanceStatus::kReached);
    assert(advanced.value.position.x_mm == goal.x_mm && advanced.value.position.z_mm == goal.z_mm);
}

// 锁定无路可达与 8-way 禁止切角规则。
void testNoPathAndCornerCutting()
{
    std::vector<NavCell> cells(9);
    for (auto &c : cells)
    {
        c.flags           = kWalkableFlag;
        c.clearance_cells = 10;
    }
    // Start=(0,0)，Goal=(1,1)，两个正交侧格都阻挡；若允许切角会错误成功。
    cells[Idx(3, 1, 0)].flags = 0;
    cells[Idx(3, 0, 1)].flags = 0;
    auto              map     = MakeMapFromCells(3, 3, std::move(cells));
    NavigationContext ctx(map);
    auto              r = GridPathfinder::findPathStatic(ctx, Small(), P(250, 250), P(750, 750));
    assert(!r.ok() && r.error == NavError::kNoPath);
}

// 锁定 Agent clearance 差异和整数坡度拒绝。
void testClearanceAndSlope()
{
    std::vector<NavCell> cells(15);
    for (auto &c : cells)
    {
        c.flags           = kWalkableFlag;
        c.clearance_cells = 3;
    }
    // 中间列只给 clearance=1；Small 可走，Large 要 2 格，因此 Large 必须失败/绕开。
    for (int z = 0; z < 3; ++z)
    {
        cells[Idx(5, 2, z)].clearance_cells = 1;
    }
    auto              map = MakeMapFromCells(5, 3, cells);
    NavigationContext ctx_small(map);
    auto              small = Small();
    assert(GridPathfinder::findPathStatic(ctx_small, small, P(250, 750), P(2250, 750)).ok());

    auto large      = Small();
    large.unit_id   = 2;
    large.radius_mm = 700; // required_clearance_cells = 2。
    NavigationContext ctx_large(map);
    auto large_path = GridPathfinder::findPathStatic(ctx_large, large, P(250, 750), P(2250, 750));
    assert(!large_path.ok() && large_path.error == NavError::kNoPath);

    // 单独锁定 slope：1 个 500mm Cell 跨 1000mm 高差，max_step 放行但 slope 拒绝。
    cells.assign(3, NavCell{});
    for (auto &c : cells)
    {
        c.flags           = kWalkableFlag;
        c.clearance_cells = 10;
    }
    cells[1].height_mm             = 1000;
    auto slope_map                 = MakeMapFromCells(3, 1, std::move(cells));
    auto slope_agent               = Small();
    slope_agent.max_step_mm        = 1500;
    slope_agent.max_slope_permille = 500;
    NavigationContext slope_ctx(slope_map);
    auto slope = GridPathfinder::findPathStatic(slope_ctx, slope_agent, P(250, 250), P(1250, 250));
    assert(!slope.ok() && slope.error == NavError::kNoPath);
}

// 锁定 Area Cost 会改变最优路径，且 smoothing 不会切回高成本区域。
void testAreaCostChangesRoute()
{
    const int            w = 7;
    const int            h = 3;
    std::vector<NavCell> cells(w * h);
    for (auto &c : cells)
    {
        c.flags           = kWalkableFlag;
        c.clearance_cells = 10;
        c.area_type       = 0;
    }
    // 中间直线标为 Mud(area=1)，上下两行保持 Normal。
    for (int x = 1; x < 6; ++x)
    {
        cells[Idx(w, x, 1)].area_type = 1;
    }
    auto map                = MakeMapFromCells(w, h, std::move(cells));
    auto p                  = Small();
    p.area_cost_permille[1] = 5000;
    NavigationContext ctx(map);
    auto              r = GridPathfinder::findPathStatic(ctx, p, P(250, 750), P(3250, 750));
    assert(r.ok());
    assert(r.value.count() >= 3); // 高成本直线不能被平滑成单条捷径。

    bool left_middle_row = false;
    for (std::size_t i = 0; i < r.value.count(); ++i)
    {
        if (r.value.worldPoint(i).z_mm != 750)
        {
            left_middle_row = true;
        }
    }
    assert(left_middle_row);

    assert(GridPathfinder::validatePathStatic(ctx, p, r.value).ok());
}

// 锁定平滑只删合法拐点：动态绕行保留，穿过占位格的长 Segment 必须拒绝。
void testSmoothedPathSegments()
{
    auto                    map = MakeMap(5, 3);
    NavigationContext       ctx(map);
    const NavigationProfile profile = Small();
    const NavigationAgent   self{NavigationAgentHandle{10}, &profile};
    const NavigationAgent   blocker{NavigationAgentHandle{20}, &profile};
    assert(ctx.occupancy().move(self.handle, profile, GridPos{0, 1}).ok());
    assert(ctx.occupancy().move(blocker.handle, profile, GridPos{2, 1}).ok());

    // 同一静态地图的直线可压成两个点；动态 blocker 只属于当前 Battle Context。
    const auto static_path =
        GridPathfinder::findPathStatic(ctx, profile, P(250, 750), P(2250, 750));
    assert(static_path.ok() && static_path.value.count() == 2);
    assert(GridPathfinder::validatePathStatic(ctx, profile, static_path.value).ok());

    const auto detour =
        GridPathfinder::findPath(ctx, self, P(250, 750), P(2250, 750), ExclusivePolicy());
    assert(detour.ok() && detour.value.count() >= 3);
    assert(GridPathfinder::validatePath(ctx, self, detour.value, ExclusivePolicy()).ok());

    // 手工构造“直接穿过 blocker”的长线段；构造 Path 本身不代表通过动态复验。
    const Path invalid(std::vector<WorldPosition>{P(250, 750), P(2250, 750)}, 2000);
    assert(!GridPathfinder::validatePath(ctx, self, invalid, ExclusivePolicy()).ok());
}

// 运行时动态规则只属于设置它的 Battle Context；同地图的其他 Battle 不受影响。
void testBattleLocalDynamicEntryRules()
{
    auto                    map = MakeMap(3, 1);
    NavigationContext       first(map);
    NavigationContext       second(map);
    const NavigationProfile profile = Small();
    const NavigationAgent   mover{NavigationAgentHandle{100}, &profile};
    const NavigationAgent   blocker{NavigationAgentHandle{200}, &profile};

    assert(first.occupancy().move(blocker.handle, profile, GridPos{1, 0}).ok());
    assert(second.occupancy().move(blocker.handle, profile, GridPos{1, 0}).ok());
    assert(first.allowsDynamicEntry(GridPos{1, 0}));
    assert(second.allowsDynamicEntry(GridPos{1, 0}));
    assert(first.setCellDynamicEntryRule(GridPos{1, 0}, CellDynamicEntryRule::kBlock).ok());
    assert(!first.allowsDynamicEntry(GridPos{1, 0}));
    assert(second.allowsDynamicEntry(GridPos{1, 0}));

    const auto allowed =
        GridPathfinder::findPath(first, mover, P(250, 250), P(1250, 250), SharedPolicy());
    const auto blocked =
        GridPathfinder::findPath(second, mover, P(250, 250), P(1250, 250), SharedPolicy());
    assert(!allowed.ok());
    assert(blocked.ok());

    assert(first.setCellDynamicEntryRule(GridPos{1, 0}, CellDynamicEntryRule::kAllow).ok());
    assert(first.allowsDynamicEntry(GridPos{1, 0}));
    assert(first.setCellDynamicEntryRule(GridPos{1, 0}, CellDynamicEntryRule::kDefault).ok());
    assert(first.allowsDynamicEntry(GridPos{1, 0}));
    assert(!first.setCellDynamicEntryRule(GridPos{3, 0}, CellDynamicEntryRule::kAllow).ok());
    assert(
        !first.setCellDynamicEntryRule(GridPos{1, 0}, static_cast<CellDynamicEntryRule>(3)).ok());
}

// 锁定统一 move、多个实体事实和冲突时保留旧位置。
void testDynamicOccupancyAndAtomicMove()
{
    auto                  map = MakeMap(7, 3);
    NavigationContext     ctx(map);
    auto                  p = Small();
    const NavigationAgent a{NavigationAgentHandle{100}, &p};
    const NavigationAgent c{NavigationAgentHandle{200}, &p};

    assert(ctx.occupancy().move(a.handle, p, GridPos{2, 1}).ok());
    assert(ctx.occupancy().move(c.handle, p, GridPos{4, 1}).ok());
    assert(ctx.occupancy().isBlocked(GridPos{2, 1}, NavigationAgentHandle{}));
    assert(!ctx.occupancy().isBlocked(GridPos{2, 1}, a.handle)); // 只忽略移动者自己。

    // a 先移入空格，再尝试移入 c 的格子。第二次失败后，a 必须仍在旧位置。
    const auto first_move =
        GridPathfinder::moveUnit(ctx, a, P(1250, 750), P(1750, 750), ExclusivePolicy());
    assert(first_move.ok());
    const auto conflict =
        GridPathfinder::moveUnit(ctx, a, P(1750, 750), P(2250, 750), ExclusivePolicy());
    assert(!conflict.ok());
    assert(ctx.occupancy().firstOccupantAt(GridPos{3, 1}) == a.handle);
    assert(ctx.occupancy().firstOccupantAt(GridPos{4, 1}) == c.handle);
}

// 业务允许共存时提交两个真实 owner；较大半径仍须检查整个目标 footprint。
void testSharedCellAndRadiusFootprint()
{
    auto                    map = MakeMap(5, 5);
    NavigationContext       ctx(map);
    const NavigationProfile small = Small();
    const NavigationAgent   first{NavigationAgentHandle{100}, &small};
    const NavigationAgent   second{NavigationAgentHandle{200}, &small};
    assert(ctx.occupancy().move(first.handle, small, GridPos{2, 2}).ok());
    assert(ctx.occupancy().move(second.handle, small, GridPos{3, 2}).ok());
    const auto moved =
        GridPathfinder::moveUnit(ctx, second, P(1750, 1250), P(1250, 1250), SharedPolicy());
    assert(moved.ok());
    std::uint32_t count = 0;
    assert(ctx.occupancy().forEachOccupant(GridPos{2, 2},
                                           [&](NavigationAgentHandle)
                                           {
                                               ++count;
                                               return true;
                                           }));
    assert(count == 2);

    // 同格重登记仍把移动者排到最后，另一个实体的占位不受影响。
    assert(ctx.occupancy().move(first.handle, small, GridPos{2, 2}).ok());
    assert(ctx.occupancy().firstOccupantAt(GridPos{2, 2}) == second.handle);
    NavigationProfile large = Small();
    large.unit_id           = 2;
    large.radius_mm         = 500;
    assert(ctx.occupancy().isFootprintBlocked(large, GridPos{3, 2}, second.handle));
    assert(!ctx.occupancy().forEachFootprintCell(large, GridPos{4, 4},
                                                 [](const GridPos &) { return true; }));

    // 默认允许重叠也不能允许身体越界，或跳过业务层对同格实体的拒绝。
    const NavigationAgent wide{first.handle, &large};
    const auto outside_goal = GridPathfinder::findPath(
        ctx, wide, P(1250, 1250), P(2250, 1250), DynamicNavigationPolicy{});
    assert(!outside_goal.ok() && outside_goal.error == NavError::kEndNotNavigable);
    const auto denied = GridPathfinder::findPath(
        ctx, wide, P(1250, 1250), P(1750, 1250), ExclusivePolicy());
    assert(!denied.ok() && denied.error == NavError::kStartNotNavigable);

    // 同一中心扩大半径后，越界移动必须保留旧范围。释放时删掉空格但保留共占者。
    assert(ctx.occupancy().move(first.handle, large, GridPos{2, 2}).ok());
    const auto outside = ctx.occupancy().move(first.handle, large, GridPos{4, 4});
    assert(!outside.ok() && outside.error == NavError::kOutOfBounds);
    assert(ctx.occupancy().firstOccupantAt(GridPos{3, 2}) == first.handle);
    assert(ctx.occupancy().release(first.handle).ok());
    assert(ctx.occupancy().firstOccupantAt(GridPos{2, 2}) == second.handle);
    assert(!ctx.occupancy().firstOccupantAt(GridPos{3, 2}).valid());
    assert(ctx.occupancy().release(second.handle).ok());
    assert(!ctx.occupancy().isBlocked(GridPos{2, 2}, {}));
}

// 缓存 Path 生成后，两个对角侧格可能被其他单位占据；提交移动时仍必须拒绝切角。
void testMoveRevalidatesDynamicCorner()
{
    auto                  map = MakeMap(3, 3);
    NavigationContext     ctx(map);
    auto                  p = Small();
    const NavigationAgent self{NavigationAgentHandle{10}, &p};
    const NavigationAgent side_x{NavigationAgentHandle{20}, &p};
    const NavigationAgent side_z{NavigationAgentHandle{30}, &p};
    assert(ctx.occupancy().move(self.handle, p, GridPos{0, 0}).ok());
    assert(ctx.occupancy().move(side_x.handle, p, GridPos{1, 0}).ok());
    assert(ctx.occupancy().move(side_z.handle, p, GridPos{0, 1}).ok());

    const auto moved =
        GridPathfinder::moveUnit(ctx, self, P(250, 250), P(750, 750), ExclusivePolicy());
    assert(!moved.ok());
    assert(ctx.occupancy().firstOccupantAt(GridPos{0, 0}) == self.handle);
    assert(!ctx.occupancy().firstOccupantAt(GridPos{1, 1}).valid());
}

// 目标中心被占用时，范围查询必须停在指定距离内的其他合法 Cell。
void testFindPathToOccupiedTargetRange()
{
    auto                  map = MakeMap(7, 3);
    NavigationContext     ctx(map);
    auto                  p = Small();
    const NavigationAgent self{NavigationAgentHandle{10}, &p};
    const NavigationAgent target{NavigationAgentHandle{20}, &p};
    assert(ctx.occupancy().move(self.handle, p, GridPos{0, 1}).ok());
    assert(ctx.occupancy().move(target.handle, p, GridPos{5, 1}).ok());

    const auto result = GridPathfinder::findPathToRange(ctx, self, P(250, 750), P(2750, 750), 750,
                                                        ExclusivePolicy());
    assert(result.ok());
    assert(GridPathfinder::validatePath(ctx, self, result.value, ExclusivePolicy()).ok());

    const WorldPosition &endpoint      = result.value.worldPoint(result.value.count() - 1);
    const auto           endpoint_grid = map->worldToGrid(endpoint);
    assert(endpoint_grid.ok());
    assert(!(endpoint_grid.value.x == 5 && endpoint_grid.value.z == 1));
    const std::int64_t dx = static_cast<std::int64_t>(endpoint.x_mm) - 2750;
    const std::int64_t dz = static_cast<std::int64_t>(endpoint.z_mm) - 750;
    assert(dx * dx + dz * dz <= 750LL * 750LL);
    const auto no_room =
        GridPathfinder::findPathToRange(ctx, self, P(250, 750), P(2750, 750), 0, ExclusivePolicy());
    assert(!no_room.ok());
}

// 范围 goal 的 Cell Center 合格时，真实起点仍可能位于同 Cell 的查询范围外。
// 这种情况下必须返回可移动的 Center 终点；真实起点已在范围内则保持单点 Path。
void testRangeGoalUsesActualStartPosition()
{
    auto                  map = MakeMap(3, 1);
    NavigationContext     ctx(map);
    auto                  profile = Small();
    const NavigationAgent self{NavigationAgentHandle{10}, &profile};
    assert(ctx.occupancy().move(self.handle, profile, GridPos{0, 0}).ok());

    const auto outside = GridPathfinder::findPathToRange(ctx, self, P(100, 250), P(400, 250), 200,
                                                         ExclusivePolicy());
    assert(outside.ok());
    assert(outside.value.count() == 2);
    assert(outside.value.worldPoint(0).x_mm == 100);
    assert(outside.value.worldPoint(1).x_mm == 250);
    assert(GridPathfinder::validatePath(ctx, self, outside.value, ExclusivePolicy()).ok());

    const auto inside = GridPathfinder::findPathToRange(ctx, self, P(300, 250), P(400, 250), 200,
                                                        ExclusivePolicy());
    assert(inside.ok());
    assert(inside.value.count() == 1);
    assert(inside.value.worldPoint(0).x_mm == 300);
}
// 180 格开阔直线能在较小预算内到达，范围 A* 不应向所有方向等距扩张。
void testLongRangeSearch()
{
    auto map = MakeMap(512, 512);
    auto context = NavigationContext::create(map, {}, GroundLimits{4096, 8192});
    assert(context.ok());
    auto &ctx = *context.value;
    const auto profile = Small();
    const NavigationAgent mover{{42}, &profile};
    const auto start = P(128250, 128250);
    const auto target = P(218250, 128250);
    const auto path = GridPathfinder::findPathToRange(ctx, mover, start, target, 500, {});
    assert(path.ok() && path.value.lengthMm() == 89500);
    const auto again = GridPathfinder::findPathToRange(ctx, mover, start, target, 500, {});
    assert(again.ok());
    AssertSamePath(path.value, again.value);
    const auto approach = GridPathfinder::findPathToUnitRange(ctx, mover, start, profile, target, {});
    // 双方半径之和 400mm，外圈 1108mm。沿直线最早能停在距离目标 1000mm 处。
    assert(approach.ok() && approach.value.lengthMm() == 89000);
}

// 方框角落在圆外。合法终点有多个时，选择累计成本最低的格，允许绕开昂贵地面。
void testRangeCostAndBoundary()
{
    std::vector<NavCell> cells(25, NavCell{0, 1, 0, 10});
    cells[Idx(5, 3, 2)].area_type = 1;
    NavigationContext ctx(MakeMapFromCells(5, 5, std::move(cells)));
    auto profile = Small();
    profile.area_cost_permille[1] = 5000;
    const NavigationAgent mover{{1}, &profile};
    const auto path = GridPathfinder::findPathToRange(ctx, mover, P(250, 1250), P(2250, 1250),
                                                      500, {});
    assert(path.ok());
    const auto end = path.value.worldPoint(path.value.count() - 1);
    // 直行三步费用 7000；向上下任一侧走三直一斜只需 4414。
    assert(end.x_mm == 2250 && (end.z_mm == 750 || end.z_mm == 1750));
    const auto offset = GridPathfinder::findPathToRange(ctx, mover, P(250, 250), P(2000, 250),
                                                        250, {});
    assert(offset.ok() && offset.value.lengthMm() == 1500);
    const auto huge = GridPathfinder::findPathToRange(ctx, mover, P(250, 250), P(2250, 2250),
                                                      UINT32_MAX, {});
    assert(huge.ok() && huge.value.count() == 1);
}

// 锁定负世界坐标使用 floor 归格，负数不等于越界。
void testNegativeWorldCoordinates()
{
    auto              map = MakeMap(4, 4, -1000, -1000);
    NavigationContext ctx(map);
    auto              r = GridPathfinder::findPathStatic(ctx, Small(), P(-750, -750), P(750, 750));
    assert(r.ok());
    assert(r.value.worldPoint(0).x_mm == -750);
    assert(r.value.worldPoint(0).z_mm == -750);
}

// 在同一 Context 重复查询，锁定 generation 复用与稳定 tie-break。
void testDeterministicRepeatedQuery()
{
    auto              map = MakeMap(20, 20);
    NavigationContext ctx(map);
    auto first = GridPathfinder::findPathStatic(ctx, Small(), P(250, 250), P(9250, 9250));
    assert(first.ok());
    for (int i = 0; i < 100; ++i)
    {
        auto next = GridPathfinder::findPathStatic(ctx, Small(), P(250, 250), P(9250, 9250));
        assert(next.ok());
        AssertSamePath(first.value, next.value);
    }
}

// 多线程只共享 immutable map，各线程 Context 独占；结果必须与 baseline 一致。
void testIndependentContextsConcurrent()
{
    auto                    map   = MakeMap(64, 64);
    const NavigationProfile p     = Small();
    const WorldPosition     start = P(250, 250);
    const WorldPosition     end   = P(31750, 31750);

    NavigationContext baseline_ctx(map);
    auto              baseline = GridPathfinder::findPathStatic(baseline_ctx, p, start, end);
    assert(baseline.ok());

    const int                thread_count = 8;
    const int                iterations   = 500;
    std::vector<std::thread> threads;
    // 不使用 vector<bool>：它按 bit 打包，不同线程写“不同元素”仍可能落在同一机器字。
    std::vector<int>         ok(thread_count, 1);
    for (int t = 0; t < thread_count; ++t)
    {
        threads.emplace_back(
            [&, t]()
            {
                // 关键：每个线程/模拟 owner 都有独立 Context；只共享 const GridMap。
                NavigationContext local(map);
                for (int i = 0; i < iterations; ++i)
                {
                    auto r = GridPathfinder::findPathStatic(local, p, start, end);
                    if (!r.ok())
                    {
                        ok[t] = 0;
                        return;
                    }
                    if (r.value.count() != baseline.value.count() ||
                        r.value.lengthMm() != baseline.value.lengthMm())
                    {
                        ok[t] = 0;
                        return;
                    }
                    for (std::size_t point = 0; point < r.value.count(); ++point)
                    {
                        const auto &a = baseline.value.worldPoint(point);
                        const auto &b = r.value.worldPoint(point);
                        if (a.x_mm != b.x_mm || a.y_mm != b.y_mm || a.z_mm != b.z_mm)
                        {
                            ok[t] = 0;
                            return;
                        }
                    }
                }
            });
    }
    for (auto &thread : threads)
        thread.join();
    for (int value : ok)
        assert(value == 1);
}

} // namespace

// 运行全部第二课 Native correctness/stress case；任一 assert 失败返回非零。
// 单位边缘、零射程离散容差和不可达时的部分路径共用同一个搜索器。
void testUnitRangeAndPartial()
{
    auto              map = MakeMap(9, 5);
    NavigationContext ctx(map);
    auto              mover_profile  = Small();
    auto              target_profile = Small();
    mover_profile.radius_mm          = 100;
    target_profile.radius_mm         = 800;
    const NavigationAgent mover{NavigationAgentHandle{101}, &mover_profile};
    const auto            start  = P(250, 1250);
    const auto            target = P(3250, 1250);
    assert(ctx.occupancy().move(mover.handle, mover_profile, GridPos{0, 2}).ok());
    assert(ctx.occupancy().move(NavigationAgentHandle{102}, target_profile, GridPos{6, 2}).ok());
    for (auto policy : {DynamicNavigationPolicy{}, ExclusivePolicy()})
    {
        auto edge =
            GridPathfinder::findPathToUnitRange(ctx, mover, start, target_profile, target, policy);
        assert(edge.ok());
        const auto end = edge.value.worldPoint(edge.value.count() - 1);
        const auto dx  = static_cast<std::int64_t>(end.x_mm) - target.x_mm;
        const auto dz  = static_cast<std::int64_t>(end.z_mm) - target.z_mm;
        assert(dx * dx + dz * dz >= 900LL * 900LL);
        assert(dx * dx + dz * dz <= 1608LL * 1608LL);
        assert(GridPathfinder::validatePath(ctx, mover, edge.value, policy).ok());
        auto zero =
            GridPathfinder::findPathToUnitRange(ctx, mover, start, target_profile, target, policy);
        assert(zero.ok());
        assert(std::string(zero.value.status()) == "reached");
    }
    // 一堵不能绕过的动态墙；默认不给失败目标返回伪成功。
    NavigationContext     wall(map);
    auto                  small = Small();
    const NavigationAgent walker{NavigationAgentHandle{201}, &small};
    for (int z = 0; z < 5; ++z)
    {
        assert(wall.occupancy()
                   .move(NavigationAgentHandle{static_cast<std::uint32_t>(300 + z)}, small,
                         GridPos{3, z})
                   .ok());
    }
    auto full = GridPathfinder::findPathToRange(wall, walker, start, target, 0, ExclusivePolicy());
    assert(!full.ok() && full.error == NavError::kNoPath);
    auto partial =
        GridPathfinder::findPathToRange(wall, walker, start, target, 0, ExclusivePolicy(), true);
    assert(partial.ok() && std::string(partial.value.status()) == "partial");
    const auto end = partial.value.worldPoint(partial.value.count() - 1);
    assert(end.x_mm == 1250 && end.z_mm == 1250);
    assert(GridPathfinder::validatePath(wall, walker, partial.value, ExclusivePolicy()).ok());
    auto stalled =
        GridPathfinder::findPathToRange(wall, walker, end, target, 0, ExclusivePolicy(), true);
    assert(!stalled.ok() && stalled.error == NavError::kNoPath);
    const auto blocked_target = P(1750, 1250);
    assert(!GridPathfinder::findPath(wall, walker, start, blocked_target, ExclusivePolicy()).ok());
    assert(GridPathfinder::findPath(wall, walker, start, blocked_target, ExclusivePolicy(), true)
               .ok());
    assert(!GridPathfinder::findPathToRange(wall, walker, P(-1, 250), target, 0, ExclusivePolicy(),
                                            true)
                .ok());
}

// 四格直廊必须依次弹出四格。正反向重复查询覆盖同桶冲突、前驱回溯和旧代索引隔离。
void testGroundSearchLimits()
{
    const auto map = MakeMap(4, 1);
    const auto profile = Small();
    const NavigationAgent mover{NavigationAgentHandle{1}, &profile};
    const auto start = P(250, 250);
    const auto goal = P(1750, 250);
    auto exact = NavigationContext::create(map, {}, GroundLimits{4, 4});
    assert(exact.ok() && exact.value->groundScratchBytes() == 0);
    const auto forward = GridPathfinder::findPathStatic(*exact.value, profile, start, goal);
    assert(forward.ok() && forward.value.lengthMm() == 1500 && exact.value->visitedNodes() == 4);
    const auto bytes = exact.value->groundScratchBytes();
    assert(bytes > 0);
    const auto reverse = GridPathfinder::findPathStatic(*exact.value, profile, goal, start);
    assert(reverse.ok() && reverse.value.lengthMm() == 1500);
    assert(reverse.value.worldPoint(0).x_mm == goal.x_mm);

    // 同一节点预算下扩大地图不应扩大搜索数组。
    auto large = NavigationContext::create(MakeMap(512, 512), {}, GroundLimits{4, 4});
    assert(large.ok());
    assert(GridPathfinder::findPathStatic(*large.value, profile, start, start).ok());
    assert(large.value->groundScratchBytes() == bytes);

    for (const auto limits : {GroundLimits{3, 4}, GroundLimits{4, 3}})
    {
        auto result = NavigationContext::create(map, {}, limits);
        assert(result.ok());
        auto &ctx = *result.value;
        assert(ctx.occupancy().move(mover.handle, profile, GridPos{0, 0}).ok());
        const auto path = GridPathfinder::findPath(ctx, mover, start, goal, ExclusivePolicy(), true);
        assert(!path.ok() && path.error == NavError::kSearchBudgetExceeded);
        assert(ctx.visitedNodes() == limits.nodes);
        assert(ctx.occupancy().firstOccupantAt(GridPos{0, 0}) == mover.handle);
        // 失败后下轮重新计数，已用完预算的搜索不会污染短路径。
        assert(GridPathfinder::findPathStatic(ctx, profile, start, P(750, 250)).ok());
    }

    // 唯一邻居不可通行，刚好耗尽预算同时 OPEN 为空，应报告已证实无路。
    auto isolated = NavigationContext::create(map, {}, GroundLimits{1, 1});
    assert(isolated.ok());
    assert(isolated.value->occupancy().move({2}, profile, GridPos{1, 0}).ok());
    const auto blocked =
        GridPathfinder::findPath(*isolated.value, mover, start, goal, ExclusivePolicy());
    assert(!blocked.ok() && blocked.error == NavError::kNoPath);
}

int main()
{
    // 先验证基本坐标/通行，再验证平滑与动态状态，最后验证重复查询和并发隔离。
    // 每个 case 用 assert 锁定可观察行为；Debug 构建确保断言实际执行。
    testNavigationProfileRegistry();
    testProfileReplacementWithActiveContexts();
    testInvalidNativeProfiles();
    testBoundsAndBlockedEndpoints();
    testStraightAndAroundWall();
    testSameCellExactEndpoints();
    testOffCenterStartAdvancesOnStaticPath();
    testOffCenterGoalAdvancesOnStaticPath();
    testNoPathAndCornerCutting();
    testClearanceAndSlope();
    testAreaCostChangesRoute();
    testSmoothedPathSegments();
    testBattleLocalDynamicEntryRules();
    testDynamicOccupancyAndAtomicMove();
    testSharedCellAndRadiusFootprint();
    testMoveRevalidatesDynamicCorner();
    testFindPathToOccupiedTargetRange();
    testRangeGoalUsesActualStartPosition();
    testLongRangeSearch();
    testRangeCostAndBoundary();
    testUnitRangeAndPartial();
    // 新范围/partial 查询没有共享 scratch；相同请求在独立 Context 可并行执行。
    std::vector<std::thread> range_threads;
    for (int i = 0; i < 4; ++i)
    {
        range_threads.emplace_back(testUnitRangeAndPartial);
    }
    for (auto &thread : range_threads)
    {
        thread.join();
    }
    testNegativeWorldCoordinates();
    testGroundSearchLimits();
    testDeterministicRepeatedQuery();
    testIndependentContextsConcurrent();

    std::cout << "ALL_TESTS_OK\n";
    return 0;
}
