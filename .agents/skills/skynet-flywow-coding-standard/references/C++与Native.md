# C++、Native 与 Lua Binding

涉及 Native 实现、跨语言数据、对象生命周期、ABI 或多线程时读取。依赖固定到宿主实际版本，遵守 C++17 和现有构建目标；不静默升级标准或链接另一套系统 Lua。

## 资源与所有权

- 明确 owned、borrowed 和 shared 的边界。返回指针、引用、视图或 Lua 字符串地址时说明有效期；容器重分配、对象替换、State 关闭和回调返回都可能结束借用。
- C++ 独占资源优先使用已有 RAII 类型；移动后原对象不再承担释放责任。共享指针只保护生命周期，不自动使对象可变操作线程安全。
- 分配与释放使用匹配的 allocator、模块和接口；不得混用 Skynet allocator、系统 free/delete 或 Lua 管理的 userdata 存储。涉及 DSO 时核对现有符号与链接策略，不复制 allocator 实现到任意消费者。
- 初始化失败只清理已经取得的资源；发布到 registry 或调用者前完成必要校验。失败后输出值和已有对象保持什么状态必须明确，不把部分构造当成完整实例。

## Lua 栈、引用与跳转

优先使用现有 LuaBinding/LuaTable/NativeData 的公开入口，领域模块不再各自实现一套栈与 userdata 管理。扩展前核对 lua-binding/使用说明.md 和真实实现。

- 入口、正常返回和失败返回分别说明栈形态与返回值数；使用负索引前核对后续 push/pop 是否改变其含义，必要时使用稳定索引。
- 读取普通数据时明确 raw 访问还是允许元方法；不能把可能调用用户代码、抛错或重入的操作当成普通字段读取。
- LuaTable 和 registry 引用归所属 State/Binding 管理；不跨 State 使用，不超出约定回调或 yield 边界。把表交给 Lua 后，释放 C++ 句柄引用不等于销毁 Lua 仍持有的表。
- Lua longjmp 不等于 C++ 异常展开。核对具体 API 可能跳转的路径，避免非 OOM 错误跨过必须析构的 C++ 自动对象。C++ exception 不能穿过 Lua/C ABI；沿既有注册入口处理，不为每个业务函数再加一层 catch。
- OOM 按 AGENTS 交由运行时处理，不要求回滚或继续运行；不能以此删除正常参数错误、回调异常或资源释放的必要处理。

## Userdata 的完整生命周期

核对分配存储、设置类型、构造对象、发布借用指针、显式 close 和 GC 的顺序。构造未完成时不能析构未构造对象；显式 close 和 GC 的责任必须兼容，Lua 管理的内存不能直接 delete。

类型核验不能只相信裸地址或字符串名称；按现有元表和类型合同识别对象。重复 GC、错误类型、已关闭对象的可达性由公开入口和 Lua 行为核查，不凭 Sample 未触发就删掉保护。GC 与析构路径不能依赖业务协程 yield，也不能抛出越过 ABI 的异常。

栈、引用、closure/upvalue、placement-new 与 GC 的详细中文解释放在封装所属实现；消费者解释其业务所有权和失败状态，不重复整套 Lua 教程。

## 数据转换与数值正确性

- 先验证类型、范围和精度，再转换；数字字符串、浮点整数、有符号/无符号、NaN/Inf 是否接受由接口明确规定，不依赖隐式强转。
- 长度、数量、偏移和乘积在分配或指针运算之前验证，检查的是计算是否可表示及缓冲是否足够，不能等溢出后再比较。
- Lua integer、C++ 固定宽度整数与客户端 number 的可表示范围分别核对；大整数需要既有字符串或字节合同，不擅自改成有损浮点。
- 字符串按显式长度处理；文本编码与任意 bytes 区分。含 NUL 的数据不能被 strlen 意外截断。
- 二进制格式逐字段读取，禁止通过 struct cast 假定主机字节序、填充或对齐等于文件布局。协议和资产规则见 配置协议与资产.md。

## 并发与发布

- 多个 Service 可并行进入同一 DSO；可变全局状态必须有明确同步或按 owner 隔离，不把 Lua State 隔离当成 Native 隔离。
- 单 owner Context 不机械加锁；共享 registry 的访问锁与不可变对象的查询生命周期分别说明。不能持锁调用未知 Lua 回调、等待 RPC 或做长时间文件 I/O。
- 需要原子替换的共享对象先完整构建和校验，再在必要同步边界发布；旧消费者持有旧版本时说明其有效期。shared_ptr 的替换不能代替修改对象内部数据所需的同步。
- 不因“优化”删除真实同步；也不因使用 mutex 就认定无死锁，检查锁顺序、回调重入和等待关系。

## 返回、构建与验证

C++ 内部领域 API 可使用 NavResult 等既有类型。Lua 可见的 FlyWow 自有业务 API 按 Lua与Skynet.md 的统一结果规范审查；Native 实现不是例外。Binding 机制当前返回什么，与业务 API 应向消费者承诺什么分开判断。

使用目标级 include、compile definitions 和链接依赖；PUBLIC/PRIVATE 由消费者是否需要决定。对外头文件和静态核心不引入无关 Skynet 或业务依赖。Lua Module 使用匹配的宿主头文件、运行时和 allocator；Linux .so 与 Windows 核心构建是不同证据。

验证覆盖严格转换、失败时输出/栈、userdata 生命周期、异常边界与直接消费者。实际涉及共享状态时验证并发和旧快照存活；Sanitizer/Benchmark 按问题选择，记录工具链、依赖和运行条件，不以编译成功代替 ABI 加载。

核查入口（仓库根相对路径）：lua-binding/lua_binding.h、lua-binding/lua_binding.cpp、navigation/native/map_registry.cpp、navigation/native/navigation_context.h、navigation/native/CMakeLists.txt。
