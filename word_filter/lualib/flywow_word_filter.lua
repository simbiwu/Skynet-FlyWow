--- 职责：宿主通过此入口创建 UTF-8 词库，查询命中或替换文本；聊天处置由业务决定。
--- 查询同步、无 I/O、无 yield；创建 file 词库时会同步读取文件。对象和返回数据属于当前 Lua State。
--- Native 来源 word_filter/native/；构建：bash scripts/build_flywow.sh SKYNET_ROOT word_filter。
--- package.path 加载本文件，package.cpath 加载 build/native/flywow_word_filter_native.so。
local word_filter_native = require "flywow_word_filter_native"
local result = require "flywow_result"

local MAX_DICTIONARY_FILE_BYTES = 2097152
local M = {}

---@alias FlyWowWordFilterError
---| '"invalid_options"' # 选项类型错误或存在未知字段
---| '"invalid_keyword"' # 词库不连续、词类型错误、空词或非法 UTF-8
---| '"invalid_text"' # 查询输入不是字符串
---| '"invalid_utf8"' # 查询文本存在非法 UTF-8，未返回部分结果
---| '"invalid_replacement"' # 替换文本类型、编码或长度不合法
---| '"dictionary_io"' # 外部词库无法打开或读取
---| '"dictionary_limit"' # 词数、词长度、总字节、节点或后缀输出超限
---| '"text_limit"' # 输入文本超过固定字节上限
---| '"match_limit"' # 命中项数超过固定上限，未返回部分结果
---| '"internal_error"' # Native 遇到未识别异常

---@class FlyWowWordFilterMatch
---@field keyword_id integer 宿主词库的 1-based 数组索引，重复词保留独立 ID
---@field offset integer 原文的 1-based byte 起点，可直接交给 string.sub
---@field length integer 原文字节跨度；compact 时包含中间被忽略的分隔符

---@class FlyWowWordFilterConfig
---@field keywords? string[] 宿主提供的连续数组，创建时构建词库；空词库合法
---@field file? string UTF-8 外部词库路径；每行一个词，空行忽略；与 keywords 二选一
---@field compact? boolean 默认 false；true 时忽略固定类别分隔符，可能增加误报

---@class FlyWowWordFilter
---@field private native_handle userdata 当前 Lua State 独占的 Native owner，GC 释放词库
local Filter = {}
Filter.__index = Filter

