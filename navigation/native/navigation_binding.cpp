// 职责：用 LuaBinding/LuaTable 在 Lua 合同与 Native 导航类型之间转换。
// 边界：Server Runtime；不 yield，不包含 Skynet 业务，领域回调不自行操作 Lua 栈；统一注册适配器负责最终 Result 组装。
// 生命周期：Context/Path 由 Lua userdata 独占；Context 固定共享只读地图；Profile 由单次操作借用。
// 不保存全局 mutable scratch；每个 Battle 的 occupancy 和 Path cursor 独立。
#include "navigation_binding.h"
#include "grid_pathfinder.h"
#include "lua_binding.h"
#include "lua_table.h"
#include "map_registry.h"
#include "navigation_context.h"
#include "navigation_path.h"
#include "navigation_profile.h"
#include "navigation_profile_registry.h"

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace
{
using flywow_lua_binding::LuaBinding;
using flywow_lua_binding::LuaTable;
using flywow_navigation::CellDynamicEntryRule;
using flywow_navigation::DynamicNavigationPolicy;
using flywow_navigation::GridPos;
using flywow_navigation::MapRegistry;
using flywow_navigation::NavigationAgent;
using flywow_navigation::NavigationAgentHandle;
using flywow_navigation::NavigationProfileRegistry;
using flywow_navigation::WorldPosition;

// 固定类型名只读共享；用 string 常量避免每次访问 userdata 都临时分配同一份长名称。
const std::string     kContextMeta     = "flywow_navigation.NavigationContext";
const std::string     kPathMeta        = "flywow_navigation.Path";
constexpr const char *kInvalidArgument = "INVALID_ARGUMENT";

using NavigationProfileSnapshot    = NavigationProfileRegistry::SnapshotType;
using NavigationProfileSnapshotPtr = std::shared_ptr<const NavigationProfileSnapshot>;

struct LuaNavigationContext
{
    std::unique_ptr<flywow_navigation::NavigationContext> context; // 当前 Lua State 独占。
};

struct LuaPath
{
    explicit LuaPath(flywow_navigation::Path value) : path(std::move(value))
    {
    }
    flywow_navigation::Path             path;   // userdata 独占 immutable Path 结果。
    flywow_navigation::PathFollowCursor cursor; // 这条路线自己的跟随进度，不能跨单位共享。
};

// 读取正 uint32 业务 ID；0 对通用 readValue 合法，但对当前地图/实体身份不合法。
bool readPositiveId(LuaBinding &lua_binding, int index, const char *name, std::uint32_t &output)
{
    if (!lua_binding.readValue(index, output))
    {
        return false;
    }
    if (output == 0)
    {
        lua_binding.setError(kInvalidArgument, std::string(name) + " must be positive uint32");
        return false;
    }
    return true;
}

bool readPositiveId(LuaBinding &lua_binding, const LuaTable &table, const char *name,
                    std::uint32_t &output)
{
    if (!table.readValue(name, output))
    {
        return false;
    }
    if (output == 0)
    {
        lua_binding.setError(kInvalidArgument, std::string(name) + " must be positive uint32");
        return false;
    }
    return true;
}

// 验证 self 类型与关闭状态；只借用 userdata，不转移 Native Context 的所有权。
bool readContext(LuaBinding &lua_binding, LuaNavigationContext *&output)
{
    if (!lua_binding.readUserdata(1, kContextMeta, output))
    {
        return false;
    }
    if (output->context == nullptr)
    {
        lua_binding.setError("CONTEXT_CLOSED", "context is closed");
        return false;
    }
    return true;
}

// 对本次调用取得的不可变快照二分查找；快照由调用方持有到导航操作结束。
const flywow_navigation::NavigationProfile *
findNavigationProfile(LuaBinding &lua_binding, const NavigationProfileSnapshot &profiles,
                      std::uint32_t unit_id)
{
    const auto found = std::lower_bound(profiles.begin(), profiles.end(), unit_id,
                                        [](const flywow_navigation::NavigationProfile &profile,
                                           std::uint32_t id) { return profile.unit_id < id; });
    if (found == profiles.end() || found->unit_id != unit_id)
    {
        lua_binding.setError(
            flywow_navigation::navErrorName(flywow_navigation::NavError::kInvalidAgent),
            "unit_id not found");
        return nullptr;
    }
    return &*found;
}

// Lua WorldPosition 是有符号 64 位毫米字段，不包含客户端轴转换。
bool readWorldPosition(const LuaTable &table, WorldPosition &output)
{
    WorldPosition position;
    if (!table.readValue("x_mm", position.x_mm) || !table.readValue("y_mm", position.y_mm) ||
        !table.readValue("z_mm", position.z_mm))
    {
        return false;
    }
    output = position;
    return true;
}

bool readWorldPosition(LuaBinding &lua_binding, int index, WorldPosition &output)
{
    LuaTable table;
    return lua_binding.readTable(index, table) && readWorldPosition(table, output);
}

// 位置结果复制为新 record；Table 析构只释放临时引用，returnValues 可继续持有结果。
LuaTable worldPositionTable(LuaBinding &lua_binding, const WorldPosition position)
{
    LuaTable table;
    lua_binding.newTable(table);
    if (!table.writeValue("x_mm", position.x_mm) || !table.writeValue("y_mm", position.y_mm) ||
        !table.writeValue("z_mm", position.z_mm))
    {
        return {};
    }
    return table;
}

// area_cost_permille 使用业务 key=0..255；未配置保持默认 1000，不按 profiles 的 1-based 处理。
bool readAreaCosts(const LuaTable &table, flywow_navigation::NavigationProfile &profile)
{
    LuaTable costs;
    if (!table.readOptionalTable("area_cost_permille", costs))
    {
        return false;
    }
    if (!costs.valid())
    {
        return true;
    }
    for (int area = 0; area < 256; ++area)
    {
        if (!costs.readOptionalValue(area, profile.area_cost_permille[area]))
        {
            return false;
        }
    }
    return true;
}

bool readAreaAllowed(const LuaTable &table, flywow_navigation::NavigationProfile &profile)
{
    LuaTable allowed;
    if (!table.readOptionalTable("area_allowed", allowed))
    {
        return false;
    }
    if (!allowed.valid())
    {
        return true;
    }
    for (int area = 0; area < 256; ++area)
    {
        // nil 保留此 Area 的默认通行策略；显式值沿用 Lua 真值，数字 0 也为真。
        bool is_allowed = profile.area_allowed[area] != 0;
        if (!allowed.readOptionalTruth(area, is_allowed))
        {
            return false;
        }
        profile.area_allowed[area] = is_allowed ? 1 : 0;
    }
    return true;
}

// 将独立导航配置解析为按值 Profile；业务 UnitProfile 不经过此 Binding。
bool parseProfile(LuaBinding &lua_binding, const LuaTable &table,
                  flywow_navigation::NavigationProfile &output)
{
    auto profile = flywow_navigation::makeDefaultNavigationProfile(1);
    if (!readPositiveId(lua_binding, table, "unit_id", profile.unit_id) ||
        !table.readValue("radius_mm", profile.radius_mm) ||
        !table.readValue("max_step_mm", profile.max_step_mm) ||
        !table.readValue("max_slope_permille", profile.max_slope_permille) ||
        !readAreaCosts(table, profile) || !readAreaAllowed(table, profile))
    {
        return false;
    }

    // 这里只读取 Lua 类型；整表领域校验统一由 Registry::load 完成。
    output = profile;
    return true;
}

// Lua 数组只负责承载配置项；Registry 发布前按 unit_id 排序并拒绝重复 ID。
bool readNavigationProfiles(LuaBinding &lua_binding, const LuaTable &table, std::size_t count,
                            std::vector<flywow_navigation::NavigationProfile> &profiles)
{
    profiles.reserve(count);
    for (std::size_t index = 1; index <= count; ++index)
    {
        LuaTable                             profile_table;
        flywow_navigation::NavigationProfile profile;
        if (!table.readTable(static_cast<std::int64_t>(index), profile_table) ||
            !parseProfile(lua_binding, profile_table, profile))
        {
            return false;
        }
        profiles.push_back(profile);
    }
    return true;
}

// Grid 下标仅作为查询调试信息；长期业务位置仍使用整数毫米 WorldPosition。
/// load_map(path)：读取并校验完整 BMAP，按 map_id 替换当前地图；已有 Context 继续持有旧地图。
int load_map(lua_State *state)
{
    LuaBinding  lua_binding(state);
    void       *registry_pointer = nullptr;
    std::string path;
    if (!lua_binding.readUpvalue(1, registry_pointer) || !lua_binding.readValue(1, path))
        return lua_binding.pushError();
    auto       *maps = static_cast<MapRegistry *>(registry_pointer);
    std::string air_path;
    if (!lua_binding.readOptionalValue(2, air_path))
        return lua_binding.pushError();
    if (!lua_binding.isNoneOrNil(2) && air_path.empty())
        return lua_binding.pushError(kInvalidArgument, "explicit airnav path is empty");

    const auto loaded = maps->load(path, air_path);
    if (!loaded.ok())
        return lua_binding.pushError(flywow_navigation::navErrorName(loaded.error), loaded.detail);
    const auto    &metadata = loaded.value->metadata();
    // 已加载快照的完整BMAP身份；在Lua边界转为64位十六进制文本，不重新读取文件。
    constexpr char digits[] = "0123456789abcdef";
    std::string    content_sha256(64, '0');
    const auto    &hash = loaded.value->airAsset().bmap_hash;
    for (std::size_t i = 0; i < hash.size(); ++i)
    {
        content_sha256[i * 2]     = digits[hash[i] >> 4];
        content_sha256[i * 2 + 1] = digits[hash[i] & 15];
    }
    LuaTable table;
    lua_binding.newTable(table);
    if (!table.writeValue("map_id", metadata.map_id) ||
        !table.writeValue("map_version", metadata.map_version) ||
        !table.writeValue("content_sha256", content_sha256))
        return lua_binding.pushError();

    return lua_binding.returnValues(table);
}

LuaTable cellResultTable(LuaBinding &lua_binding, const flywow_navigation::GridPos &grid,
                         const flywow_navigation::NavCell &cell)
{
    LuaTable table;
    lua_binding.newTable(table);
    if (!table.writeValue("grid_x", grid.x) || !table.writeValue("grid_z", grid.z) ||
        !table.writeValue("cell_height_mm", cell.height_mm) ||
        !table.writeValue("area", cell.area_type) ||
        !table.writeValue("clearance", cell.clearance_cells) ||
        !table.writeValue("walkable", cell.isWalkable()))
    {
        return {};
    }
    return table;
}

/// query_cell(id,version,position)：按当前 map_id 查询并校验资产版本；只读、不 yield。
int query_cell(lua_State *state)
{
    LuaBinding    lua_binding(state);
    void         *registry_pointer = nullptr;
    std::uint32_t map_id           = 0; // 必填地图身份，由正数业务检查拒绝默认 0。
    std::uint32_t map_version      = 0;
    WorldPosition position;
    if (!lua_binding.readUpvalue(1, registry_pointer) ||
        !readPositiveId(lua_binding, 1, "map_id", map_id) ||
        !readPositiveId(lua_binding, 2, "map_version", map_version) ||
        !readWorldPosition(lua_binding, 3, position))
    {
        return lua_binding.pushError();
    }

    const auto found = static_cast<MapRegistry *>(registry_pointer)->find(map_id);
    if (!found.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(found.error), found.detail);
    }
    if (found.value->metadata().map_version != map_version)
    {
        return lua_binding.pushError("MAP_VERSION_MISMATCH",
                                     "map_version does not match current map");
    }
    const auto grid = found.value->worldToGrid(position);
    if (!grid.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(grid.error), grid.detail);
    }
    // 同一只读地图已经完成归格；按该格读取，避免 queryWorld 再次转换同一位置。
    const auto *cell  = found.value->tryCell(grid.value);
    auto        table = cellResultTable(lua_binding, grid.value, *cell);
    return table.valid() ? lua_binding.returnValues(table) : lua_binding.pushError();
}

