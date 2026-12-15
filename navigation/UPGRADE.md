# 目录迁移、兼容与回滚

本次是尚未发布的开发迁移。提交和发布前，宿主用显式 `FLYWOW_ROOT` 指向开发源；不把旧 submodule gitlink 当成已经支持新布局的正式版本。

| 旧入口 | 新入口 |
| --- | --- |
| FlyWow `lualib/...` | `gateway/lualib/...` |
| FlyWow `service/flywow_gateway.lua` 或 `gateway/service/flywow_gateway.lua` | `gateway/service/flywow_gateway.lua` |
| `native/gateway_crypto` | `gateway/native/gateway_crypto.cpp` |
| `clients/unity` / `clients/h5` | `gateway/clients/unity` / `gateway/clients/h5` |
| Gateway registry 生成工具 | `gateway/tools/generate_gateway_registry.py` |
| Gateway crypto 构建脚本 | `scripts/build_flywow.sh` |
| 宿主 Navigation Native 源码 | `navigation/native` |
| 宿主 `native/lua_battle_nav` 源码 | `navigation/native/navigation_binding.cpp` |
| `require "battle_nav"` | `require "flywow_navigation"` |
| `battle_nav.so` / `luaopen_battle_nav` | `flywow_navigation_native.so` / `luaopen_flywow_navigation_native` |
| Unity `BattleMap*` 通用组件 | `FlyWow.Navigation.NavigationMap*`，原脚本 GUID 保留 |

宿主旧 Native make 入口可以保留为薄适配器；它们委托 FlyWow 构建，不保留第二份算法。UPM 包、Native 模块、Lua 调用方和相对搜索路径必须成套更新。已有 Scene 保留参数；课程 SceneBuilder 要显式设置课程 ID/原点，不能依赖通用包默认值。

Gateway 采用宿主已验证的当前合同：Envelope 只有 version/command/body，CommandId 生成 registry，双向 `send_data`，`close` 控制消息。早期 sibling 开发版本的 `gateway_dispatch/gateway_response`、request_id、rpc 生成规则以及 endpoint helper 不再与现行实现混放。该兼容变化由 D011 记录，旧消费者需按 Gateway 接入指南迁移双方协议，不能只更换目录。

BMAP V1 内容保持兼容，Manifest 新增空间与 SHA-256 是发布门禁要求。已有 BMAP 可保持字节不变，用完整文件计算 SHA-256 并补齐清单，然后验证；不要虚构 hash。正式发布仍需锁定 map_id/map_version/hash。

回滚使用原框架提交、原宿主 Adapter、原 Unity 文件/包和原协议产物的完整组合。地图格式未改变，可使用已验证的旧 BMAP。不要让新 Lua 加载旧 `.so`，不要同时安装旧脚本和保留同 GUID 的新 Package。发布后再同步固定 submodule 提交；本迁移不自动 commit、push 或发布 Release。


## 单位接近范围与部分路径

find_path_to_range(unit_id, start, target, range_mm, unit_instance_id[, allow_partial])
是通用导航范围查询；range_mm 不是 Battle 攻击距离。

find_path_to_unit_range(mover_unit_id, start_world, target_unit_id, target_world,
mover_unit_instance_id[, allow_partial]) 使用双方当前 NavigationProfile 半径限定可接近中心距：
下界为 r_mover+r_target，上界额外容纳 ceil(sqrt(2)*cell_size_mm) 的 Grid 离散误差。
不再传入任何 edge/attack range。Battle 自己按 UnitProfile.combat.attack_range_mm
执行中心距攻击判定；UnitProfile 不传入 Navigation Native。

成功结果可调用 `path:status()`：`reached` 表示终点满足查询目标；`partial` 表示
搜索耗尽后返回最接近目标中心的可达合法格（单位查询排除体型内部）。距离相同按
最低已走成本、稳定格子索引选择。默认关闭；非法参数、越界、非法起点不会转为成功。
没有更接近目标的实际移动仍返回 NO_PATH。精确终点不可站立时默认返回
END_NOT_NAVIGABLE；开启 partial 后继续搜索。查询状态与 advance_path 的执行状态独立。
单位接近 Lua API 已移除 edge_range_mm 参数，所有仓库调用点与签名同步更新；C++ 使用者需重新编译。

## NAV 最小化收口的合同变化

`load_navigation_profiles` 不再允许在活跃 Context 存在时替换配置，失败返回 `PROFILES_IN_USE`，旧表和占位保持不变。启动时先加载导航表再创建会话；运行期如需换表，宿主先结束并关闭/回收本进程全部 Context（包括纯空中会话），再发布新表、创建新会话。独立 Path 不占用此门禁；地图替换仍保留旧 Context 的地图快照。

普通参数、越界、碰撞和配置容量失败的处理保持不变。`bad_alloc` 不再作为 `CAPACITY_EXCEEDED` 业务错误交付，也不承诺 OOM 后恢复占位或继续运行；统一 LuaBinding 异常边界仍保留。C++ 使用者须重新编译，Lua 与 Native 应成套更新；BMAP/AIRN 字节格式不变。

## Lua 返回合同统一为 FlyWowResult

全部模块函数、Context 与 Path 方法改为单个 FlyWowResult。旧的 `local value, err = api(...)` 改为先保存 result、判断 result.ok，再读取 result.value 或 result.code/message。Context.close 成功返回 FlyWowResult<nil>。空中推进失败的最后提交位置由 error.position 移到 result.details.position；不得丢弃该位置或假定失败没有副作用。

Native C++ 的 NavResult、资产格式、错误码、成功载荷和生命周期保持原义。Lua 宿主、样例、类型与测试须同步升级，不保留旧返回格式适配器。

## 地面搜索预算与稀疏占位

原有 Lua 一参数、二参数调用可继续使用。第三个参数可单独降低地面 expanded 和 nodes，详见 [公开合同](CONTRACT.md)。旧调用也受默认上限约束，长距离或大面积不可达查询可能提前返回 SEARCH_BUDGET_EXCEEDED。接入方应保留错误码，不能记录为地形无路或部分成功。

C++ 会话布局及搜索缓冲接口已变化。重新构建 Native 模块和链接该库的宿主，使用 NavigationContext::create(map, air, ground) 传入预算。堆和前驱使用单次查询内下标，不能再按地图格号访问节点。回滚时成套恢复模块、Lua 声明和依赖新参数的调用方，并重建会话，地图资产无需重烘焙。

## 地面范围查询改用 A*

通用范围和单位接近查询由 Dijkstra 改为带外接方框估计的 A*。接口、资产、目标距离和错误码不变。搜索顺序变化会影响预算是否耗尽、等成本路线和路点。依赖逐帧重算的宿主应固定 Native 版本，升级时不要在同一场战斗中混用两个版本。回滚时恢复原 Native 模块并重建会话。