--- 从内存数组或 UTF-8 外部文本文件创建只读词库；文件每行一个词，空行忽略。
--- 统一做 ASCII 小写、全角 ASCII 折叠和开头 BOM 去除。
--- 原词库在成功创建后可由宿主修改，不影响此对象；更新词库需创建新对象。
--- 容量和编码失败返回 FlyWowResult；Lua 分配错误仍遵循 Lua 自身异常语义。
---@param word_filter_config FlyWowWordFilterConfig 宿主提供的词库来源；从 keywords 数组或 file 路径读取，并按 compact 选项构建 Native 词库。
---@return FlyWowResult<FlyWowWordFilter> result 成功载荷为只读过滤器；失败包含稳定 code。
function M.create_filter(word_filter_config)
    if type(word_filter_config) ~= "table" then
        return result.failure("invalid_options")
    end

    -- 用原始键检查选项，避免 __pairs 隐藏未支持的字段。
    for key in next, word_filter_config do
        if key ~= "keywords" and key ~= "file" and key ~= "compact" then
            return result.failure("invalid_options")
        end
    end

    -- 保留配置字段的 Lua 索引语义，只读取一次，使校验值和实际使用值相同。
    local keywords = word_filter_config.keywords -- 内存词库；若配置文件则在读取后填充。
    local dictionary_path = word_filter_config.file -- 词库文件路径，与内存词库二选一。
    local compact = word_filter_config.compact -- 是否启用查询时的分隔码点过滤。
    if (keywords ~= nil and type(keywords) ~= "table")
        or (dictionary_path ~= nil and (type(dictionary_path) ~= "string" or dictionary_path:find("\0", 1, true)))
        or (compact ~= nil and type(compact) ~= "boolean")
        or (keywords == nil) == (dictionary_path == nil) then
        return result.failure("invalid_options")
    end

    -- 文件词库转换为内存数组，与直接传入的数组共用 Native 构建。
    if dictionary_path ~= nil then
        local file = io.open(dictionary_path, "rb") -- 当前函数负责读取并关闭的文件。
        if not file then
            return result.failure("dictionary_io")
        end
        -- 定长读取在正常 EOF 返回 nil，在 I/O 失败时另外返回诊断。
        local content, read_error = file:read(MAX_DICTIONARY_FILE_BYTES + 1)
        local close_ok = file:close() -- 关闭失败仍按词库 I/O 故障处理。
        if read_error or not close_ok then
            return result.failure("dictionary_io")
        end
        -- 零字节文件和仅含空行的文件都生成空词库。
        content = content or ""
        if #content > MAX_DICTIONARY_FILE_BYTES then
            return result.failure("dictionary_limit")
        end
        keywords = {}
        -- 直接匹配非空行，既能读取无换行的末行，也无需复制整份文件补换行。
        for keyword in content:gmatch("[^\n]+") do -- 逐行取原始词条，接下来去掉行尾 CR。
            if keyword:sub(-1) == "\r" then
                keyword = keyword:sub(1, -2)
            end
            if #keyword > 0 then
                keywords[#keywords + 1] = keyword
            end
        end
    end

    -- Native 校验词库原始键和每项字符串。构建成功后，输入数组不再参与查询。
    local created = word_filter_native.create_filter(keywords, compact == true) -- Native 已使用统一结果合同。
    if not created.ok then
        return created
    end

    return result.success(setmetatable(
    {
        native_handle = created.value, -- 当前 Filter 持有的只读词库，由 userdata 回收释放。
    }, Filter))
end

--- 返回全部命中，包括重叠项；按原文 byte 起点、词库 ID 排序，结果归调用者所有。
--- 文本最多 65536 bytes、命中最多 4096 项；失败返回 FlyWowResult，不返回部分结果。
---@param text string 原文，允许内嵌 NUL；不能包含非法 UTF-8
---@return FlyWowResult<FlyWowWordFilterMatch[]> result 成功载荷为已排序命中数组；失败不返回部分结果。
function Filter:find(text)
    return word_filter_native.find(self.native_handle, text)
end

--- 检测是否命中；成功载荷 false 只表示未命中，ok=false 表示失败，业务必须区分。
--- 校验完整文本并统计有效命中，不构造或排序命中数组。
---@param text string 待检查的 UTF-8 原文；允许内嵌 NUL，长度和编码限制与 find 相同。
---@return FlyWowResult<boolean> result 成功 value 为命中与否，失败用 ok=false 和 code 表示。
function Filter:contains(text)
    return word_filter_native.contains(self.native_handle, text)
end

--- 合并重叠命中后，每个合并区间替换一次；原文保持不变，新文本归调用者所有。
--- 默认 replacement="*"；相邻但不重叠的命中分别替换，失败返回 FlyWowResult。
---@param text string 需要过滤的 UTF-8 原文；允许内嵌 NUL，长度和编码限制与 find 相同。
---@param replacement? string 每个合并命中区间写入的替换文本；缺省为星号，允许空串，最多 256 bytes。
---@return FlyWowResult<string> result 成功 value 为替换结果，失败包含稳定 code。
function Filter:replace(text, replacement)
    if replacement == nil then
        replacement = "*"
    end

    -- replacement 的类型、长度和 UTF-8 由 Native 唯一边界校验。
    -- Native 直接排序、合并并生成字符串，不再创建 Lua 命中数组或片段表。
    return word_filter_native.replace(self.native_handle, text, replacement)
end

return M