/// load_navigation_profiles(profiles)：校验整表；无活跃 Context 时原子替换，否则返回 PROFILES_IN_USE。
int load_navigation_profiles(lua_State *state)
{
    LuaBinding  lua_binding(state);
    LuaTable    profiles;
    std::size_t profile_count = 0;
    if (!lua_binding.readTable(1, profiles) || !profiles.denseArrayLength(profile_count))
    {
        return lua_binding.pushError();
    }
    if (profile_count == 0)
    {
        return lua_binding.pushError(kInvalidArgument, "profiles must not be empty");
    }

    std::vector<flywow_navigation::NavigationProfile> navigation_profiles;
    if (!readNavigationProfiles(lua_binding, profiles, profile_count, navigation_profiles))
    {
        return lua_binding.pushError();
    }
    const auto loaded = NavigationProfileRegistry::instance().load(std::move(navigation_profiles));
    if (!loaded.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(loaded.error), loaded.detail);
    }
    return lua_binding.returnValues(true);
}

/// new_context(map_id[,air_limits])：固定地图；owner 独占动态状态，Profile 在地面操作时读取。
int new_context(lua_State *state)
{
    LuaBinding    lua_binding(state);
    void         *registry_pointer = nullptr;
    std::uint32_t map_id           = 0;
    if (!lua_binding.readUpvalue(1, registry_pointer) ||
        !readPositiveId(lua_binding, 1, "map_id", map_id))
    {
        return lua_binding.pushError();
    }

    // Context 只固定静态地图；纯空中调用不依赖 ground Profile。
    // 地面入口各自读取/校验当前 Profile，保持未配置时的 INVALID_AGENT 失败语义。
    const auto found = static_cast<MapRegistry *>(registry_pointer)->find(map_id);
    if (!found.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(found.error), found.detail);
    }
    LuaNavigationContext *owner = nullptr; // Lua GC 管理外壳，本回调借用，不手动 delete。
    if (!lua_binding.newUserdata(kContextMeta, owner))
    {
        return lua_binding.pushError();
    }
    flywow_navigation::AirLimits air; // 调用方可选预算；读取完成前不创建 Native 会话。
    if (!lua_binding.isNoneOrNil(2))
    {
        LuaTable limits;
        if (!lua_binding.readTable(2, limits))
            return lua_binding.pushError();
        if (!limits.readOptionalValue("expanded", air.expanded) ||
            !limits.readOptionalValue("nodes", air.nodes) ||
            !limits.readOptionalValue("buckets", air.buckets) ||
            !limits.readOptionalValue("tests", air.tests) ||
            !limits.readOptionalValue("path_points", air.path_points) ||
            !limits.readOptionalValue("objects", air.objects) ||
            !limits.readOptionalValue("object_links", air.object_links) ||
            !limits.readOptionalValue("links", air.links))
        {
            return lua_binding.pushError();
        }
    }

    auto created = flywow_navigation::NavigationContext::create(found.value, air);
    if (!created.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(created.error),
                                     created.detail);
    }

    owner->context = std::move(created.value);
    return lua_binding.returnValues(owner);
}

