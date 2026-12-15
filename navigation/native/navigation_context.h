// 职责：拥有一场 Battle/一次独立导航会话的 A* 可变查询状态。
// 边界：Server Runtime Battle-local Navigation；只读共享 GridMap，可写状态绝不跨 Context。
// 输入/输出：immutable GridMap -> 可重复使用的 Node/Heap scratch、动态占位和 Battle-local 格子规则。
// 生命周期：通常与一场 Battle 相同；销毁时释放 scratch、DynamicOccupancy 和格子规则。
// 不负责：不拥有 MapRegistry，不把 GridPos 暴露给 Lua 业务，不执行 Skynet yield 或跨 Battle 状态。
#pragma once

#include "air_navigation.h"
#include "dynamic_occupancy.h"
#include "grid_map.h"
#include "nav_result.h"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <vector>

namespace flywow_navigation
{

// 该值只决定当前 Battle 中“已有其他单位的 Cell”是否允许重叠；空 Cell 始终可进入。
// kDefault 清除当前 Context 的覆盖，恢复默认的允许重叠行为。
enum class CellDynamicEntryRule : std::uint8_t
{
    kDefault = 0, // 清除本格覆盖；恢复默认的允许重叠规则。
    kAllow   = 1, // 已有其他单位时仍允许重叠进入。
    kBlock   = 2, // 禁止与其他单位重叠进入；空格仍可进入。
};

// 单次地面查询的独立上限。起点也计入，达到上限后仍允许使用已有节点。
struct GroundLimits
{
    std::uint32_t expanded = 65535; // 允许出堆的节点数，含命中目标的那一次。
    std::uint32_t nodes = 65535;    // 允许登记的不同格数，含 OPEN 和 CLOSED。
};

class NavigationContext final
{
  public:
    struct NodeScratch
    {
        std::uint64_t g_cost;           // 起点到本格的累计整数成本。
        std::int32_t cell;              // 地图格号，用于坐标转换和稳定平局排序。
        std::int32_t parent_index;      // 当前查询内的前驱下标，起点为 -1。
        std::int32_t heap_index = -1;   // OPEN 堆槽位，出堆后为 -1。
        std::int32_t next = -1;         // 同一索引桶中的上一条记录。
    };

    // 首次地面搜索才按地图格数与预算的较小值准备缓冲区。
    // map 必须非空，cellCount 必须可由 int32 node_index 表示。
    explicit NavigationContext(std::shared_ptr<const GridMap> map);

    /// 创建带独立地面、空中预算的会话。非法预算返回 INVALID_ARGUMENT，此时未分配 scratch 或登记会话。
    /// map 借用至验证通过；成功后的 Context 持有地图，调用方拥有返回的会话。
    static NavResult<std::unique_ptr<NavigationContext>>
    create(std::shared_ptr<const GridMap> map, const AirLimits &limits,
           const GroundLimits &ground = {});

    /// 转移已有会话和地图所有权；Registry 仍只登记一个有效 Context。
    NavigationContext(NavigationContext &&) noexcept = default;
    /// 注销会话；最后一个有效 Context 析构后允许替换进程 Profile 表。
    ~NavigationContext();

    /// 设置当前 Battle 对单个格子的动态重叠规则。
    /// @param grid 零基 Grid 坐标，必须位于当前地图内。
    /// @param rule block 保存禁止重叠的格；allow/default 移除该格并恢复允许重叠。
    /// @return 成功返回 true；坐标越界或规则值无效时返回对应 NavError。
    /// 规则只属于当前 Context；不修改共享 GridMap，不重新分配整张地图大小的数组。
    /// 修改规则不会移走已占位单位；后续寻路和移动检查使用新规则。
    NavResult<bool> setCellDynamicEntryRule(const GridPos &grid, CellDynamicEntryRule rule);

    /// 判断当前 Battle 在该格已有其他单位时是否允许重叠；越界返回 false。
    bool allowsDynamicEntry(const GridPos &grid) const noexcept;

    // 仅 kBlock 需要逐格查询占位，恢复最后一个格的默认规则后立即生效。
    bool hasBlockedEntryCells() const noexcept
    {
        return !blocked_entry_cells_.empty();
    }

