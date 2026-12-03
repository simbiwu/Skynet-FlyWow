---@meta

--- Navigation 入口、样例和测试共同引用的坐标及错误合同。

---@class FlyWowNavigationPosition
---@field x_mm integer 世界 X，整数毫米；调用方持有的纯数据。
---@field y_mm integer 世界高度 Y，整数毫米；地面移动由地图归一化，空中由调用方指定。
---@field z_mm integer 世界 Z，整数毫米；不是 Grid 下标。

---@class FlyWowNavigationErrorDetails
---@field position? FlyWowNavigationPosition 空中推进失败时的最后提交位置，位于失败结果 details 中。

---@class FlyWowNavigationFailure:FlyWowFailure
---@field details? FlyWowNavigationErrorDetails 推进失败的部分提交诊断；普通参数错误可无此字段。

---@alias FlyWowNavigationResult<T> FlyWowSuccess<T>|FlyWowNavigationFailure