// 一次路径查询持有调用开始时的 Registry 快照，保证 Profile 指针在本次同步调用内有效。
struct PathQuery
{
    LuaNavigationContext        *owner = nullptr; ///< 借用 Lua 会话外壳以访问地图和占位。
    NavigationProfileSnapshotPtr profiles;        ///< 持有本次查询使用的不可变配置表。
    const flywow_navigation::NavigationProfile *profile =
        nullptr;          ///< 借用 profiles 中的移动者配置。
    WorldPosition start;  ///< 调用方提供的世界毫米起点。
    WorldPosition target; ///< 精确终点或范围目标的世界毫米中心。
};

bool readPathQuery(LuaBinding &lua_binding, PathQuery &query)
{
    std::uint32_t unit_id = 0;
    if (!readContext(lua_binding, query.owner) ||
        !readPositiveId(lua_binding, 2, "unit_id", unit_id))
    {
        return false;
    }

    query.profiles = NavigationProfileRegistry::instance().snapshot();
    if (query.profiles == nullptr)
    {
        lua_binding.setError("INVALID_AGENT", "navigation profiles are not loaded");
        return false;
    }
    query.profile = findNavigationProfile(lua_binding, *query.profiles, unit_id);
    return query.profile != nullptr && readWorldPosition(lua_binding, 3, query.start) &&
           readWorldPosition(lua_binding, 4, query.target);
}

/// find_path(unit_id,start,end,self_id)：同步规划，返回独占 Path/cursor。
int find_path(lua_State *state)
{
    LuaBinding    lua_binding(state);
    PathQuery     query;
    std::uint32_t self_id       = 0;
    bool          allow_partial = false;
    if (!lua_binding.readOptionalValue(6, allow_partial) || !readPathQuery(lua_binding, query) ||
        !readPositiveId(lua_binding, 5, "unit_instance_id", self_id))
    {
        return lua_binding.pushError();
    }

    const NavigationAgent         agent{NavigationAgentHandle{self_id}, query.profile};
    const DynamicNavigationPolicy policy{};
    auto                          result = flywow_navigation::GridPathfinder::findPath(
        *query.owner->context, agent, query.start, query.target, policy, allow_partial);
    if (!result.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);
    }
    LuaPath *path = nullptr;
    if (!lua_binding.newUserdata(kPathMeta, path, std::move(result.value)))
    {
        return lua_binding.pushError();
    }
    return lua_binding.returnValues(path);
}

/// find_path_to_range：搜索进入指定通用中心距范围的可站立位置；不定义战斗规则。
int find_path_to_range(lua_State *state)
{
    LuaBinding    lua_binding(state);
    PathQuery     query;
    std::uint32_t range_mm      = 0; // uint32 毫米距离，0 合法，不作为实体 ID 检查。
    std::uint32_t self_id       = 0;
    bool          allow_partial = false;
    if (!lua_binding.readOptionalValue(7, allow_partial) || !readPathQuery(lua_binding, query) ||
        !lua_binding.readValue(5, range_mm) ||
        !readPositiveId(lua_binding, 6, "unit_instance_id", self_id))
    {
        return lua_binding.pushError();
    }

    const NavigationAgent         agent{NavigationAgentHandle{self_id}, query.profile};
    const DynamicNavigationPolicy policy{};
    auto                          result = flywow_navigation::GridPathfinder::findPathToRange(
        *query.owner->context, agent, query.start, query.target, range_mm, policy, allow_partial);
    if (!result.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);
    }
    LuaPath *path = nullptr;
    if (!lua_binding.newUserdata(kPathMeta, path, std::move(result.value)))
    {
        return lua_binding.pushError();
    }
    return lua_binding.returnValues(path);
}

