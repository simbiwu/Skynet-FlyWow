// 职责：实现 Battle-local 规则、动态占位、scratch 分配与 generation 生命周期。
// 边界：Server Runtime Battle-local Mutable State；不访问 Skynet/Lua，不执行 I/O。
// 输入/输出：immutable GridMap -> Battle-local 规则/occupancy 与可复用 A* scratch。
// 内存：首次搜索按地面节点预算准备节点、桶和堆；每次查询不做 per-node allocation。
// 不负责：不计算邻居、不判断 Agent、不生成 Path，也不拥有跨 Battle 的动态状态。
#include "navigation_context.h"
#include "navigation_profile_registry.h"

#include <algorithm>
#include <limits>
#include <stdexcept>
#include <utility>

namespace flywow_navigation
{
namespace
{

// 在构造成员 occupancy_ 之前验证 map，避免空 shared_ptr 被解引用。
const GridMap &requireMap(const std::shared_ptr<const GridMap> &map)
{
    if (!map)
    {
        throw std::invalid_argument("NavigationContext requires map");
    }
    return *map;
}

// 验证可调预算的值域。Native setter 另行检查会话是否已开始空中操作。
bool validAirLimits(const AirLimits &limits)
{
    const AirLimits hard;
    return limits.expanded != 0 && limits.expanded <= hard.expanded &&
           limits.nodes != 0 && limits.nodes <= hard.nodes &&
           limits.buckets != 0 && limits.buckets <= hard.buckets &&
           limits.tests != 0 && limits.tests <= hard.tests &&
           limits.path_points != 0 && limits.path_points <= hard.path_points &&
           limits.objects != 0 && limits.objects <= hard.objects &&
           limits.object_links != 0 && limits.object_links <= hard.object_links &&
           limits.links != 0 && limits.links <= hard.links;
}

} // namespace

// 为一张非空地图创建 Battle-local Context。
// map 的共享所有权移入本对象；空会话不分配地面搜索数组。
// map 为空或 Cell 数无法用 int32 node_index 表示时抛出 invalid_argument。
NavigationContext::NavigationContext(std::shared_ptr<const GridMap> map)
    : NavigationContext(std::move(map), AirLimits{}, GroundLimits{})
{
}

NavigationContext::NavigationContext(std::shared_ptr<const GridMap> map, const AirLimits &limits,
                                     const GroundLimits &ground)
    : ground_limits_(ground), air_limits_(limits), map_(std::move(map)), occupancy_(requireMap(map_))
{
    if (map_->cellCount() > static_cast<std::size_t>(std::numeric_limits<std::int32_t>::max()))
    {
        throw std::invalid_argument("map has too many cells for int32 node index");
    }

    // 所有可失败的初始化完成后才登记；构造失败不会泄漏计数。
    NavigationProfileRegistry::instance().acquireContext();
}

// 在登记活跃会话之前，先拒绝不受支持的预算。
NavResult<std::unique_ptr<NavigationContext>>
NavigationContext::create(std::shared_ptr<const GridMap> map, const AirLimits &limits,
                          const GroundLimits &ground)
{
    if (!validAirLimits(limits))
    {
        return NavResult<std::unique_ptr<NavigationContext>>::failure(
            NavError::kInvalidArgument, "air limits invalid or already active");
    }

    const GroundLimits hard;
    if (!ground.expanded || ground.expanded > hard.expanded || !ground.nodes ||
        ground.nodes > hard.nodes)
    {
        return NavResult<std::unique_ptr<NavigationContext>>::failure(
            NavError::kInvalidArgument, "invalid ground search limits");
    }
    auto context = std::unique_ptr<NavigationContext>(
        new NavigationContext(std::move(map), limits, ground));
    return NavResult<std::unique_ptr<NavigationContext>>::success(std::move(context));
}

// moved-from 对象不再拥有地图；只由转移后的有效 owner 注销一次。
NavigationContext::~NavigationContext()
{
    if (map_)
    {
        NavigationProfileRegistry::instance().releaseContext();
    }
}

// 每次搜索独占 Context。一次预留保证展开邻居时当前节点的引用不会因扩容失效。
void NavigationContext::beginQuery()
{
    const auto capacity = std::min<std::size_t>(map_->cellCount(), ground_limits_.nodes);
    nodes_.reserve(capacity);
    heap_.reserve(capacity);
    buckets_.resize(capacity);
    nodes_.clear();
    heap_.clear();
    if (++query_generation_ == 0)
    {
        std::fill(buckets_.begin(), buckets_.end(), Bucket{});
        query_generation_ = 1;
    }
}

// 乘法散列后取映射到桶范围的高位，避免地图行宽恰好是桶数倍数时整列冲突。
std::size_t NavigationContext::bucketIndex(std::int32_t cell) const noexcept
{
    const std::uint32_t mixed = static_cast<std::uint32_t>(cell) * 2654435769u;
    return (static_cast<std::uint64_t>(mixed) * buckets_.size()) >> 32;
}

// 只沿本轮同桶链比较完整格号，冲突不会改变节点身份或堆顺序。
std::int32_t NavigationContext::findQueryNode(std::int32_t cell) const noexcept
{
    const auto &bucket = buckets_[bucketIndex(cell)];
    if (bucket.generation != query_generation_)
        return -1;
    for (auto i = bucket.head; i >= 0; i = nodes_[i].next)
    {
        if (nodes_[i].cell == cell)
            return i;
    }
    return -1;
}

// 已知格的降成本不走此入口。检查在写入前完成，旧代的链头不能带入本轮。
std::int32_t NavigationContext::addQueryNode(std::int32_t cell, std::uint64_t cost,
                                             std::int32_t parent)
{
    if (nodes_.size() >= ground_limits_.nodes)
        return -1;
    auto &bucket = buckets_[bucketIndex(cell)];
    const auto index = static_cast<std::int32_t>(nodes_.size());
    const auto next = bucket.generation == query_generation_ ? bucket.head : -1;
    nodes_.push_back({cost, cell, parent, -1, next});
    bucket = {query_generation_, index};
    return index;
}

std::size_t NavigationContext::groundScratchBytes() const noexcept
{
    return nodes_.capacity() * sizeof(NodeScratch) + buckets_.capacity() * sizeof(Bucket) +
           heap_.capacity() * sizeof(std::int32_t);
}

// 修改当前 Context 的单格规则；规则列表只保存例外，不按地图大小分配。
NavResult<bool> NavigationContext::setCellDynamicEntryRule(const GridPos       &grid,
                                                           CellDynamicEntryRule rule)
{
    if (map_->tryCell(grid) == nullptr)
    {
        return NavResult<bool>::failure(NavError::kOutOfBounds, "dynamic rule cell is outside map");
    }
    if (rule != CellDynamicEntryRule::kDefault && rule != CellDynamicEntryRule::kAllow &&
        rule != CellDynamicEntryRule::kBlock)
    {
        return NavResult<bool>::failure(NavError::kInvalidArgument, "invalid dynamic entry rule");
    }

    // 列表按 z、x 排序，lower_bound 同时定位已有覆盖和新覆盖的插入位置。
    const auto entry = std::lower_bound(
        blocked_entry_cells_.begin(), blocked_entry_cells_.end(), grid,
        [](const GridPos &candidate, const GridPos &target)
        { return candidate.z < target.z || (candidate.z == target.z && candidate.x < target.x); });
    const bool found =
        entry != blocked_entry_cells_.end() && entry->x == grid.x && entry->z == grid.z;
    if (rule != CellDynamicEntryRule::kBlock)
    {
        if (found)
        {
            blocked_entry_cells_.erase(entry);
        }
    }
    else if (!found)
    {
        blocked_entry_cells_.insert(entry, grid);
    }

    return NavResult<bool>::success(true);
}

// 集合只保存禁止重叠的格；不存在时即允许，不保存与默认行为相同的 allow。
bool NavigationContext::allowsDynamicEntry(const GridPos &grid) const noexcept
{
    if (map_->tryCell(grid) == nullptr)
    {
        return false;
    }

    const auto entry = std::lower_bound(
        blocked_entry_cells_.begin(), blocked_entry_cells_.end(), grid,
        [](const GridPos &candidate, const GridPos &target)
        { return candidate.z < target.z || (candidate.z == target.z && candidate.x < target.x); });
    return entry == blocked_entry_cells_.end() || entry->x != grid.x || entry->z != grid.z;
}

AirState &NavigationContext::airState()
{
    if (!air_)
    {
        auto state    = std::make_unique<AirState>();
        state->limits = air_limits_;
        air_          = std::move(state);
    }
    return *air_;
}
NavResult<bool> NavigationContext::setAirLimits(const AirLimits &limits)
{
    if (air_ || !validAirLimits(limits))
    {
        return NavResult<bool>::failure(NavError::kInvalidArgument,
                                        "air limits invalid or already active");
    }

    air_limits_ = limits;
    return NavResult<bool>::success(true);
}
std::size_t NavigationContext::airMemoryBytes() const noexcept
{
    if (!air_)
        return 0;

    return sizeof(AirState) +
           air_->objects.size() * (sizeof(AirBox) + sizeof(std::uint64_t) + 3 * sizeof(void *)) +
           air_->links.size() *
               (sizeof(std::pair<std::uint32_t, std::uint64_t>) + 3 * sizeof(void *)) +
           air_->empty_cells.capacity() * sizeof(std::uint32_t) +
           air_->nodes.capacity() * sizeof(AirNode) +
           air_->index.capacity() * sizeof(decltype(air_->index)::value_type) +
           air_->heap.capacity() * sizeof(std::uint32_t);
}

} // namespace flywow_navigation
