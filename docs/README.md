# FlyWow 文档入口

## 已交付模块

| 模块 | 概览与公开合同 | 完整接入步骤 | 可运行 Sample |
| --- | --- | --- | --- |
| Gateway | [模块说明](gateway/README.md) | [Server、Unity与H5接入](gateway/接入指南.md) | [握手与请求往返](../gateway/sample/README.md) |
| Logger | [接入与运维](logger/README.md) | [首次接入与验证](logger/README.md#源码构建与首次接入) | [日志与刷新](../logger/sample/README.md) |
| Navigation | [模块说明](../navigation/README.md) | [地图及 Server 接入](../navigation/导航接入指南.md) | [地图查询主流程](../navigation/sample/README.md) |
| WordFilter | [接口与接入](word_filter/README.md) | [构建和最小调用](word_filter/README.md#构建与加载) | [匹配与替换](../word_filter/sample/README.md) |
| Lua Binding | [模块入口](lua-binding/README.md) | [C++ Native 接入](../lua-binding/使用说明.md) | [读写 Lua Table](../lua-binding/sample/README.md) |
| HotUpgrade | [热更接入](hotupgrade/README.md) | [启动与登记](hotupgrade/README.md#启动与登记) | [PlayerService V1 到 V2](../hotupgrade/sample/README.md) |

其他模块按真实实现、调用者和验证进入框架；候选方向见[路线](路线图.md)，不把规划当作已交付模块。每个已交付模块必须满足[详细文档门槛](模块标准.md#7-文档要求)。

## 工程规则

面向 MMO 或 SLG 接入时，先按[架构分工](架构说明.md)定位框架与宿主职责，再按[多人游戏服务端专项规范](../.agents/skills/skynet-flywow-coding-standard/references/多人游戏服务端.md)选择会话、战斗、世界时间、持久化或容量场景。

- [模块准入与完成标准](模块标准.md)
- [商业项目接入原则](采用指南.md)
- [架构](架构说明.md)
- [质量门禁](质量门禁.md)
- [版本与兼容](版本管理.md)
- [工程决策](工程决策.md)

首次接入直接阅读对应模块的接入指南；专项合同用于查阅精确协议与接口。

## 工程任务入口

- [全局边界与 Skill 路由](../AGENTS.md)：任务授权、框架边界和按需读取。
- [工程工作流](../.agents/skills/flywow-engineering-workflow/SKILL.md)：设计、实施、审计、调试及规范维护。
- [编码规范](../.agents/skills/skynet-flywow-coding-standard/SKILL.md)：代码合同、中文注释与语言专项规范。
- [源码教学](../.agents/skills/source-based-practical-teaching/SKILL.md)：完整课程、续写、局部讲解与教程修订。

## 历史记录

[旧升级包说明](规范体系升级说明.md)、[升级审计](规范体系升级审计报告.md)和[当次验收](规范体系收口验收.md)只记录各自基线。当前能力和验证结果按对应版本重新核对。