/// find_path_to_unit_range：按双方导航半径寻找合法接近点；不接收战斗攻击距离。
int find_path_to_unit_range(lua_State *state)
{
    LuaBinding            binding(state);
    LuaNavigationContext *owner            = nullptr;
    std::uint32_t         mover_unit_id    = 0;
    std::uint32_t         target_unit_id   = 0;
    std::uint32_t         unit_instance_id = 0;
    WorldPosition         start{}, target{};
    bool                  allow_partial = false;
    if (!readContext(binding, owner) ||
        !readPositiveId(binding, 2, "mover_unit_id", mover_unit_id) ||
        !readWorldPosition(binding, 3, start) ||
        !readPositiveId(binding, 4, "target_unit_id", target_unit_id) ||
        !readWorldPosition(binding, 5, target) ||
        !readPositiveId(binding, 6, "mover_unit_instance_id", unit_instance_id) ||
        !binding.readOptionalValue(7, allow_partial))
    {
        return binding.pushError();
    }

    const auto profiles = NavigationProfileRegistry::instance().snapshot();
    if (profiles == nullptr)
    {
        return binding.pushError("INVALID_AGENT", "navigation profiles are not loaded");
    }
    const auto *mover_profile  = findNavigationProfile(binding, *profiles, mover_unit_id);
    const auto *target_profile = findNavigationProfile(binding, *profiles, target_unit_id);
    if (mover_profile == nullptr || target_profile == nullptr)
    {
        return binding.pushError();
    }

    const NavigationAgent mover{NavigationAgentHandle{unit_instance_id}, mover_profile};
    auto                  result = flywow_navigation::GridPathfinder::findPathToUnitRange(
        *owner->context, mover, start, *target_profile, target, DynamicNavigationPolicy{},
        allow_partial);
    if (!result.ok())
    {
        return binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);
    }
    LuaPath *path = nullptr;
    return binding.newUserdata(kPathMeta, path, std::move(result.value))
               ? binding.returnValues(path)
               : binding.pushError();
}

// 出生与移动本次调用持有 Registry 快照，handle 使用运行时 unit_instance_id。
bool readMoveAgent(LuaBinding &lua_binding, LuaNavigationContext *&owner,
                   NavigationProfileSnapshotPtr &profiles, NavigationAgent &agent)
{
    std::uint32_t unit_id          = 0;
    std::uint32_t unit_instance_id = 0;
    if (!readContext(lua_binding, owner) || !readPositiveId(lua_binding, 2, "unit_id", unit_id) ||
        !readPositiveId(lua_binding, 3, "unit_instance_id", unit_instance_id))
    {
        return false;
    }

    profiles = NavigationProfileRegistry::instance().snapshot();
    if (profiles == nullptr)
    {
        lua_binding.setError("INVALID_AGENT", "navigation profiles are not loaded");
        return false;
    }

    const auto *profile = findNavigationProfile(lua_binding, *profiles, unit_id);
    if (profile == nullptr)
    {
        return false;
    }
    agent = NavigationAgent{NavigationAgentHandle{unit_instance_id}, profile};
    return true;
}

// 缓存路径生成后动态事实会变化；提交必须重新验证跨格及对角侧格。
// 出生用 from==to 的 moveUnit；不能直接写 Occupancy 绕过静态/动态和业务规则。
int commitMove(LuaBinding &lua_binding, LuaNavigationContext &owner, const NavigationAgent &agent,
               const WorldPosition from, const WorldPosition to)
{
    // 先准备权威位置，目标归格或格中心溢出时不得提交占位。
    const auto &map = *owner.context->map();
    const auto to_grid = map.worldToGrid(to);
    if (!to_grid.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(to_grid.error), to_grid.detail);
    }
    auto normalized = map.gridToWorldCenter(to_grid.value);
    if (!normalized.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(normalized.error),
                                     normalized.detail);
    }

    // Y 不参与归格；出生时起点与目标相同，直接复用目标格。
    const auto from_grid = from.x_mm == to.x_mm && from.z_mm == to.z_mm
                               ? to_grid
                               : map.worldToGrid(from);
    if (!from_grid.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(from_grid.error),
                                     from_grid.detail);
    }
    const auto moved = flywow_navigation::detail::commitGridMove(
        *owner.context, agent, from_grid.value, to_grid.value, DynamicNavigationPolicy{});
    if (!moved.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(moved.error), moved.detail);
    }

    normalized.value.x_mm = to.x_mm;
    normalized.value.z_mm = to.z_mm;
    auto table = worldPositionTable(lua_binding, normalized.value);
    return table.valid() ? lua_binding.returnValues(table) : lua_binding.pushError();
}

/// place_unit：出生也是一次正常占位提交；失败不改变现有动态事实。
int place_unit(lua_State *state)
{
    LuaBinding                   lua_binding(state);
    LuaNavigationContext        *owner = nullptr;
    NavigationProfileSnapshotPtr profiles;
    NavigationAgent              agent;
    WorldPosition                world;
    if (!readMoveAgent(lua_binding, owner, profiles, agent) ||
        !readWorldPosition(lua_binding, 4, world))
    {
        return lua_binding.pushError();
    }
    return commitMove(lua_binding, *owner, agent, world, world);
}

/// move_unit：复验当前子步并提交占位，成功返回 Server 地表 Y 归一的世界位置。
int move_unit(lua_State *state)
{
    LuaBinding                   lua_binding(state);
    LuaNavigationContext        *owner = nullptr;
    NavigationProfileSnapshotPtr profiles;
    NavigationAgent              agent;
    WorldPosition                from;
    WorldPosition                to;
    if (!readMoveAgent(lua_binding, owner, profiles, agent) ||
        !readWorldPosition(lua_binding, 4, from) || !readWorldPosition(lua_binding, 5, to))
    {
        return lua_binding.pushError();
    }
    return commitMove(lua_binding, *owner, agent, from, to);
}

