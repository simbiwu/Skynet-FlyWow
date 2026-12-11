#pragma once
#include <cstddef>

namespace flywow_logger
{
/// 正文按字节限制；转义及截断标记不计入这份原始正文预算。
constexpr std::size_t kMaxMessageSize = 8192;
}
