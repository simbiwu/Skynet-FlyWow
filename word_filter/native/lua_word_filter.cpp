// 职责：WordFilter 的 Lua 5.4 Binding；复用 LuaBinding 管理参数、userdata 和异常入口。
// 词库原始键校验、固定结构结果导出及 Result 封装直接操作 Lua 栈。
// 回调无 yield 和文件 I/O；LuaFilter 由 full userdata 独占并由 GC 析构。
#include "lua_binding.h"
#include "word_filter.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace
{
using flywow_lua_binding::LuaBinding;
using flywow_word_filter::BuildError;
using flywow_word_filter::Filter;
using flywow_word_filter::Match;
using flywow_word_filter::QueryError;
using flywow_word_filter::QueryResult;

const std::string kFilterMeta      = "flywow_word_filter";
const std::string kQueryBufferMeta = "flywow_word_filter_query_buffer";
enum class QueryMode
{
    kContains,
    kFind,
    kReplace,
};

struct QueryBuffer
{
    std::vector<Match> matches; // 当前调用独占的原文命中区间，GC 重入时不会共享。
    std::string        output;  // replace 在 Native 中生成的结果，Lua 拷贝后立即释放容量。
};

/// Native 回调退出并释放 Binding 后，把内部载荷或诊断统一装入 FlyWowResult。
/// @tparam Function 已注册入口，内部返回一个载荷或 nil/诊断对。
/// @param state Lua 原参数及入口留下的返回栈；本层只持有平凡局部量。
/// @return 唯一公开 Result，成功读取 value，失败读取 code。
template <int (*Function)(lua_State *)> int resultCallback(lua_State *state)
{
    const int count =
        LuaBinding::nativeCallback<Function>(state);        // 既有 Binding 返回的载荷或诊断数量。
    const bool failed = count == 2 && lua_isnil(state, -2); // 诊断对转换为唯一公开失败 Result。
    lua_createtable(state, 0, 3); // [参数, 返回值..., result]；返回栈顶 result 即可。
    lua_pushboolean(state, !failed);
    lua_setfield(state, -2, "ok");
    if (failed)
    {
        lua_getfield(state, -2, "code"); // Native 诊断位于 result 下方。
        if (lua_type(state, -1) == LUA_TSTRING &&
            std::string_view(lua_tostring(state, -1)) == "INTERNAL_ERROR")
        {
            lua_pop(state, 1);
            lua_pushliteral(state, "internal_error");
        }
        lua_setfield(state, -2, "code");
        lua_getfield(state, -2, "message");
        lua_setfield(state, -2, "message");
    }
    else
    {
        lua_pushvalue(state, -2);
        lua_setfield(state, -2, "value");
    }
    return 1;
}

/// 查询准备阶段退出 Binding 作用域后调用；向 Lua 导出完整命中数组。
/// @param state 参数栈顶保留缓冲 userdata，导出时作为 GC 强引用。
/// @param buffer 栈上 userdata 持有的已排序命中，不借用其它查询的数据。
/// @return 一个 Lua 命中数组；Lua 分配错误遵循运行时语义。
int exportMatches(lua_State *state, const QueryBuffer &buffer)
{
    lua_createtable(state, static_cast<int>(buffer.matches.size()), 0);
    for (std::size_t index = 0; index < buffer.matches.size(); ++index)
    {
        const Match &match = buffer.matches[index]; // 已排序区间，转换为公开的 1-based 偏移。
        lua_createtable(state, 0,
                        3); // [参数, buffer, array, item]；新表没有元表，不触发业务元方法。
        lua_pushinteger(state, match.keyword_id);
        lua_setfield(state, -2, "keyword_id");
        lua_pushinteger(state, match.source_byte_offset + 1);
        lua_setfield(state, -2, "offset");
        lua_pushinteger(state, match.source_byte_length);
        lua_setfield(state, -2, "length");
        lua_rawseti(state, -2, static_cast<lua_Integer>(index + 1)); // 消耗 item，array 留栈。
    }
    return 1;
}

struct LuaFilter
{
    Filter filter;                  // 构建完成后只读，由 userdata 析构。
    bool   compact_enabled = false; // 创建时设置，查询时决定是否跳过分隔码点。
};

void setFilterError(LuaBinding &lua_binding, const char *code)
{
    lua_binding.setError(code, code);
}

bool readFilter(LuaBinding &lua_binding, LuaFilter *&output)
{
    return lua_binding.readUserdata(1, kFilterMeta, output);
}

/// 从 Lua 数组构建候选 userdata；失败对象不发布，由 GC 回收。
/// @param state 参数 1 为原始连续词条数组，参数 2 为 compact 布尔值。
/// @return 一个词库 userdata 或内部 nil/诊断对，交由 resultCallback 封装。
int create_filter(lua_State *state)
{
    LuaBinding lua_binding(state);
    if (lua_type(state, 1) != LUA_TTABLE)
    {
        setFilterError(lua_binding, "invalid_keyword");
        return lua_binding.pushError();
    }

    bool compact_enabled = false;
    if (!lua_binding.readValue(2, compact_enabled))
    {
        return lua_binding.pushError();
    }

    // 创建候选 userdata 可能触发 Lua __gc。先完成分配，再读取并校验同一份词库。
    LuaFilter *lua_filter = nullptr; // 校验和构建成功后才作为返回值交给宿主。
    if (!lua_binding.newUserdata(kFilterMeta, lua_filter))
    {
        return lua_binding.pushError();
    }
    lua_filter->compact_enabled = compact_enabled;

    // 把 rawlen 当作连续数组的候选长度，先保留词数超限的错误优先级。
    const auto keyword_count = lua_rawlen(state, 1);
    if (keyword_count > flywow_word_filter::kMaxKeywords)
    {
        setFilterError(lua_binding, "dictionary_limit");
        return lua_binding.pushError();
    }

    // 核对原始键是否正好覆盖 1..keyword_count。直到读取词条结束都不调用可能推进 Lua GC 的 API。
    std::size_t seen_keyword_count = 0; // 进入范围的原始键数，用于判断数组是否有空洞。
    lua_pushnil(state);                 // 参数栈后追加首轮遍历的 nil key。
    while (lua_next(state, 1) != 0)
    {
        // 栈顶依次为 key、value；每轮弹出 value，让 lua_next 继续消费 key。
        const lua_Integer keyword_index = lua_tointeger(state, -2); // 原始键对应的词条下标。
        if (!lua_isinteger(state, -2) || keyword_index < 1 ||
            static_cast<std::uintmax_t>(keyword_index) > keyword_count)
        {
            lua_pop(state, 2); // 提前返回时恢复原参数栈。
            setFilterError(lua_binding, "invalid_keyword");
            return lua_binding.pushError();
        }
        ++seen_keyword_count;
        lua_pop(state, 1);
    }

    // 正常结束时 lua_next 已弹出最后一个 key，原参数仍位于原槽。
    if (seen_keyword_count != keyword_count)
    {
        setFilterError(lua_binding, "invalid_keyword");
        return lua_binding.pushError();
    }

    // 按数组顺序建库，让核心的词条下标与公开 ID 对应。
    BuildError build_error = BuildError::kNone;
    for (std::size_t index = 1; index <= keyword_count; ++index)
    {
        // rawgeti 在原参数之后压入词条，不触发元方法；借用字节期间保留栈顶引用。
        lua_rawgeti(state, 1, static_cast<lua_Integer>(index));
        if (lua_type(state, -1) == LUA_TSTRING)
        {
            std::size_t keyword_size  = 0; // Lua 原始字符串长度，包含内嵌 NUL。
            const char *keyword_bytes = lua_tolstring(state, -1, &keyword_size);
            build_error = lua_filter->filter.addKeyword({keyword_bytes, keyword_size});
        }
        else
        {
            build_error = BuildError::kInvalidKeyword;
        }
        lua_pop(state, 1); // 核心不保留字符串视图，恢复原参数栈。
        if (build_error != BuildError::kNone)
        {
            break;
        }
    }

    // 仅在词条全部加入后构建后缀输出。失败的 userdata 不发布，由 GC 回收。
    if (build_error == BuildError::kNone)
    {
        build_error = lua_filter->filter.build();
    }

    if (build_error != BuildError::kNone)
    {
        const char *error_code = "internal_error";
        if (build_error == BuildError::kInvalidKeyword)
        {
            error_code = "invalid_keyword";
        }
        else if (build_error == BuildError::kDictionaryLimit)
        {
            error_code = "dictionary_limit";
        }
        setFilterError(lua_binding, error_code);
        return lua_binding.pushError();
    }

    return lua_binding.returnValues(lua_filter);
}

/// find/contains/replace 共用参数校验和匹配；准备完成后离开 Binding 作用域再导出。
/// @param state Lua 参数为 owner、原文，以及 replace 已验证的替换文本。
/// @param mode 当前公开操作；决定是否收集区间及是否生成替换字符串。
/// @return 成功载荷或内部诊断的返回值数量，由 resultCallback 统一封装。
int queryFilter(lua_State *state, QueryMode mode)
{
    QueryBuffer *query_buffer = nullptr; // 若需导出，在内层通过 Binding 创建并压栈保活。
    {
        LuaBinding lua_binding(state);
        LuaFilter *lua_filter = nullptr; // 当前 Lua State 持有的只读词库。
        if (!readFilter(lua_binding, lua_filter))
        {
            return lua_binding.pushError();
        }

        if (lua_type(state, 2) != LUA_TSTRING)
        {
            setFilterError(lua_binding, "invalid_text");
            return lua_binding.pushError();
        }
        // 参数槽保活原文；确认类型后 tolstring 不转换或复制内容，也不改变栈高度。
        std::size_t text_size  = 0;
        const char *text_bytes = lua_tolstring(state, 2, &text_size);
        if (text_size > flywow_word_filter::kMaxTextBytes)
        {
            setFilterError(lua_binding, "text_limit");
            return lua_binding.pushError();
        }

        // find/replace 各自创建 Lua 托管缓冲；GC 重入时内外两次查询互不覆盖。
        // Binding 负责准备阶段的强引用；导出前转由 Lua 栈保活，vector 不放在 C++ 自动存储中。
        if (mode != QueryMode::kContains &&
            !lua_binding.newUserdata(kQueryBufferMeta, query_buffer))
        {
            return lua_binding.pushError();
        }
        const QueryResult
            query_result = // 核心返回的错误或有效命中数，用于选择失败及 contains 结果。
            lua_filter->filter.query({text_bytes, text_size}, lua_filter->compact_enabled,
                                     query_buffer ? &query_buffer->matches : nullptr);

        // 核心只报告匹配失败原因，公开错误码由 Lua Binding 决定。
        const char *error_code = nullptr;
        switch (query_result.error)
        {
        case QueryError::kNone:
            break;
        case QueryError::kInvalidUtf8:
            error_code = "invalid_utf8";
            break;
        case QueryError::kMatchLimit:
            error_code = "match_limit";
            break;
        }

        if (error_code)
        {
            setFilterError(lua_binding, error_code);
            return lua_binding.pushError();
        }

        if (mode == QueryMode::kContains)
        {
            return lua_binding.returnValues(query_result.match_count != 0);
        }

        // 先在紧凑 Native 数组中排序；find 和 replace 共用相同原文顺序。
        auto &matches = query_buffer->matches; // 本次核心收集的原文区间，在紧凑数组内排序。
        std::sort(matches.begin(), matches.end(),
                  [](const Match &left, const Match &right)
                  {
                      if (left.source_byte_offset != right.source_byte_offset)
                      {
                          return left.source_byte_offset < right.source_byte_offset;
                      }
                      return left.keyword_id < right.keyword_id;
                  });

        if (mode == QueryMode::kReplace)
        {
            // replacement 由 replace 入口验证，参数 3 在整个同步调用期间保活。
            std::size_t replacement_size = 0;
            const char *replacement      = lua_tolstring(state, 3, &replacement_size);
            if (matches.empty())
            {
                lua_pushvalue(state, 2); // 无命中直接返回原文，不创建字符串副本。
                return 1;
            }
            // 合并重叠区间；相邻区间分别输出 replacement，和原 Wrapper 语义一致。
            auto &output =
                query_buffer->output; // 当前 userdata 独占的替换输出，稍后复制为 Lua 字符串。
            output.reserve(text_size);
            std::size_t covered_end = 0; // 已消费原文的 exclusive byte 终点。
            for (const Match &match : matches)
            {
                if (match.source_byte_offset >= covered_end)
                {
                    output.append(text_bytes + covered_end, match.source_byte_offset - covered_end);
                    output.append(replacement, replacement_size);
                }
                covered_end =
                    std::max(covered_end, static_cast<std::size_t>(match.source_byte_offset +
                                                                   match.source_byte_length));
            }
            output.append(text_bytes + covered_end, text_size - covered_end);
        }

        // 把同一个 userdata 压到返回栈；Binding 释放 registry 引用后，栈继续保活缓冲。
        const int returned = lua_binding.returnValues(query_buffer);
        if (returned != 1)
        {
            return returned;
        }
    } // Binding 和 Native 准备阶段的局部对象已析构，后续 Lua 分配不跨越它们。

    if (mode == QueryMode::kReplace)
    {
        // [参数, buffer] -> [参数, buffer, string]；buffer 始终留栈，GC 重入不影响其存活。
        lua_pushlstring(state, query_buffer->output.data(), query_buffer->output.size());
    }
    else
    {
        exportMatches(state, *query_buffer);
    }
    std::vector<Match>{}.swap(query_buffer->matches);
    std::string{}.swap(query_buffer->output);
    return 1;
}

// Lua find 返回按原文偏移、词条 ID 排序的全部区间。
int find(lua_State *state)
{
    return queryFilter(state, QueryMode::kFind);
}

// Lua contains 校验完整输入，只返回是否存在有效命中。
int contains(lua_State *state)
{
    return queryFilter(state, QueryMode::kContains);
}

/// Native 替换入口先校验 replacement，再按查询合同处理原文。
/// @param state 参数依次为词库 owner、原文、显式替换字符串；同步借用字节。
/// @return 替换字符串或内部 nil/诊断对，交由 resultCallback 封装。
int replace(lua_State *state)
{
    if (lua_type(state, 3) != LUA_TSTRING)
    {
        LuaBinding binding(state);
        setFilterError(binding, "invalid_replacement");
        return binding.pushError();
    }
    std::size_t size  = 0;
    const char *bytes = lua_tolstring(state, 3, &size);
    if (size > flywow_word_filter::kMaxReplacementBytes || !Filter::validUtf8({bytes, size}))
    {
        LuaBinding binding(state);
        setFilterError(binding, "invalid_replacement");
        return binding.pushError();
    }
    return queryFilter(state, QueryMode::kReplace);
}

} // namespace

extern "C" int luaopen_flywow_word_filter_native(lua_State *state)
{
    static const luaL_Reg methods[] = {
        {"find", &resultCallback<find>},
        {"contains", &resultCallback<contains>},
        {"replace", &resultCallback<replace>},
        {nullptr, nullptr},
    };
    static const luaL_Reg functions[] = {
        {"create_filter", &resultCallback<create_filter>},
        {"find", &resultCallback<find>},
        {"contains", &resultCallback<contains>},
        {"replace", &resultCallback<replace>},
        {nullptr, nullptr},
    };
    LuaBinding::registerUserdata<LuaFilter>(state, kFilterMeta.c_str(), methods);
    static const luaL_Reg buffer_methods[] = {{nullptr, nullptr}};
    LuaBinding::registerUserdata<QueryBuffer>(state, kQueryBufferMeta.c_str(), buffer_methods);
    luaL_newlib(state, functions);
    return 1;
}