struct AdvanceRequest
{
    LuaPath      *path             = nullptr; // request.path 保留 Lua 引用，本回调只借用。
    std::uint32_t unit_id          = 0;       // 静态 Unit 类型 ID，用于本次 Registry 查找。
    std::uint32_t unit_instance_id = 0;       // 当前 Battle 中实体实例的动态句柄。
    std::uint32_t distance_mm      = 0;       // 本次 fixed-tick 预算，0 合法。
    WorldPosition from_world;                 ///< 调用方当前权威位置，作为本 Tick 推进起点。
};

bool readAdvanceRequest(LuaBinding &lua_binding, AdvanceRequest &request)
{
    LuaTable table;
    LuaTable from;
    return lua_binding.readTable(2, table) &&
           readPositiveId(lua_binding, table, "unit_id", request.unit_id) &&
           readPositiveId(lua_binding, table, "unit_instance_id", request.unit_instance_id) &&
           table.readValue("distance_mm", request.distance_mm) &&
           table.readUserdata("path", kPathMeta, request.path) &&
           table.readTable("from_world", from) && readWorldPosition(from, request.from_world);
}

// Native 状态映射为稳定 Lua 字符串；未知枚举视为 Native 编程错误。
const char *pathAdvanceStatusName(flywow_navigation::PathAdvanceStatus status)
{
    switch (status)
    {
    case flywow_navigation::PathAdvanceStatus::kMoving:
        return "moving";
    case flywow_navigation::PathAdvanceStatus::kReached:
        return "reached";
    case flywow_navigation::PathAdvanceStatus::kBlocked:
        return "blocked";
    }
    return nullptr;
}

LuaTable advanceResultTable(LuaBinding                                 &lua_binding,
                            const flywow_navigation::PathAdvanceResult &advanced)
{
    const char *status = pathAdvanceStatusName(advanced.status);
    if (status == nullptr)
    {
        lua_binding.setError("INTERNAL_ERROR", "unknown PathAdvanceStatus");
        return {};
    }
    LuaTable table;
    lua_binding.newTable(table);
    auto position = worldPositionTable(lua_binding, advanced.position);
    if (!position.valid() || !table.writeValue("status", status) ||
        !table.writeValue("position", position) ||
        !table.writeValue("consumed_mm", advanced.consumed_mm) ||
        !table.writeValue("moved", advanced.moved))
    {
        return {};
    }
    return table;
}

/// advance_path(request)：消费 fixed-tick 距离预算；blocked 是成功 result 状态。
/// request 的 path/from_world 本次同步借用；私有回调失败交给统一 Result 出口。
int advance_path(lua_State *state)
{
    LuaBinding            lua_binding(state);
    LuaNavigationContext *owner = nullptr;
    AdvanceRequest        request;
    if (!readContext(lua_binding, owner) || !readAdvanceRequest(lua_binding, request))
    {
        return lua_binding.pushError();
    }

    const auto profiles = NavigationProfileRegistry::instance().snapshot();
    if (profiles == nullptr)
    {
        return lua_binding.pushError("INVALID_AGENT", "navigation profiles are not loaded");
    }
    const auto *profile = findNavigationProfile(lua_binding, *profiles, request.unit_id);
    if (profile == nullptr)
    {
        return lua_binding.pushError();
    }

    const NavigationAgent         agent{NavigationAgentHandle{request.unit_instance_id}, profile};
    const DynamicNavigationPolicy policy{};
    auto                          advanced = flywow_navigation::GridPathfinder::advancePath(
        *owner->context, agent, request.path->path, request.path->cursor, request.from_world,
        request.distance_mm, policy);
    if (!advanced.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(advanced.error),
                                     advanced.detail);
    }
    auto table = advanceResultTable(lua_binding, advanced.value);
    return table.valid() ? lua_binding.returnValues(table) : lua_binding.pushError();
}

/// cell_size_mm：只读地图边长，单位毫米。
int cell_size_mm(lua_State *state)
{
    LuaBinding            lua_binding(state);
    LuaNavigationContext *owner = nullptr;
    if (!readContext(lua_binding, owner))
    {
        return lua_binding.pushError();
    }
    return lua_binding.returnValues(owner->context->map()->metadata().cell_size_mm);
}

// 读取 Lua 的规则名；default 删除当前格覆盖，恢复默认允许重叠行为。
bool readCellDynamicEntryRule(LuaBinding &lua_binding, int index, CellDynamicEntryRule &output)
{
    std::string rule_name;
    if (!lua_binding.readValue(index, rule_name))
    {
        return false;
    }

    if (rule_name == "allow")
    {
        output = CellDynamicEntryRule::kAllow;
    }
    else if (rule_name == "block")
    {
        output = CellDynamicEntryRule::kBlock;
    }
    else if (rule_name != "default")
    {
        lua_binding.setError(kInvalidArgument, "rule must be 'allow', 'block', or 'default'");
        return false;
    }
    else
    {
        output = CellDynamicEntryRule::kDefault;
    }
    return true;
}

/// set_cell_rule(grid_x,grid_z,rule)：零基格坐标；rule 为 allow/block/default。
/// 成功返回 true；私有回调失败交给统一 Result 出口。只影响当前 Battle，规则变化不移动已有单位。
int set_cell_rule(lua_State *state)
{
    LuaBinding            lua_binding(state);
    LuaNavigationContext *owner  = nullptr;
    std::int32_t          grid_x = 0;
    std::int32_t          grid_z = 0;
    CellDynamicEntryRule  rule   = CellDynamicEntryRule::kDefault;
    if (!readContext(lua_binding, owner) || !lua_binding.readValue(2, grid_x) ||
        !lua_binding.readValue(3, grid_z) || !readCellDynamicEntryRule(lua_binding, 4, rule))
    {
        return lua_binding.pushError();
    }
    const auto changed = owner->context->setCellDynamicEntryRule(GridPos{grid_x, grid_z}, rule);
    if (!changed.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(changed.error),
                                     changed.detail);
    }
    return lua_binding.returnValues(true);
}

