# WordFilter 运行示例

示例在真实 Skynet Lua State 中通过公开 API 从内存关键词创建过滤器，执行未命中查询、命中定位和文本替换，并检查实际返回值。

从 FlyWow 根目录执行：bash word_filter/sample/run_word_filter_sample.sh ../skynet

脚本按传入的 Skynet 路径增量构建 Native 模块；skynet_config.lua 提供 Skynet 搜索路径，word_filter_sample.lua 展示从创建到查询的完整主流程。

公开入口统一返回 FlyWowResult：先检查 ok，成功读取 value，失败读取 code。创建、查询及替换都使用同一合同；common/lualib 已加入示例搜索路径。Native 与 Lua 调用方需共同升级后重启。