    // 首次调用预留搜索空间。后续查询复用容量，仅 generation 回卷时清空索引。
    void beginQuery();

    // 以下搜索操作只供 GridPathfinder 在 beginQuery 后使用。格号必须属于当前地图。
    // 按格号查找未发现的节点时返回 -1，不占用预算。
    std::int32_t findQueryNode(std::int32_t cell) const noexcept;
    // 仅登记已通过通行验证的新格。超过节点预算返回 -1，不改变搜索状态。
    std::int32_t addQueryNode(std::int32_t cell, std::uint64_t cost, std::int32_t parent);
    // 下标来自本轮登记或查找的成功结果，引用只在当前查询中有效。
    NodeScratch &queryNode(std::int32_t index) noexcept
    {
        return nodes_[static_cast<std::size_t>(index)];
    }
    const GroundLimits &groundLimits() const noexcept
    {
        return ground_limits_;
    }
    // 仅计算节点、索引和堆的实际预留字节，不含分配器和动态占位。
    std::size_t groundScratchBytes() const noexcept;

    // 只读访问共享静态地图；返回 shared_ptr 引用，不转移所有权。
    const std::shared_ptr<const GridMap> &map() const noexcept
    {
        return map_;
    }

    // 返回本 Battle 私有动态占用；调用者只能在当前 Context owner 内修改。
    DynamicOccupancy &occupancy() noexcept
    {
        return occupancy_;
    }
    const DynamicOccupancy &occupancy() const noexcept
    {
        return occupancy_;
    }

    // OPEN 堆保存本次查询的紧凑下标，不直接存地图格号。
    std::vector<std::int32_t> &heapStorage() noexcept
    {
        return heap_;
    }
    const std::vector<std::int32_t> &heapStorage() const noexcept
    {
        return heap_;
    }

    // 当前查询 generation；只用于 GridPathfinder，不进入业务数据。
    std::uint32_t queryGeneration() const noexcept
    {
        return query_generation_;
    }

    // 调试/Benchmark：本次 A* 真正 Touch 的 Node 数。
    std::uint32_t visitedNodes() const noexcept
    {
        return static_cast<std::uint32_t>(nodes_.size());
    }

    /// 首次空中操作才分配状态；当前 Context 单 owner，无 I/O/yield。
    AirState       &airState();
    /// 仅在首次空中操作前调低默认保护上限；不建立第二套配置源。
    NavResult<bool> setAirLimits(const AirLimits &limits);
    /// 近似空中状态内存，不包含 allocator 开销；关闭空中时为 0。
    std::size_t     airMemoryBytes() const noexcept;

  private:
    NavigationContext(std::shared_ptr<const GridMap> map, const AirLimits &limits,
                      const GroundLimits &ground);

    struct Bucket
    {
        std::uint32_t generation = 0; // 旧查询的 head 不可解引用。
        std::int32_t head = -1;       // 链首在 nodes_ 中的下标。
    };

    // 以格号定位查询桶。仅在 beginQuery 后对合法地图格调用。
    std::size_t bucketIndex(std::int32_t cell) const noexcept;
    GroundLimits                   ground_limits_; // 构造时固定，所有地面入口共用。
    std::vector<Bucket>            buckets_;       // 地图格号到当前查询节点的索引。
    std::unique_ptr<AirState>      air_;        // 按需创建；Context 析构统一释放。
    AirLimits                      air_limits_; // 不分配资源；首次空中操作后保持不变。
    std::shared_ptr<const GridMap> map_;        // 与 MapRegistry 共享 immutable GridMap 所有权。
    DynamicOccupancy               occupancy_;  // 当前 Battle 的真实动态 footprint 占用。
    std::vector<GridPos>
        blocked_entry_cells_;         // 仅保存禁止重叠的格，按 z、x 排序；allow/default 均移除。
    std::vector<NodeScratch>  nodes_; // 只保存本轮已发现的格，堆和前驱共用其下标。
    std::vector<std::int32_t> heap_;  // Binary Heap 的 node_index 存储，本 Context 独占。
    std::uint32_t             query_generation_ = 0; // 0 保留为“从未属于任何查询”。
};

} // namespace flywow_navigation