/// release_unit：释放该 handle 当前 footprint，成功返回 true。
int release_unit(lua_State *state)
{
    LuaBinding            lua_binding(state);
    LuaNavigationContext *owner            = nullptr;
    std::uint32_t         unit_instance_id = 0;
    if (!readContext(lua_binding, owner) ||
        !readPositiveId(lua_binding, 2, "unit_instance_id", unit_instance_id))
    {
        return lua_binding.pushError();
    }
    const auto released =
        owner->context->occupancy().release(NavigationAgentHandle{unit_instance_id});
    if (!released.ok())
    {
        return lua_binding.pushError(flywow_navigation::navErrorName(released.error),
                                     released.detail);
    }
    return lua_binding.returnValues(true);
}

/// unit_radius_mm：每次调用按静态 unit_id 查询当前 Registry 的导航半径。
int unit_radius_mm(lua_State *state)
{
    LuaBinding            binding(state);
    LuaNavigationContext *owner   = nullptr;
    std::uint32_t         unit_id = 0;
    if (!readContext(binding, owner) || !readPositiveId(binding, 2, "unit_id", unit_id))
    {
        return binding.pushError();
    }

    const auto profiles = NavigationProfileRegistry::instance().snapshot();
    if (profiles == nullptr)
    {
        return binding.pushError("INVALID_AGENT", "navigation profiles are not loaded");
    }
    const auto *profile = findNavigationProfile(binding, *profiles, unit_id);
    return profile == nullptr ? binding.pushError() : binding.returnValues(profile->radius_mm);
}

/// map_version：返回该 Context 固定地图的资产版本。
int map_version(lua_State *state)
{
    LuaBinding            binding(state);
    LuaNavigationContext *owner = nullptr;
    if (!readContext(binding, owner))
    {
        return binding.pushError();
    }
    return binding.returnValues(owner->context->map()->metadata().map_version);
}

/// close：幂等释放大块 Context 内存；userdata 外壳由统一 GC 最终析构。
int close(lua_State *state)
{
    LuaBinding            lua_binding(state);
    LuaNavigationContext *owner = nullptr;
    if (!lua_binding.readUserdata(1, kContextMeta, owner))
    {
        return lua_binding.pushError();
    }
    // unique_ptr 为空即已关闭；重复 reset 不会再次析构 Context。
    owner->context.reset();
    return lua_binding.returnValues();
}

/// count：返回 Path 世界点数量，不修改 Path。
int count(lua_State *state)
{
    LuaBinding lua_binding(state);
    LuaPath   *path = nullptr;
    if (!lua_binding.readUserdata(1, kPathMeta, path))
    {
        return lua_binding.pushError();
    }
    return lua_binding.returnValues(path->path.count());
}

/// world_point：Lua 1-based index 对应的毫米 WorldPosition；越界交给统一 Result 失败出口。
int world_point(lua_State *state)
{
    LuaBinding   lua_binding(state);
    LuaPath     *path  = nullptr;
    std::int64_t index = 0; // Lua 下标先保留有符号值，验证后转为 Native 0-based。
    if (!lua_binding.readUserdata(1, kPathMeta, path) || !lua_binding.readValue(2, index))
    {
        return lua_binding.pushError();
    }
    if (index <= 0 || static_cast<std::uint64_t>(index) > path->path.count())
    {
        return lua_binding.pushError(kInvalidArgument, "path index out of range");
    }
    auto table =
        worldPositionTable(lua_binding, path->path.worldPoint(static_cast<std::size_t>(index - 1)));
    return table.valid() ? lua_binding.returnValues(table) : lua_binding.pushError();
}

/// length_mm：XZ 折线总长度，单位毫米。
int length_mm(lua_State *state)
{
    LuaBinding lua_binding(state);
    LuaPath   *path = nullptr;
    if (!lua_binding.readUserdata(1, kPathMeta, path))
    {
        return lua_binding.pushError();
    }
    return lua_binding.returnValues(path->path.lengthMm());
}

/// status：查询终点 reached/partial，不代表单位已走完路径。
int status(lua_State *state)
{
    LuaBinding binding(state);
    LuaPath   *path = nullptr;
    if (!binding.readUserdata(1, kPathMeta, path))
    {
        return binding.pushError();
    }
    return binding.returnValues(path->path.status());
}

// Navigation 的唯一 Lua 结果出口：所有模块函数和 userdata 方法均注册本适配器。
// 领域回调的临时结果不对 Lua 暴露；通用 Binding 的异常出口也在此转换。
// 此处仅持有栈下标和标量，没有需要跨 Lua longjmp 析构的 C++ 自动对象。
/// @tparam Function 同步领域回调，返回零/一个成功载荷，或 nil 与诊断 record。
/// @param state 当前 Lua State；保留原始实参和闭包 upvalue，结果放在栈顶。
/// @return 固定一个 FlyWowResult；成功 value 可为 nil，失败附加字段移入 details。
template <int (*Function)(lua_State *)> int navigationResultCallback(lua_State *state)
{
    const int  count  = LuaBinding::nativeCallback<Function>(state); // 通用入口已捕获 C++ 异常。
    const int  first  = lua_gettop(state) - count + 1;         // 领域返回区起点，不依赖实参数量。
    const bool failed = count == 2 && lua_isnil(state, first); // 私有 Binding 诊断出口。
    lua_newtable(state);                  // 唯一交给 Lua 调用者的结果；原载荷仍在栈中，可安全引用。
    const int result = lua_gettop(state); // 后续 push 不改变此正下标。
    lua_pushboolean(state, !failed);
    lua_setfield(state, result, "ok");
    if (!failed)
    {
        if (count == 0)
            lua_pushnil(state);
        else
            lua_pushvalue(state, first);
        lua_setfield(state, result, "value");
        return 1;
    }

    // code/message 保持原义；部分推进位置等领域诊断归 details，不丢失已提交状态。
    const int error = first + 1; // 回调生成的诊断 record，不来自外部实参。
    lua_getfield(state, error, "code");
    lua_setfield(state, result, "code");
    lua_getfield(state, error, "message");
    lua_setfield(state, result, "message");
    lua_newtable(state);
    const int details     = lua_gettop(state); // 收集除公共错误字段以外的领域诊断。
    bool      has_details = false;             // 没有附加诊断时不制造空 details。
    lua_pushnil(state);
    while (lua_next(state, error) != 0)
    {
        const char *key = lua_type(state, -2) == LUA_TSTRING ? lua_tostring(state, -2) : nullptr;
        if (key == nullptr || (std::strcmp(key, "code") != 0 && std::strcmp(key, "message") != 0))
        {
            lua_pushvalue(state, -2);
            lua_pushvalue(state, -2);
            lua_rawset(state, details);
            has_details = true;
        }
        lua_pop(state, 1); // 留下当前 key 供下一轮遍历。
    }
    if (has_details)
        lua_setfield(state, result, "details");
    else
        lua_pop(state, 1);
    return 1;
}

