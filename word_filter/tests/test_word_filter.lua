--- 职责：验证 WordFilter 的公开 Lua API，并通过 Native 入口定位建库分配时的 GC 回调。
--- 由 Skynet 集成测试加载，复用测试配置提供的 Lua 和 Native 搜索路径。
local word_filter = require "flywow_word_filter"

--- 成功用例读取载荷前检查 Result；合法 false 原样返回，失败立即终止当前用例。
---@param response FlyWowResult<any> 当前被测公开入口的返回值。
---@return any value 成功载荷，包括合法 false。
local function expect_success(response)
    assert(type(response) == "table" and response.ok == true, response and response.code)
    return response.value
end

local dictionary_path = os.tmpname()
local dictionary_file = assert(io.open(dictionary_path, "wb"))
assert(dictionary_file:close())
local empty_filter = expect_success(word_filter.create_filter({file = dictionary_path}))
assert(expect_success(empty_filter:contains("SHE")) == false)

dictionary_file = assert(io.open(dictionary_path, "wb"))
assert(dictionary_file:write("\n\r\n"))
local blank_close_ok = dictionary_file:close()
assert(blank_close_ok)
local blank_filter = expect_success(word_filter.create_filter({file = dictionary_path}))
assert(expect_success(blank_filter:contains("SHE")) == false)

