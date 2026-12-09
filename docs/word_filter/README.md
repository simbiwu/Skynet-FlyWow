# WordFilter 接入

最小匹配与替换流程见 [WordFilter Sample](../../word_filter/sample/README.md)。

本模块按宿主词库匹配 UTF-8 文本，可用于聊天、角色名或公会名。
复用 FCLib 的 FCKeywordFilter.cpp/.h 中 AC 自动机、UTF-8 解码、归一化、
compact 及原文 byte 映射算法；移除 FCLib 类型/导出宏及文件配置解析依赖。
不提供聊天 Service、业务禁用词库、拼音/谐音识别或自动更新。

## 构建与加载

固定使用 C++17、CMake/Linux/WSL2、Skynet v1.8.0 自带 Lua 5.4.7。
在 FlyWow 根目录运行：

~~~bash
bash scripts/build_flywow.sh /path/to/skynet word_filter
~~~

宿主统一构建入口仍为 server/scripts/linux/run_server.sh build。
中间目录 build/cmake/word_filter/，产物 build/native/flywow_word_filter_native.so。
构建会执行 C++ 与 Lua 测试；单独复测：

~~~bash
ctest --test-dir build/cmake/word_filter --output-on-failure
~~~

使用模块的 Skynet 进程配置在既有 lua_path、lua_cpath 中追加以下路径，
基准为 server/ 工作目录（保留原有其它模块路径）：

~~~lua
-- lua_path 追加：
-- ./third_party/skynet-flywow/common/lualib/?.lua;
-- ./third_party/skynet-flywow/word_filter/lualib/?.lua;
-- lua_cpath 追加：
-- ./third_party/skynet-flywow/build/native/?.so;
~~~

Wrapper flywow_word_filter.lua 加载 flywow_word_filter_native.so。
无需独立 Service，不改 Gateway/Battle 配置或业务协议。

## 最小调用

在聊天业务 Service 的普通 Lua 代码中调用：

~~~lua
local word_filter = require "flywow_word_filter"
local created = word_filter.create_filter({file = "config/word_filter.txt", compact = false})
assert(created.ok, created.code)
local filter = created.value -- 当前 Service 复用此对象，避免按消息建库。
local checked = filter:contains("这里有外挂")
assert(checked.ok, checked.code)
assert(checked.value == true)
local replaced = filter:replace("这里有外挂", "*")
assert(replaced.ok, replaced.code)
assert(replaced.value == "这里有*")
~~~

以上示例只演示调用。业务自行决定命中后的拒绝、替换及错误处理。
词库可以由宿主传入连续字符串数组，也可以由模块读取 `file` 指定的 UTF-8 文本文件；
文件每行一个词，空行忽略，CRLF 的 `CR` 会被去除。对象由当前 Lua State 独占、GC 释放；
词库创建后只读，更新时创建新对象，再由业务替换引用。
查询调用同步、无 I/O、无 yield，会分配内存。contains 只统计有效命中；创建外部词库时会同步读取指定文件。

## API 与参数

- create_filter({keywords=连续字符串数组, compact=false})：返回 FlyWowResult<FlyWowWordFilter>。
  也可使用 `create_filter({file="词库路径", compact=false})`；路径含 NUL 时返回 `invalid_options`。`keywords` 与 `file` 不能同时提供。
  关键词 ID 为词库数组的 1-based 索引。空词库（含零字节文件）合法；空关键词非法；
  重复词保留各自 ID。未知原始键会被拒绝，已知字段按 Lua 索引语义各读取一次。
- filter:find(text)：返回 FlyWowResult<FlyWowWordFilterMatch[]>。每项 keyword_id、offset、length；
  offset 为原文 1-based byte 索引，length 为原文字节数。返回全部重叠项，
  按 offset、keyword_id 排序。
- filter:contains(text)：返回 FlyWowResult<boolean>；成功 value 为 true/false，限制与 find 相同。
- filter:replace(text, replacement="*")：返回 FlyWowResult<string>；成功 value 为新字符串；
  重叠命中合并，每个合并区间替换一次，相邻但不重叠区间分别替换。
  replacement 允许空串，必须为合法 UTF-8、最多 256 bytes。

默认对词库和文本统一做 ASCII 小写、全角 ASCII 折叠和开头 UTF-8 BOM 去除；
没有完整 Unicode 大小写折叠、简繁转换或英文单词边界规则。
text 允许内嵌 NUL；非法 UTF-8 拒绝，不返回部分结果。

compact=true 复用旧算法，删除空白/控制字符、ASCII 标点及常见零宽字符，
原文映射包含中间被忽略部分。超过原文 256 bytes 的候选会被淘汰，不计入命中上限。
可能将正常分隔内容连成关键词，因此默认关闭；不是完整防绕过能力。
词库按普通归一化构建，compact 用于输入文本；词库应提供连续关键词，
包含分隔符的词仍建议使用普通模式。