// 在当前 State 注册一次类型与方法；由静态注册接口建立受托管析构保护的 metatable。
void registerPath(lua_State *state)
{
    static const luaL_Reg methods[] = {
        {"count", &navigationResultCallback<count>},
        {"status", &navigationResultCallback<status>},
        {"world_point", &navigationResultCallback<world_point>},
        {"length_mm", &navigationResultCallback<length_mm>},
        {nullptr, nullptr},
    };
    LuaBinding::registerUserdata<LuaPath>(state, kPathMeta.c_str(), methods);
}

// 空中入口全部使用具名 record；这里只转换合同，不维护第二套 Context/Path 类型。
bool readAirPolicy(const LuaTable &request, flywow_navigation::AirPolicy &policy)
{
    return request.readOptionalValue("check_terrain", policy.check_terrain) &&
           request.readOptionalValue("clearance_mm", policy.clearance_mm);
}
bool readAirPosition(const LuaTable &request, const char *name, WorldPosition &position)
{
    LuaTable table;
    return request.readTable(name, table) && readWorldPosition(table, position);
}
bool readAirBody(const LuaTable &request, flywow_navigation::AirBody &body)
{
    LuaTable table;
    return request.readTable("body", table) && table.readValue("radius_mm", body.radius_mm) &&
           table.readValue("half_height_mm", body.half_height_mm);
}
/// 将 request 的句柄和世界毫米 AABB 登记到会话。非法输入或容量超限交给统一 Result 失败出口。
int set_air_obstacle(lua_State *state)
{
    LuaBinding                lua_binding(state);
    LuaNavigationContext     *owner = nullptr;
    LuaTable                  request;
    std::uint64_t             handle = 0;
    flywow_navigation::AirBox box;
    if (!readContext(lua_binding, owner) || !lua_binding.readTable(2, request) ||
        !request.readValue("handle", handle) || !readAirPosition(request, "min", box.min) ||
        !readAirPosition(request, "max", box.max))
        return lua_binding.pushError();

    const auto result = flywow_navigation::setAirObstacle(*owner->context, {handle}, box);
    if (!result.ok())
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);

    return lua_binding.returnValues(true);
}
/// 释放 request.handle 的盒体和格桶关联。不存在时成功，非法句柄交给统一 Result 失败出口。
int remove_air_obstacle(lua_State *state)
{
    LuaBinding            lua_binding(state);
    LuaNavigationContext *owner = nullptr;
    LuaTable              request;
    std::uint64_t         handle = 0;
    if (!readContext(lua_binding, owner) || !lua_binding.readTable(2, request) ||
        !request.readValue("handle", handle))
        return lua_binding.pushError();

    const auto result = flywow_navigation::removeAirObstacle(*owner->context, {handle});
    if (!result.ok())
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);

    return lua_binding.returnValues(true);
}
/// 按 request 指定的起终点和体积扫掠，返回首个接触或 clear。预算耗尽交给统一 Result 失败出口。
int sweep_air(lua_State *state)
{
    LuaBinding                   lua_binding(state);
    LuaNavigationContext        *owner = nullptr;
    LuaTable                     request;
    WorldPosition                from, to;
    flywow_navigation::AirBody   body;
    flywow_navigation::AirPolicy policy;
    std::uint64_t                exclude_handle = 0;
    if (!readContext(lua_binding, owner) || !lua_binding.readTable(2, request) ||
        !readAirPosition(request, "from", from) || !readAirPosition(request, "to", to) ||
        !readAirBody(request, body) || !readAirPolicy(request, policy) ||
        !request.readOptionalValue("exclude_handle", exclude_handle))
        return lua_binding.pushError();

    const auto result =
        flywow_navigation::sweepAir(*owner->context, from, to, body, {exclude_handle}, policy);
    if (!result.ok())
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);

    LuaTable out;
    lua_binding.newTable(out);
    const auto &hit  = result.value;
    const char *kind = hit.kind == flywow_navigation::AirHitKind::kClear    ? "clear"
                       : hit.kind == flywow_navigation::AirHitKind::kStatic ? "static"
                                                                            : "dynamic";
    // 完整 uint64 有理数可大于 Lua 正整数范围；十进制串保留精确值，不以浮点时间排序。
    if (!out.writeValue("kind", kind) || !out.writeValue("handle", hit.handle.value) ||
        !out.writeValue("cell_index", hit.cell_index) ||
        !out.writeValue("time_numerator", std::to_string(hit.time.numerator)) ||
        !out.writeValue("time_denominator", std::to_string(hit.time.denominator)))
        return lua_binding.pushError();

    return lua_binding.returnValues(out);
}
/// 以 request 指定的固定高度规划。成功交付路径 userdata，私有回调失败交给统一 Result 出口。
int find_air_path(lua_State *state)
{
    LuaBinding                   lua_binding(state);
    LuaNavigationContext        *owner = nullptr;
    LuaTable                     request;
    WorldPosition                start, target;
    flywow_navigation::AirBody   body;
    flywow_navigation::AirPolicy policy;
    std::uint64_t                exclude_handle = 0;
    std::int64_t                 flight_y_mm    = 0;
    std::uint32_t                range_mm       = 0;
    if (!readContext(lua_binding, owner) || !lua_binding.readTable(2, request) ||
        !readAirPosition(request, "start", start) || !readAirPosition(request, "target", target) ||
        !readAirBody(request, body) || !readAirPolicy(request, policy) ||
        !request.readValue("flight_y_mm", flight_y_mm) ||
        !request.readOptionalValue("exclude_handle", exclude_handle) ||
        !request.readOptionalValue("range_mm", range_mm))
        return lua_binding.pushError();

    auto result = flywow_navigation::findAirPath(*owner->context, start, target, flight_y_mm, body,
                                                 {exclude_handle}, policy, range_mm);
    if (!result.ok())
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);

    LuaPath *path = nullptr;
    if (!lua_binding.newUserdata(kPathMeta, path, std::move(result.value)))
        return lua_binding.pushError();
    return lua_binding.returnValues(path);
}
/// 按已登记体积移动至 request.target。扫掠通过才提交，私有回调失败交给统一 Result 出口。
int move_air(lua_State *state)
{
    LuaBinding                   lua_binding(state);
    LuaNavigationContext        *owner = nullptr;
    LuaTable                     request;
    WorldPosition                target;
    flywow_navigation::AirPolicy policy;
    std::uint64_t                handle = 0;
    if (!readContext(lua_binding, owner) || !lua_binding.readTable(2, request) ||
        !request.readValue("handle", handle) || !readAirPosition(request, "target", target) ||
        !readAirPolicy(request, policy))
        return lua_binding.pushError();

    const auto result = flywow_navigation::moveAir(*owner->context, {handle}, target, policy);
    if (!result.ok())
        return lua_binding.pushError(flywow_navigation::navErrorName(result.error), result.detail);

    auto out = worldPositionTable(lua_binding, result.value);
    return out.valid() ? lua_binding.returnValues(out) : lua_binding.pushError();
}
/// 按 request.distance_mm 推进路径。后段失败时返回已提交位置，供 Lua 同步。
int advance_air_path(lua_State *state)
{
    LuaBinding                   lua_binding(state);
    LuaNavigationContext        *owner = nullptr;
    LuaTable                     request;
    LuaPath                     *path = nullptr;
    flywow_navigation::AirPolicy policy;
    std::uint64_t                handle      = 0;
    std::uint32_t                distance_mm = 0;
    if (!readContext(lua_binding, owner) || !lua_binding.readTable(2, request) ||
        !request.readValue("handle", handle) || !request.readUserdata("path", kPathMeta, path) ||
        !request.readValue("distance_mm", distance_mm) || !readAirPolicy(request, policy))
        return lua_binding.pushError();

    const auto result = flywow_navigation::advanceAirPath(*owner->context, {handle}, path->path,
                                                          path->cursor, distance_mm, policy);
    if (!result.ok())
    {
        // 推进可在后段失败前已有合法提交；错误 record 携带真实位置，Lua owner 不会丢失恢复依据。
        LuaTable error;
        lua_binding.newTable(error);
        if (!error.writeValue("code", flywow_navigation::navErrorName(result.error)) ||
            !error.writeValue("message", result.detail))
            return lua_binding.pushError();
        const auto &objects = owner->context->airState().objects;
        auto        it      = objects.find(handle);
        if (it != objects.end())
        {
            const auto         &box = it->second;
            WorldPosition       position{box.min.x_mm + (box.max.x_mm - box.min.x_mm) / 2, 0,
                                   box.min.z_mm + (box.max.z_mm - box.min.z_mm) / 2};
            const std::uint64_t y_bits =
                std::uint64_t(box.min.y_mm) +
                (std::uint64_t(box.max.y_mm) - std::uint64_t(box.min.y_mm)) / 2;
            std::memcpy(&position.y_mm, &y_bits, sizeof(y_bits));
            auto world = worldPositionTable(lua_binding, position);
            if (!world.valid() || !error.writeValue("position", world))
                return lua_binding.pushError();
        }
        return lua_binding.returnValues(nullptr, error);
    }

    auto out = advanceResultTable(lua_binding, result.value);
    return out.valid() ? lua_binding.returnValues(out) : lua_binding.pushError();
}
void registerContext(lua_State *state)
{
    static const luaL_Reg methods[] = {
        {"set_air_obstacle", &navigationResultCallback<set_air_obstacle>},
        {"remove_air_obstacle", &navigationResultCallback<remove_air_obstacle>},
        {"find_air_path", &navigationResultCallback<find_air_path>},
        {"sweep_air", &navigationResultCallback<sweep_air>},
        {"move_air", &navigationResultCallback<move_air>},
        {"advance_air_path", &navigationResultCallback<advance_air_path>},
        {"find_path", &navigationResultCallback<find_path>},
        {"set_cell_rule", &navigationResultCallback<set_cell_rule>},
        {"find_path_to_range", &navigationResultCallback<find_path_to_range>},
        {"find_path_to_unit_range", &navigationResultCallback<find_path_to_unit_range>},
        {"place_unit", &navigationResultCallback<place_unit>},
        {"move_unit", &navigationResultCallback<move_unit>},
        {"release_unit", &navigationResultCallback<release_unit>},
        {"advance_path", &navigationResultCallback<advance_path>},
        {"cell_size_mm", &navigationResultCallback<cell_size_mm>},
        {"unit_radius_mm", &navigationResultCallback<unit_radius_mm>},
        {"map_version", &navigationResultCallback<map_version>},
        {"close", &navigationResultCallback<close>},
        {nullptr, nullptr},
    };
    LuaBinding::registerUserdata<LuaNavigationContext>(state, kContextMeta.c_str(), methods);
}

// Registry 是进程级只读地图集合；可变 context/scratch 不共享。
} // namespace

extern "C" int luaopen_flywow_navigation_native(lua_State *state)
{
    registerContext(state);
    registerPath(state);
    lua_newtable(state);
    // 单例初始化仍发生在模块加载时；C++ 异常退出作用域后才进入 Lua 错误出口。
    void       *maps    = nullptr;
    const char *failure = nullptr;
    try
    {
        maps = &MapRegistry::instance();
    }
    catch (...)
    {
        failure = "Navigation registry initialization failed";
    }
    if (failure)
        return luaL_error(state, "%s", failure);

    static const luaL_Reg functions[] = {
        {"load_navigation_profiles", &navigationResultCallback<load_navigation_profiles>},
        {nullptr, nullptr},
    };
    static const luaL_Reg map_functions[] = {
        {"load_map", &navigationResultCallback<load_map>},
        {"query_cell", &navigationResultCallback<query_cell>},
        {"new_context", &navigationResultCallback<new_context>},
        {nullptr, nullptr},
    };
    luaL_setfuncs(state, functions, 0);
    lua_pushlightuserdata(state, maps);
    luaL_setfuncs(state, map_functions, 1);
    return 1;
}
