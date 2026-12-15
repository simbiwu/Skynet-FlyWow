// 职责：保存一场 Battle 的动态 footprint 事实，并提供无分配查询和可复用的提交基础能力。
// 边界：Server Runtime Battle-local Mutable State；绝不修改共享 GridMap。
// 输入/输出：NavigationAgentHandle + NavigationProfile + GridPos -> footprint 查询和事实提交。
// 生命周期：随 NavigationContext/Battle 创建和销毁；不跨 Battle 共享。
// 不负责：不决定实体是否互相阻挡；是否允许进入由业务层回调解释本对象保存的事实。
#pragma once

#include "grid_map.h"
#include "nav_result.h"
#include "navigation_agent.h"
#include "navigation_profile.h"

#include <cstddef>
#include <cstdint>
#include <limits>
#include <unordered_map>
#include <vector>

namespace flywow_navigation
{

class DynamicOccupancy final
{
  public:
    // 只为有占位的格建立记录；map 必须在本对象生命周期内保持存活。
    explicit DynamicOccupancy(const GridMap &map);

    // 返回该 Cell 是否有 handle 之外的动态实体。
    // 越界视为 blocked；这是便捷事实查询，不代表所有业务都必须采用独占规则。
    bool isBlocked(const GridPos &grid, NavigationAgentHandle ignore_handle) const noexcept;

    // 使用“任意其他实体都阻挡”的默认规则检查整个 footprint。
    // GridPathfinder 不直接调用它；业务回调可以按需复用或实现自己的规则。
    bool isFootprintBlocked(const NavigationProfile &profile, const GridPos &center,
                            NavigationAgentHandle ignore_handle) const noexcept;

    // 遍历某个 Cell 当前的所有动态实体句柄；callback 返回 false 时提前停止。
    // 不创建临时 ID vector；调用期间不得修改本 Occupancy。
    // 返回 true 表示完整遍历结束（空格也为 true）；false 表示越界或回调主动停止。
    // 回调中的 false 是“停止遍历”，只有调用者约定后才具有“阻挡”的业务意义。
    template <typename Callback> bool forEachOccupant(const GridPos &grid, Callback callback) const
    {
        if (map_.tryCell(grid) == nullptr)
        {
            return false;
        }
        const auto cell = occupants_.find(indexOf(grid));
        if (cell == occupants_.end())
            return true;
        for (const NavigationAgentHandle handle : cell->second)
        {
            if (!callback(handle))
            {
                return false;
            }
        }
        return true;
    }

    // 没有禁止重叠的格子时，只需判定整个体型是否在图内，业务回调仍由调用方执行。
    bool footprintFits(const NavigationProfile &profile, const GridPos &center) const noexcept
    {
        return footprintExtent(profile, center) >= 0;
    }

    // 根据 Agent 半径遍历保守 footprint；业务回调直接复用它，不重复计算半径覆盖范围。
    // 覆盖范围越界时直接返回 false。合法范围按行遍历，callback 返回 false 时提前停止。
    template <typename Callback>
    bool forEachFootprintCell(const NavigationProfile &profile, const GridPos &center,
                              Callback callback) const
    {
        const auto extent = footprintExtent(profile, center);
        if (extent < 0)
            return false;
        const std::int64_t cell = map_.metadata().cell_size_mm;
        // 按行扣除 Z 距离的平方，避免两个轴的平方直接相加溢出。
        const auto radius = static_cast<std::uint64_t>(footprintThreshold(profile));
        for (std::int64_t dz = -extent; dz <= extent; ++dz)
        {
            const auto z = static_cast<std::uint64_t>((dz < 0 ? -dz : dz) * cell);
            const auto remaining = radius * radius - z * z;
            for (std::int64_t dx = -extent; dx <= extent; ++dx)
            {
                const auto x = static_cast<std::uint64_t>((dx < 0 ? -dx : dx) * cell);
                if (x * x > remaining)
                {
                    continue;
                }
                const GridPos grid{static_cast<std::int32_t>(center.x + dx),
                                   static_cast<std::int32_t>(center.z + dz)};
                if (!callback(grid))
                {
                    return false;
                }
            }
        }
        return true;
    }

    // 统一处理首次进入和后续移动：没有旧记录时写入，有旧记录时先清旧再写新。
    // 业务层必须先通过 DynamicNavigationPolicy 判断目标是否允许进入。
    NavResult<bool> move(NavigationAgentHandle handle, const NavigationProfile &profile,
                         const GridPos &target);

    // 按 handle 释放当前已记录的 footprint；重复 release 安全。
    NavResult<bool> release(NavigationAgentHandle handle);

    // Debug/Test：返回第一个 occupant；多实体 Cell 应使用 forEachOccupant。
    // 越界或空 Cell 返回无效句柄。
    NavigationAgentHandle firstOccupantAt(const GridPos &grid) const noexcept;

  private:
    // 离散覆盖按格心距离判定，阈值为半径加半格，单位毫米。
    std::int64_t footprintThreshold(const NavigationProfile &profile) const noexcept
    {
        return static_cast<std::int64_t>(profile.radius_mm) + map_.metadata().cell_size_mm / 2;
    }

    // 返回轴向最大格偏移，负值表示整个体型无法放在该中心格。
    std::int64_t footprintExtent(const NavigationProfile &profile, const GridPos &center) const noexcept
    {
        const auto &map = map_.metadata();
        // 半径 300mm、格宽 500mm 时阈值为 550mm，只需检查偏移 -1..1。
        // 格心距不超过 threshold 才覆盖。轴向最远格一定在圆内，越界可直接拒绝整个范围。
        const std::int64_t extent = footprintThreshold(profile) / map.cell_size_mm;
        if (center.x < extent || center.z < extent || center.x + extent >= map.width ||
            center.z + extent >= map.height ||
            center.x + extent > std::numeric_limits<std::int32_t>::max() ||
            center.z + extent > std::numeric_limits<std::int32_t>::max())
        {
            return -1;
        }

        return extent;
    }

    struct AgentFootprint
    {
        GridPos center{}; // 同一地图上，中心格和半径唯一决定覆盖范围。
        std::int32_t radius_mm = 0;
        std::vector<GridPos>  cells;  // 该实体当前真实占用的 Cell；由本对象拥有。
    };

    // 合法 GridPos -> row-major occupants 数组下标；调用前必须已经确认在地图内。
    std::size_t indexOf(const GridPos &grid) const noexcept;

    // 从一个 Cell 删除 handle；只影响指定实体，不会误删其他实体。
    void removeHandleAt(const GridPos &grid, NavigationAgentHandle handle);

    // 向一个 Cell 添加 handle；同一实体重复添加时保持一份事实。
    void addHandleAt(const GridPos &grid, NavigationAgentHandle handle);

    const GridMap &map_; // 非 owning immutable map 引用；由 Context 保证生命周期。
    // 按格索引实体：查询时无临时数组，每个 Cell 可有多个独立句柄。
    std::unordered_map<std::size_t, std::vector<NavigationAgentHandle>> occupants_;
    // 按实体记录已提交的完整格集合，用于移动时清旧与死亡/离场时释放。
    std::unordered_map<std::uint64_t, AgentFootprint> footprints_;
    std::vector<GridPos> move_cells_; // 仅当前 Context 使用，提交后接收旧范围的存储。
};

} // namespace flywow_navigation