dictionary_file = assert(io.open(dictionary_path, "wb"))
assert(dictionary_file:write("外挂\r\nhe\n\nshe"))
assert(dictionary_file:close())
local file_filter = expect_success(word_filter.create_filter({file = dictionary_path}))
local truncated_filter = word_filter.create_filter({file = dictionary_path .. "\0ignored"})
assert(not truncated_filter.ok and truncated_filter.code == "invalid_options")
os.remove(dictionary_path)
assert(file_filter)
assert(expect_success(file_filter:contains("SHE")))
local file_matches = expect_success(file_filter:find("SHE")) -- 末行无换行，she 仍是第三个词条。
assert(#file_matches == 2 and file_matches[1].keyword_id == 3 and file_matches[2].keyword_id == 2)
local missing_filter = word_filter.create_filter({file = dictionary_path})
assert(not missing_filter.ok and missing_filter.code == "dictionary_io")

local filter = expect_success(word_filter.create_filter(
{
    keywords = {"外挂", "he", "she", "bad"}, -- 原始顺序决定公开 keyword_id。
}))

--- 普通模式：大小写/全角折叠、原文 byte 映射、重叠与相邻替换。
assert(expect_success(filter:contains("普通聊天")) == false)
assert(expect_success(filter:contains("外-挂")) == false)
assert(expect_success(filter:contains("ＢＡＤ")))
local matches = expect_success(filter:find("前外挂后"))
assert(#matches == 1 and matches[1].offset == 4 and matches[1].length == 6)
assert(expect_success(filter:replace("前外挂后")) == "前*后")
assert(expect_success(filter:replace("she", "[屏蔽]")) == "[屏蔽]")
assert(expect_success(filter:replace("badshe")) == "**")
assert(expect_success(filter:contains("x\0bad")))

--- 三个不同命中连成一个区间；尾部相邻命中单独替换，重复词仍返回各自的 ID。
local overlap_filter = expect_success(word_filter.create_filter({keywords = {"ab", "bc", "cd", "ab"}}))
local overlap_matches = expect_success(overlap_filter:find("zabcdabz")) -- 首个区间包含两个同起点同词的匹配。
assert(#overlap_matches == 6 and overlap_matches[1].keyword_id == 1 and overlap_matches[2].keyword_id == 4)
assert(expect_success(overlap_filter:replace("zabcdabz")) == "z**z")
assert(expect_success(overlap_filter:replace("zabcdabz", "")) == "zz")
assert(expect_success(overlap_filter:replace("zz")) == "zz")

--- 输入和命中数量的合法边界；NUL 由显式长度传入 Native，不当作结束符。
assert(expect_success(filter:contains(string.rep("a", 65536))) == false)
assert(expect_success(filter:contains(string.rep("bad", 4096))))

--- 过长编码、代理项、超出 Unicode 上限和截断序列均必须拒绝。
for _, invalid in ipairs({"\192\128", "\237\160\128", "\244\144\128\128", "\226\130"}) do
    local result = filter:find(invalid)
    assert(not result.ok and result.code == "invalid_utf8")
end

--- 直接验证失败 Result 的 ok 与机器码，不能把失败当成未命中。
local value = filter:find("\255")
assert(not value.ok and value.code == "invalid_utf8")
value = filter:find(string.rep("a", 65537))
assert(not value.ok and value.code == "text_limit")
value = filter:find(string.rep("bad", 4097))
assert(not value.ok and value.code == "match_limit")
value = word_filter.create_filter({keywords = {""}})
assert(not value.ok and value.code == "invalid_keyword")
value = word_filter.create_filter({keywords = {"ok", "\255"}})
assert(not value.ok and value.code == "invalid_keyword")
value = word_filter.create_filter({keywords = {[2] = "gap"}})
assert(not value.ok and value.code == "invalid_keyword")
value = filter:replace("bad", "\255")
assert(not value.ok and value.code == "invalid_replacement")
assert(expect_success(expect_success(word_filter.create_filter({keywords = {}})):contains("bad")) == false)

--- compact 开关只改变输入匹配方式，跨度上限仍按原文 bytes 计算。
local compact_filter = expect_success(word_filter.create_filter(
{
    keywords = {"外挂"}, -- 验证中文原文跨度的词条。
    compact  = true, -- 输入忽略分隔符，但原文跨度仍受限。
}))
assert(expect_success(compact_filter:replace("外-挂")) == "*")
assert(expect_success(compact_filter:contains("外" .. string.rep(" ", 256) .. "挂")) == false)

--- 全长文本与大量重复长词都在公开上限内；所有候选跨度均为 257 bytes。
local long_keyword = string.rep("a", 257)
local long_keywords = {}
for index = 1, 4080 do
    long_keywords[index] = long_keyword
end
local long_filter = expect_success(word_filter.create_filter({keywords = long_keywords, compact = true}))
local max_text = string.rep("a", 65536)
assert(expect_success(long_filter:contains(max_text)) == false)
assert(#expect_success(long_filter:find(max_text)) == 0)

--- 同一节点的长候选被跳过，较短后缀仍然按原文位置返回。
local suffix_filter = expect_success(word_filter.create_filter({keywords = {long_keyword, "a"}, compact = true}))
local suffix_matches = expect_success(suffix_filter:find(long_keyword))
assert(#suffix_matches == 257 and suffix_matches[257].keyword_id == 2 and suffix_matches[257].offset == 257)

--- 在外层 find 调用范围内重入同一过滤器；不声明回调精确发生在结果建表阶段。
local outer_text = string.rep("bad", 4096)
local nested_matches
local in_outer_find = false
local reentered = false
collectgarbage("collect")
collectgarbage("stop")
local finalizer_meta =
{
    -- 记录回调实际发生的阶段及查询结果；断言留在外层，避免 GC 吞掉错误。
    __gc = function() -- 外层 find 期间，在同一词库上发起内层查询。
        if in_outer_find and not reentered then
            reentered = true
            nested_matches = expect_success(filter:find("she")) -- 保存内层命中或错误，供外层断言。
        end
    end,
}
for _ = 1, 64 do
    setmetatable({}, finalizer_meta)
end
in_outer_find = true
collectgarbage("restart")
local outer_matches = expect_success(filter:find(outer_text))
in_outer_find = false
assert(reentered and nested_matches)
assert(#nested_matches == 2 and nested_matches[1].keyword_id == 3 and nested_matches[2].keyword_id == 2)
assert(#outer_matches == 4096 and outer_matches[4096].keyword_id == 4 and outer_matches[4096].offset == 12286)

--- 分代 GC 在重启后的首次分配中回收新一代对象，并运行词库修改回调。
--- 直接调用 Native，使回调落在候选 userdata 分配时，避开 Lua Wrapper 创建返回对象的分配。
local word_filter_native = require "flywow_word_filter_native"
local gc_keywords = {"bad"} -- 调用开始时只有一个合法词条，回调会插入未支持的原始键。
local dictionary_finalizer =
{
    -- 回调执行时把词库改成带有额外键的数组，建库必须按更新后的实际键校验。
    __gc = function()
        gc_keywords.unexpected = true
    end,
}
local previous_gc_mode = collectgarbage("generational") -- 保存外层测试使用的 GC 模式，建库后恢复。
collectgarbage("stop")
setmetatable({}, dictionary_finalizer)
collectgarbage("restart")
local gc_filter = word_filter_native.create_filter(gc_keywords, false)
collectgarbage(previous_gc_mode)
assert(gc_keywords.unexpected == true, "建库分配期间应触发 GC 回调")
assert(not gc_filter.ok and gc_filter.code == "invalid_keyword", "建库必须拒绝 GC 回调插入的额外键")

--- 临时创建的过滤对象在失去引用后由 GC 清理。
for _ = 1, 100 do
    assert(expect_success(expect_success(word_filter.create_filter({keywords = {"bad"}})):contains("BAD")))
end
collectgarbage("collect")

--- 16384 词上限的下一项，以及单词 4096 bytes 上限的下一 byte。
local too_many_keywords = {}
for index = 1, 16385 do
    too_many_keywords[index] = "a"
end
value = word_filter.create_filter({keywords = too_many_keywords})
assert(not value.ok and value.code == "dictionary_limit")
expect_success(word_filter.create_filter({keywords = {string.rep("a", 4096)}}))
value = word_filter.create_filter({keywords = {string.rep("a", 4097)}})
assert(not value.ok and value.code == "dictionary_limit")

--- 重复长词不增加很多节点，但会超过原词库 1 MiB 总字节上限。
local oversized_dictionary = {}
for index = 1, 257 do
    oversized_dictionary[index] = string.rep("a", 4096)
end
value = word_filter.create_filter({keywords = oversized_dictionary})
assert(not value.ok and value.code == "dictionary_limit")

--- 16000 个短后缀复制到长词节点，专门触发后缀输出项上限。
local dense_suffixes = {}
for index = 1, 16000 do
    dense_suffixes[index] = "a"
end
dense_suffixes[16001] = string.rep("a", 1000)
value = word_filter.create_filter({keywords = dense_suffixes})
assert(not value.ok and value.code == "dictionary_limit")

--- 不同前缀的长词在 1 MiB 以内，却需要超过 262144 个 trie 节点。
local many_node_keywords = {}
for index = 1, 70 do
    many_node_keywords[index] = tostring(index) .. string.rep("x", 4090)
end
value = word_filter.create_filter({keywords = many_node_keywords})
assert(not value.ok and value.code == "dictionary_limit")
collectgarbage("collect")
print("FLYWOW_WORD_FILTER_LUA_OK")

--- 所有公开入口均只有一个 Result 返回值；Native 错误和正常 false 不混淆。
local created_result = word_filter.create_filter({keywords = {"bad", "ad"}})
assert(created_result.ok and select("#", word_filter.create_filter({keywords = {}})) == 1)
local public_filter = created_result.value
local absent_result = public_filter:contains("clean")
assert(absent_result.ok and absent_result.value == false and absent_result.code == nil)
for _, method in ipairs({"find", "contains", "replace"}) do
    local failed = public_filter[method](public_filter, "bad" .. string.char(255))
    assert(not failed.ok and failed.code == "invalid_utf8" and failed.value == nil)
    failed = public_filter[method](public_filter, string.rep("bad", 4097))
    assert(not failed.ok and failed.code == "match_limit")
end
local native_created = word_filter_native.create_filter({"bad"}, false)
assert(native_created.ok)
local native_replaced = word_filter_native.replace(native_created.value, "bad", "*")
assert(native_replaced.ok and native_replaced.value == "*")
for _, replacement in ipairs({string.char(255), string.rep("x", 257), false}) do
    local failed = word_filter_native.replace(native_created.value, "bad", replacement)
    assert(not failed.ok and failed.code == "invalid_replacement")
end
assert(not word_filter_native.find(false, "bad").ok)
assert(public_filter:replace("bad\0bad", "").value == "\0")
assert(public_filter:replace("bad", string.rep("x", 256)).value == string.rep("x", 256))
-- 在恢复 GC 前准备外层输入；不把参数构造触发的 finalizer 当成 Native 重入。
-- 此用例验证 Native 调用范围内的重入，不声称精确命中字符串导出阶段。
local replacement_input = string.rep("bad", 2048)
local replacement_expected = string.rep("外", 2048)
local nested_replace
local inside_replace = false
local reentered_native = false
collectgarbage("collect")
collectgarbage("stop")
local replace_finalizer =
{
    -- 只有实际处于外层 Native replace 帧时才记录重入结果。
    __gc = function()
        if not inside_replace or reentered_native then
            return
        end

        -- 在 finalizer 的调用栈中寻找公开 Native 入口，排除 Wrapper 自身分配阶段。
        local level = 2 -- 跳过当前 finalizer 帧，从其调用者开始查找。
        while true do
            local frame = debug.getinfo(level, "f") -- 当前活动帧的函数身份，栈结束时为 nil。
            if not frame then
                break
            end
            if frame.func == word_filter_native.replace then
                reentered_native = true
                nested_replace = public_filter:replace("bad", "内")
                break
            end
            level = level + 1
        end
    end,
}
for _ = 1, 64 do
    setmetatable({}, replace_finalizer)
end
inside_replace = true
collectgarbage("restart")
local outer_replace = public_filter:replace(replacement_input, "外")
inside_replace = false
assert(outer_replace.ok and outer_replace.value == replacement_expected)
assert(reentered_native and nested_replace and nested_replace.ok and nested_replace.value == "内")
print("FLYWOW_WORD_FILTER_RESULT_OK")

local native_owner = native_created.value
assert(native_owner:contains("clean").value == false)
assert(native_owner:replace("bad", "*").value == "*")
local invalid_tail = string.rep("bad", 4097) .. string.char(255)
assert(public_filter:contains(invalid_tail).code == "invalid_utf8")
assert(public_filter:replace(invalid_tail).code == "invalid_utf8")
