-- 用公开 Lua API 演示内存词库、命中位置及文本替换。
local skynet = require "skynet"
--- 创建公开词库并打印查询命中与替换结果；任一 API 错误会由外层 xpcall 作为 Sample 失败报告。
---@return nil 结果通过 stdout 展示，不返回业务值。
local function run_word_filter_sample()
    local word_filter = require "flywow_word_filter"

    local created = word_filter.create_filter({keywords = {"外挂", "she"}}) -- 成功载荷为过滤器。
    assert(created.ok, created.code)
    local filter = created.value -- 本 Service 长期复用的只读词库。
    local checked = filter:contains("普通聊天") -- 先核对调用成功，再判断正常未命中。
    assert(checked.ok and checked.value == false)
    local found = filter:find("前外挂后") -- 查询先检查 ok，再读取命中数组。
    assert(found.ok, found.code)
    local matches = found.value -- 调用方拥有的原文区间。
    assert(#matches == 1)
    assert(matches[1].offset == 4 and matches[1].length == 6)
    local replaced = filter:replace("前外挂后") -- Native 直接生成替换结果。
    assert(replaced.ok and replaced.value == "前*后")
    local marked = filter:replace("she", "[屏蔽]") -- 自定义替换文本的成功载荷。
    assert(marked.ok and marked.value == "[屏蔽]")
    print("输入：前外挂后")
    print("命中起点 byte=" .. matches[1].offset .. "，长度 byte=" .. matches[1].length)
    print("替换：" .. replaced.value)
end
skynet.start(function()
    local ok, message = xpcall(run_word_filter_sample, debug.traceback)
    if ok then
        print("FLYWOW_WORD_FILTER_SAMPLE_OK")
    else
        skynet.error("FLYWOW_WORD_FILTER_SAMPLE_FAILED: " .. tostring(message))
    end
    io.stdout:flush()
    io.stderr:flush()
    os.exit(ok and 0 or 1)
end)
