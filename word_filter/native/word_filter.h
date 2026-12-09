// 职责：WordFilter 的内部 C++ 核心合同，复用 FCLib 的 AC 自动机和 UTF-8 位置映射。
// 输入为宿主词库与文本，输出为命中区间；不负责文件读取、聊天策略或 Lua 对象管理。
// 宿主公开入口为 flywow_word_filter.lua；以下类型不承诺兼容原 FCLib API。
#ifndef FLYWOW_WORD_FILTER_H
#define FLYWOW_WORD_FILTER_H

#include <cstddef>
#include <cstdint>
#include <string_view>
#include <utility>
#include <vector>

namespace flywow_word_filter
{
// 固定容量只限制当前实际持有的词库、自动机和查询结果；超限报错，不截断。
constexpr std::size_t   kMaxKeywords         = 16384;
constexpr std::size_t   kMaxKeywordBytes     = 4096;
constexpr std::size_t   kMaxDictionaryBytes  = 1048576; // 原始词库总字节数。
constexpr std::size_t   kMaxNodes            = 262144;  // 包含根节点。
constexpr std::size_t   kMaxOutputs          = 1048576; // 含复制的后缀命中项。
constexpr std::size_t   kMaxTextBytes        = 65536;
constexpr std::size_t   kMaxReplacementBytes = 256;  // 每个合并区间的替换字符串上限。
constexpr std::size_t   kMaxMatches          = 4096; // 重叠和重复词分别计数。
constexpr std::uint32_t kMaxCompactSpan      = 256;  // 原文区间，单位 bytes。

struct Match
{
    std::int32_t  keyword_id;         // 从 1 开始的原始词库下标。
    std::uint32_t source_byte_offset; // 原文 0-based byte 起点。
    std::uint32_t source_byte_length; // 原文跨度，包含 compact 跳过的中间字符。
};

enum class BuildError
{
    kNone,
    kInvalidKeyword,
    kDictionaryLimit,
};

enum class QueryError
{
    kNone,
    kInvalidUtf8,
    kMatchLimit,
};

struct QueryResult
{
    QueryError  error;       // 查询失败原因；kNone 表示完整扫描成功。
    std::size_t match_count; // 成功时统计有效命中，失败时为零。
};

// Binding 按词库顺序调用 addKeyword，最后调用一次 build；任一步失败都丢弃候选对象。
// build 成功后才发布，只读查询可并发，各调用必须独占自己的临时数据及 matches。
// 所有核心操作无 I/O、无锁、无 yield；分配失败由运行时处理。
class Filter
{
  public:
    Filter();
    /// Native 替换入口校验替换字符串，不保存字节或分配位置映射。
    /// @param text Native 入口已验证字节长度不超过 kMaxReplacementBytes 的替换字符串。
    /// @return 所有字节构成合法 Unicode 标量时为 true。
    static bool validUtf8(std::string_view text);
    /// Binding 校验数组总词数后按下标添加词条，保存其归一化码点数。词条 ID 从加入顺序得出。
    /// @param keyword 宿主词库中的原始 UTF-8 词条。
    /// @return 成功返回 kNone；词条非法或超过词长、词库字节数或节点上限时返回对应原因。
    /// @note 添加失败后销毁候选词库，部分 trie 不可继续使用。
    BuildError addKeyword(std::string_view keyword);

    /// 添加完全部词条后调用一次，建立 fail 链和后缀输出。
    /// @return 成功返回 kNone；后缀输出超限返回 kDictionaryLimit。
    /// @note 构建失败后销毁候选词库，部分后缀输出不可重用。
    BuildError build();

    /// 校验完整原文后扫描已构建词库，检查跨度与命中上限。
    /// @param source_text Binding 已验证长度不超过 kMaxTextBytes 的原始 UTF-8 字节。
    /// @param compact 是否忽略指定分隔码点并检查原文跨度。
    /// @param matches 接收命中的容器；传 nullptr 时只计数。返回预期错误时清空容器。
    /// @return 有效命中数，或本次查询的失败原因。
    QueryResult query(std::string_view source_text, bool compact,
                      std::vector<Match> *matches) const;

  private:
    struct SourcePoint
    {
        std::uint32_t code_point;        // 归一化后用于查找 trie 出边。
        std::uint32_t source_byte_begin; // 原文 byte 起点。
        std::uint32_t source_byte_end;   // 原文 byte 结束位置，不包含该位置。
    };

    using Edges = std::vector<std::pair<std::uint32_t, std::int32_t>>;

    struct Node
    {
        std::int32_t fail_node_index; // 当前前缀的最长可用后缀；0 为根。
        Edges        children;        // 有序的“码点 -> 节点索引”边。
        std::vector<std::int32_t>
            output_keyword_indices; // 本节点和后缀的词条索引，按码点数从长到短排列。

        Node() : fail_node_index(0)
        {
        }
    };

    /// 归一化与替换校验共用的严格 UTF-8 标量解码，不执行 Lua API。
    /// @param bytes 调用者保活的完整原文字节。
    /// @param byte_count 已由入口约束到 uint32 可表示范围的原文长度。
    /// @param byte_offset 下一待解码位置，成功后推进，失败保持原值。
    /// @param code_point 成功接收一个 Unicode 标量，后续由归一化逻辑处理。
    /// @return 当前序列合法且完整时为 true。
    static bool decodeUtf8Char(const std::uint8_t *bytes, std::uint32_t byte_count,
                               std::uint32_t &byte_offset, std::uint32_t &code_point);

    /// 建库和查询时生成归一化码点及原文位置映射，始终校验被 compact 忽略的字符。
    /// @param source_text 当前调用保活的合法长度原文。
    /// @param points 当前调用独占的空数组，接收参与匹配的码点及原文 byte 区间。
    /// @param compact 是否丢弃固定类别的分隔字符；建库时为 false。
    /// @return 完整原文编码合法时为 true；false 时调用者丢弃部分映射。
    static bool normalizeUtf8(std::string_view source_text, std::vector<SourcePoint> &points,
                              bool compact);

    /// 词库和查询共用的 ASCII 大小写与全角折叠。
    /// @param code_point decoder 产生的 Unicode 标量。
    /// @return 用于 trie 边查找的折叠码点。
    static std::uint32_t normalizeCodePoint(std::uint32_t code_point);

    /// compact 归一化时判断是否跳过当前字符。
    /// @param code_point 已完成全角和 ASCII 折叠的码点。
    /// @return 属于固定分隔类别时为 true，不代表完整 Unicode 分类。
    static bool isCompactIgnored(std::uint32_t code_point);

    /// 建库和查询按码点定位有序出边。
    /// @param children 当前节点拥有的有序边数组。
    /// @param code_point 要查找的归一化码点。
    /// @return 第一条不小于目标码点的边，或 end；调用者再核对相等性。
    static Edges::const_iterator lowerBoundEdge(const Edges &children, std::uint32_t code_point);

    /// 构建和扫描共用 fail 链回退；根也没有目标边时返回根。
    /// @param node_index 当前可用前缀节点；建 fail 链时从父节点后缀开始。
    /// @param code_point 需要接入前缀的归一化码点。
    /// @return 消费该码点后的节点索引。
    std::int32_t followEdge(std::int32_t node_index, std::uint32_t code_point) const;

    std::vector<std::size_t>
                      keyword_code_point_counts_; // 按加入顺序保存码点数，供查询反推命中起点。
    std::vector<Node> nodes_;                     // 索引 0 永远为根节点。
    std::size_t       dictionary_byte_count_ = 0; // 原始词库总字节数。
};
} // namespace flywow_word_filter

#endif