固定资源边界：最多 16384 词、每词 4096 bytes、词库原文总计 1 MiB、
262144 trie 节点、构建后的后缀输出总计 1048576 项；
外部词库文件最多读取 2 MiB，超过上限直接返回 dictionary_limit；
每次文本最多 65536 bytes、命中最多 4096 项；超限失败，不截断。
错误码：invalid_options、invalid_keyword、invalid_text、invalid_utf8、
invalid_replacement、dictionary_io、dictionary_limit、text_limit、match_limit、
internal_error。直接调用 Native 时，无效或已释放的 userdata 返回 ok=false、code=INVALID_ARGUMENT。
业务先判断 result.ok，失败读取 result.code，成功读取 result.value；false 是合法成功载荷。

## 源码阅读与算法边界

先读 word_filter/lualib/flywow_word_filter.lua 的公开合同，再读
word_filter/native/word_filter.h 的内部字段与单位，最后按 word_filter.cpp 的
addKeyword → build → query 顺序查看核心。Binding 先分配候选 userdata，再连续校验词库原始键
并读取词条，避免 GC 回调改动已校验的数组。词条按数组顺序加入，ID 由该顺序得出。
Binding 调用一次 build 并仅在成功后发布 userdata，后续只读。

AC 自动机按完整 Unicode 码点建立 trie，build 用 BFS 建立 fail 链并继承后缀输出。
例如词库同时含 she/he，输入 she 会返回两项；Lua replace 合并两项的重叠区间，
输出一次替换文本。出边使用有序 vector 和二分查找，沿用 FCLib 算法，不新增搜索策略。

核心用归一化码点匹配，只输出原文 byte 区间。核心偏移从 0 开始，Lua offset 从 1 开始。
例如“前外-挂后”的 compact 命中起点为 C++ byte 3 / Lua byte 4，跨度为
3+1+3=7 bytes；替换只覆盖“外-挂”，其余原文保持不变。

词库构建完成后只读。每次 find 使用独立的 Lua userdata 持有 Native 命中缓冲，
避免建表触发的 GC 回调重入时覆盖外层结果，也避免 Lua longjmp 越过栈上 C++ 容器的析构。
contains 只计数。Lua 原文和词条仅在同步扫描或建库时借用，核心不保存字符串视图。
公开 Wrapper、Native 模块函数及 userdata 方法统一返回一个 FlyWowResult，不再公开 nil,error。Native 查询不 yield；
create_filter 的配置字段可通过 __index 提供，元方法行为由宿主决定。

## 验证与兼容

C++ 测试覆盖建库后的后缀命中及 ID、中文原文偏移、NUL、非法 UTF-8、compact 和同一只读核心的多线程查询。
Lua 测试覆盖公开接口、排序与替换、全角、文件词库与容量边界，以及建库分配期间的词库变更和
find 建表期间的 GC 重入。
Skynet 测试从 FlyWow 根目录启动两个 worker Service，验证独立 Lua State 的真实调用。
loader 和 Skynet C 模块来自 SKYNET_ROOT，WordFilter 动态库来自当前 CMake target。
已有 Skynet 可执行文件时 CTest 自动运行此项；没有时该集成边界未验证。
模块不承诺现有 FCLib C++ API 兼容；宿主通过 FlyWow Lua 入口接入。
尚未验证正式聊天流量、真实大词库容量及 Windows Native 构建。

## 本轮性能整改与兼容迁移

查询位置数组按原文字节数一次预留容量，避免逐项增长；中文和 compact 文本会有容量余量。
find 在 Native Match 数组中按 offset、keyword_id 排序，再在 Binding 作用域结束后创建预分配的 Lua 结果表。
replace 在 Native 中排序、合并重叠区间并直接生成字符串，无命中直接返回原 Lua 字符串；不再调用 Lua find 或创建片段表。
contains 仍完整校验 UTF-8、统计命中并报告 match_limit，不提前返回。
每次调用独占临时缓冲；准备阶段通过既有 Binding 将缓冲 userdata 压栈；Binding 析构后由 Lua 栈保活缓冲并直接导出，不增加 OOM 专用保护或负返回值协议。

旧 API 的 nil,error 已移除。create_filter 成功从 result.value 取过滤器；对象 find/contains/replace 和 Native 入口也统一检查 ok。
错误码保持既有语义；Native 意外异常统一使用 internal_error。Native replace 接收 owner、text、replacement 三个显式参数，Wrapper 提供默认星号。
common/lualib 必须在 lua_path 中。Wrapper、Native 和所有消费者应共同升级并重启使用该 DSO 的进程；本轮不承诺 Native 在线热替换。
词库结构及容量合同保持不变，未引入共享词库、缓存或专用过滤 Service；未测量吞吐或延迟。
