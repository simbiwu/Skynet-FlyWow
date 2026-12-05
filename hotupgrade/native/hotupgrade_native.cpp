// 职责：提供 HotUpgrade 的路径校验、发布包枚举及同步文件部署恢复能力。
// 边界：只处理本模块的同步文件操作；Lua 参数、结果和错误统一由 lua_binding
// 管理。
#define _XOPEN_SOURCE 700

#include "lua_binding.h"
#include "lua_table.h"
#include <cerrno>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <exception>
#include <fcntl.h>
#include <memory>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace
{
using flywow_lua_binding::LuaBinding;
using flywow_lua_binding::LuaTable;
// C++ 分配或容器操作异常不得越过 Lua C 回调边界；错误结果沿 Native 的 nil/error 合同返回。
int pushNativeException(lua_State *state)
{
    // 保持既有 HU_NATIVE_EXCEPTION 错误码；Lua 分配由封装保护，失败后再交最外层入口处理。
    LuaBinding lua_binding(state);
    return lua_binding.pushError("HU_NATIVE_EXCEPTION", "native operation failed");
}

// 当前 HotUpgrade 成功只有一个返回值，nil/error 两项明确表示失败。
// Binding 改为 bool 失败后，在 Native 出口恢复旧的 Lua 操作失败码；参数和 HU_* 错误原样保留。
/// @param binding 当前函数的诊断 owner；只读取本次失败码。
/// @param results 已准备好的 Lua 结果数量；返回值位于当前栈顶。
/// @return 原结果数，或追加 HU_NATIVE_EXCEPTION 错误后的两个结果。
int mapNativeFailure(LuaBinding &binding, int results)
{
    if (results == 2 && binding.isNoneOrNil(-2) && binding.errorCode() == "INTERNAL_ERROR")
    {
        return binding.pushError("HU_NATIVE_EXCEPTION", "native operation failed");
    }
    return results;
}

// realpath 要求目标已存在；输出规范化绝对路径，供后续根目录包含关系校验。
// path 含空字节、超出 PATH_MAX 或无法解析时返回 false，不写入有效 output。
bool resolvePath(const std::string &path, std::string &output)
{
    if (path.empty() || path.size() >= PATH_MAX || path.find('\0') != std::string::npos)
    {
        return false;
    }
    char resolved[PATH_MAX];
    if (realpath(path.c_str(), resolved) == nullptr)
    {
        return false;
    }
    output = resolved;
    return true;
}

// 递归枚举受信任根目录内的普通 Lua 文件；拒绝符号链接和特殊文件。
// 扫描完整目录返回 true；读取失败或发现不允许的项时返回 false。
bool scanDirectory(const std::string &directory, const std::string &relative, std::vector<std::string> &paths)
{
    // DIR 归当前递归层所有；字符串/vector 分配异常也必须关闭，不泄漏祖先层的目录 fd。
    const std::unique_ptr<DIR, int (*)(DIR *)> directory_handle(opendir(directory.c_str()),
                                                                closedir);
    DIR                                       *handle = directory_handle.get();
    if (handle == nullptr)
    {
        return false;
    }

    while (true)
    {
        errno         = 0;
        // 当前目录项；名称用于构造子路径并判断是否为 Lua/Patch 文件。
        dirent *entry = readdir(handle);
        if (entry == nullptr)
        {
            // readdir 返回空指针且未设置 errno，表示本层目录已遍历完。
            return errno == 0;
        }
        if (std::strcmp(entry->d_name, ".") == 0 || std::strcmp(entry->d_name, "..") == 0)
        {
            continue;
        }
        // 当前子项的绝对路径，供 lstat 和递归扫描使用。
        const std::string absolute = directory + "/" + entry->d_name;
        // 当前子项相对发布目录的路径，最终返回给 Lua Controller。
        const std::string child_relative =
            relative.empty() ? entry->d_name : relative + "/" + entry->d_name;
        if (absolute.size() >= PATH_MAX || child_relative.size() >= PATH_MAX)
        {
            return false;
        }
        // lstat 检查链接本身，不跟随链接目标；递归和源码读取只接受普通目录/文件。
        // lstat 读取的文件属性；用于拒绝符号链接和非普通文件。
        struct stat attributes;
        if (lstat(absolute.c_str(), &attributes) != 0 || S_ISLNK(attributes.st_mode))
        {
            return false;
        }
        if (S_ISDIR(attributes.st_mode))
        {
            if (!scanDirectory(absolute, child_relative, paths))
            {
                return false;
            }
            continue;
        }
        if (!S_ISREG(attributes.st_mode))
        {
            return false;
        }
        // 当前目录项的文件名部分，用于检查 .lua 或 .patch 后缀。
        const std::string name = entry->d_name;
        // 当前文件是否以 .lua 结尾；普通 Lua 文件才进入发布清单。
        const bool lua_file    = name.size() >= 4 && name.compare(name.size() - 4, 4, ".lua") == 0;
        // 当前文件是否以 .patch 结尾；Service Patch 由 Controller 再做目录校验。
        const bool patch_file = name.size() >= 6 && name.compare(name.size() - 6, 6, ".patch") == 0;
        if (!lua_file && !patch_file)
        {
            continue;
        }
        // 只登记 .lua/.patch；相对路径交由 Controller 检查和分类。
        // files 由所有递归层共用；保存相对发布目录的路径，不能把本机绝对路径交给 Controller。
        paths.push_back(child_relative);
    }
}

// 与扫描和 Controller 配置共用的相对目录检查；逐级拒绝链接和特殊文件。
bool resolveDirectory(const std::string &root_argument, const std::string &relative,
                      std::string &directory)
{
    std::string root; // 校验相对目录时使用的规范化根路径，仅在本函数中使用。
    if (!resolvePath(root_argument, root) || relative.empty() || relative.size() >= PATH_MAX ||
        relative.find('\0') != std::string::npos || relative[0] == '/' ||
        relative.find('\\') != std::string::npos)
    {
        return false;
    }

    // root 是已解析的信任边界；directory 逐段构建目标，最后再次核验规范路径的包含关系。
    directory          = root;
    // relative 中下一个目录分量的起始位置。
    std::size_t offset = 0;
    while (offset < relative.size())
    {
        // 当前分量后面的斜杠位置；找不到表示已到路径末尾。
        const std::size_t separator = relative.find('/', offset);
        // 从相对路径取出的单个目录名，逐段拒绝空名、点和上级跳转。
        const std::string component = relative.substr(offset, separator - offset);
        if (component.empty() || component == "." || component == "..")
        {
            return false;
        }
        directory += "/" + component;
        struct stat attributes;
        if (directory.size() >= PATH_MAX || lstat(directory.c_str(), &attributes) != 0 ||
            !S_ISDIR(attributes.st_mode) || S_ISLNK(attributes.st_mode))
        {
            return false;
        }
        if (separator == std::string::npos)
        {
            break;
        }
        offset = separator + 1;
        if (offset == relative.size())
        {
            return false;
        }
    }

    // realpath 解析后的目录路径，用于确认最终目录仍在 root 下。
    std::string canonical;
    if (!resolvePath(directory, canonical) ||
        (root != "/" &&
         (canonical.size() <= root.size() || canonical.compare(0, root.size(), root) != 0 ||
          canonical[root.size()] != '/')))
    {
        return false;
    }
    directory = canonical;
    return true;
}

// 文件描述符仅由当前同步调用持有；字符串分配异常时同样关闭。
struct FileHandle
{
    int descriptor; ///< 当前打开的普通文件；负值表示未取得资源。
    ~FileHandle()
    {
        if (descriptor >= 0)
        {
            close(descriptor);
        }
    }
};

// 与目录扫描共用根目录解析规则；不存在的中间目录只在正式写入时创建。
// 所有分量先做词法校验，再逐级 lstat；不允许通过链接或特殊文件改变部署目标。
bool resolveFile(const std::string &root_argument, const std::string &relative, bool create_parents,
                 std::string &path)
{
    if (relative.empty() || relative[0] == '/' || relative.size() >= PATH_MAX ||
        relative.find('\\') != std::string::npos || relative.find('\0') != std::string::npos ||
        !resolvePath(root_argument, path))
    {
        return false;
    }
    // relative 来自 Lua 的根目录相对路径；先拆出并校验全部分量，再允许 create_parents 创建中间目录。
    // 校验后的相对路径各目录名；后续只按这些分量逐级检查或创建目录。
    std::vector<std::string> components;
    // contents 中尚未写入临时文件的字节偏移。
    std::size_t              offset = 0;
    while (offset <= relative.size())
    {
        // 当前目录分量结束位置；无斜杠时当前分量就是文件名。
        const auto separator = relative.find('/', offset);
        // 当前路径分量；先拒绝空名、点和上级目录，再加入安全路径。
        const auto component = relative.substr(offset, separator - offset);
        if (component.empty() || component == "." || component == "..")
        {
            return false;
        }
        components.push_back(component);
        if (separator == std::string::npos)
        {
            break;
        }
        offset = separator + 1;
    }

    // index 指向正在校验的路径分量；只有非末尾分量才可能创建为目录。
    for (std::size_t index = 0; index < components.size(); ++index)
    {
        path += "/" + components[index];
        if (path.size() >= PATH_MAX)
        {
            return false;
        }

        struct stat attributes;
        if (lstat(path.c_str(), &attributes) != 0)
        {
            if (errno != ENOENT)
            {
                return false;
            }
            if (index + 1 < components.size() && create_parents)
            {
                if (mkdir(path.c_str(), 0755) != 0 && errno != EEXIST)
                {
                    return false;
                }
                if (lstat(path.c_str(), &attributes) != 0 || !S_ISDIR(attributes.st_mode) ||
                    S_ISLNK(attributes.st_mode))
                {
                    return false;
                }
            }
            continue;
        }
        if (S_ISLNK(attributes.st_mode) ||
            (index + 1 < components.size() ? !S_ISDIR(attributes.st_mode)
                                           : !S_ISREG(attributes.st_mode)))
        {
            return false;
        }
    }
    return true;
}

/// 读取正式目录中的文件，供 Controller 保存部署前内容。
/// @param state Lua 虚拟机状态；Lua 参数 1 是正式文件根目录，参数 2 是根目录内的相对文件路径。
/// @return 成功返回完整文件内容；文件不存在返回 false；失败返回 nil 和错误对象。
int read_file(lua_State *state)
{
    try
    {
        LuaBinding  binding(state);
        std::string root; // Controller 配置的正式文件根目录。
        // 可选的根目录相对目录；用于限制解析范围。
        std::string relative; // 本次完整 .lua 的根目录相对路径。
        std::string path;     // 逐级校验后用于同步文件操作的绝对路径。
        // 先读取正式文件根目录和目标文件相对路径，再按根目录边界校验文件路径。
        if (!binding.readValue(1, root) || !binding.readValue(2, relative))
        {
            return mapNativeFailure(binding, binding.pushError());
        }

        if (!resolveFile(root, relative, false, path))
        {
            return mapNativeFailure(binding, binding.pushError("HU_INVALID_PATH", relative));
        }

        // 路径确认后打开普通文件；缺失文件返回 false，其余读取错误返回 HU_ 错误。
        FileHandle file{open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK)};
        if (file.descriptor < 0)
        {
            if (errno == ENOENT)
            {
                return mapNativeFailure(binding, binding.returnValues(false));
            }
            return mapNativeFailure(binding, binding.pushError("HU_FILE_READ_FAILED", relative));
        }
        struct stat attributes;
        if (fstat(file.descriptor, &attributes) != 0 || !S_ISREG(attributes.st_mode))
        {
            return mapNativeFailure(binding, binding.pushError("HU_INVALID_PATH", relative));
        }

        // 接收从正式文件读出的全部旧源码；读取完成后复制给 Lua。
        std::string contents;
        char        buffer[8192]; // 每次读取 8 KiB；只限制读取块，不限制文件总大小。
        for (;;)
        {
            const ssize_t count = read(file.descriptor, buffer, sizeof(buffer));
            if (count == 0)
            {
                break;
            }
            if (count < 0)
            {
                if (errno == EINTR)
                {
                    continue;
                }
                return mapNativeFailure(binding,
                                        binding.pushError("HU_FILE_READ_FAILED", relative));
            }
            contents.append(buffer, static_cast<std::size_t>(count));
        }

        // returnValues 把完整字节复制到 Lua 字符串；C++ contents 随后正常释放。
        return mapNativeFailure(binding, binding.returnValues(contents));
    }
    catch (...)
    {
        return pushNativeException(state);
    }
}

/// 将源码完整写入正式文件；nil 内容用于删除本批新增文件。
/// @param state Lua 虚拟机状态；Lua 参数 1 是正式文件根目录，参数 2 是目标相对路径，参数 3 是要写入的源码；参数 3 缺失或 nil 时删除目标文件。
/// @return 成功返回 true；失败返回 nil 和错误对象。
/// @note 先写同目录临时文件，再 rename 替换，避免写入未完成的内容成为正式文件。
int replace_file(lua_State *state)
{
    std::string temporary; // 记录实际创建的临时路径，异常分支也用它删除未发布文件。
    try
    {
        LuaBinding  binding(state);
        std::string root;     // Controller 配置的正式文件根目录。
        std::string relative; // 本次完整 .lua 的根目录相对路径。
        std::string path;     // 逐级校验后用于同步文件操作的绝对路径。
        std::string contents; // Controller 已冻结的新版源码，或恢复时传回的完整旧内容。
        // lua_isnoneornil/readValue 均只读参数槽；returnValues 在原栈顶追加唯一结果。
        // 第三个参数是否缺失或为 nil；是则删除本批新增文件而非写入源码。
        const bool  removing = lua_isnoneornil(state, 3);
        if (!binding.readValue(1, root) || !binding.readValue(2, relative) ||
            (!removing && !binding.readValue(3, contents)))
        {
            return mapNativeFailure(binding, binding.pushError());
        }
        if (!resolveFile(root, relative, !removing, path))
        {
            return mapNativeFailure(binding, binding.pushError("HU_INVALID_PATH", relative));
        }

        // 恢复原先不存在的文件时删除部署文件；其他情况走临时文件替换。
        if (removing)
        {
            if (unlink(path.c_str()) != 0 && errno != ENOENT)
            {
                return mapNativeFailure(binding,
                                        binding.pushError("HU_FILE_DEPLOY_FAILED", relative));
            }
            return mapNativeFailure(binding, binding.returnValues(true));
        }

        // 沿用原文件权限，把完整内容写入同目录临时文件后再替换正式文件。
        struct stat attributes;
        mode_t      mode = 0644; // 新代码文件默认可读、owner 可写；覆盖时沿用原文件权限。
        if (lstat(path.c_str(), &attributes) == 0)
        {
            mode = attributes.st_mode & 0777;
        }
        temporary = path.substr(0, path.find_last_of('/')) + "/.flywow-hotupgrade-XXXXXX";
        // mkstemp 需要可写且以空字符结尾的同目录临时路径缓冲区。
        std::vector<char> pattern(temporary.begin(), temporary.end());
        pattern.push_back('\0');
        FileHandle file{mkstemp(pattern.data())};
        if (file.descriptor < 0)
        {
            return mapNativeFailure(binding, binding.pushError("HU_FILE_DEPLOY_FAILED", relative));
        }
        temporary.assign(pattern.data());
        // 临时文件权限设置和后续写入是否持续成功；失败时不替换正式文件。
        bool        written = fchmod(file.descriptor, mode) == 0;
        std::size_t offset  = 0;
        while (written && offset < contents.size())
        {
            const ssize_t count =
                write(file.descriptor, contents.data() + offset, contents.size() - offset);
            if (count < 0 && errno == EINTR)
            {
                continue;
            }
            if (count <= 0)
            {
                written = false;
                break;
            }
            offset += static_cast<std::size_t>(count);
        }

        // 临时文件描述符是否成功关闭；只有写入并关闭成功才执行 rename。
        const bool closed = close(file.descriptor) == 0;
        file.descriptor   = -1;
        if (!written || !closed || rename(temporary.c_str(), path.c_str()) != 0)
        {
            unlink(temporary.c_str());
            return mapNativeFailure(binding, binding.pushError("HU_FILE_DEPLOY_FAILED", relative));
        }
        return mapNativeFailure(binding, binding.returnValues(true));
    }
    catch (...)
    {
        if (!temporary.empty())
        {
            unlink(temporary.c_str());
        }
        return pushNativeException(state);
    }
}

/// 解析已存在路径；提供相对目录时，校验其在根目录内并逐级拒绝链接。
/// @param state Lua 虚拟机状态；Lua 参数 1 是待解析的路径；提供参数 2 时，参数 1 是根目录、参数 2 是根目录内待校验的相对目录。
/// @return 成功返回规范化绝对路径；失败返回 nil 和错误对象。
int resolve(lua_State *state)
{
    try
    {
        // 参数读取不改变原栈槽；成功压入路径，失败追加 nil/error 两个结果。
        // [S, input, relative?] -> [..., canonical_path] 或 [..., nil, error]；VM 取回调返回数。
        LuaBinding  binding(state);
        // 从 Lua 第一个参数读取的待解析根路径或文件路径。
        std::string input;
        if (!binding.readValue(1, input))
        {
            return mapNativeFailure(binding, binding.pushError());
        }

        // 交给 Lua 的规范化绝对路径；有第二参数时是校验后的目录。
        std::string output;
        // 选择的路径解析分支是否成功。
        bool        resolved = false;
        if (lua_gettop(state) >= 2)
        {
            std::string relative; // 调用方指定的根目录相对路径，用于逐段校验。
            if (!binding.readValue(2, relative))
            {
                return mapNativeFailure(binding, binding.pushError());
            }
            resolved = resolveDirectory(input, relative, output);
        }
        else
        {
            resolved = resolvePath(input, output);
        }
        if (!resolved)
        {
            return mapNativeFailure(binding,
                                    binding.pushError((input.empty() || lua_gettop(state) >= 2)
                                                          ? "HU_INVALID_PATH"
                                                          : "HU_FILE_NOT_FOUND",
                                                      "path cannot be resolved"));
        }
        return mapNativeFailure(binding, binding.returnValues(output));
    }
    catch (...)
    {
        return pushNativeException(state);
    }
}

/// 枚举发布目录中的 Lua 文件和 Service Patch。
/// @param state Lua 虚拟机状态；Lua 参数 1 是 Patch 根目录，参数 2 是相对该根目录的本批发布目录。
/// @return 成功返回相对路径数组；失败或目录为空时返回 nil 和错误对象。
///
/// readValue 不改变参数栈。LuaTable 用 registry 引用暂存结果；returnValues
/// 将结果表压入返回栈。局部句柄析构时只释放 registry 引用，不会移除返回值。
int list_lua(lua_State *state)
{
    try
    {
        // 两个 readValue 只读取原参数槽；临时 table 由 registry 引用持有，不占用工作栈。
        // returnValues 压入 table 后：[S, patch_root, relative_patch_dir] -> [..., result_table]；
        // 返回 1 时 VM 保留最顶层 table，LuaTable 析构 unref 不弹栈或移除它。
        LuaBinding  binding(state);
        std::string patch_root;
        // Lua 传入的 Patch 根目录相对发布目录。
        std::string relative_patch_dir;
        if (!binding.readValue(1, patch_root) || !binding.readValue(2, relative_patch_dir))
        {
            return mapNativeFailure(binding, binding.pushError());
        }

        // 解析成功后扫描指定目录，收集相对文件路径；扫描失败时丢弃已收集的部分结果。
        std::string              directory;
        std::vector<std::string> paths;
        if (!resolveDirectory(patch_root, relative_patch_dir, directory) ||
            !scanDirectory(directory, "", paths))
        {
            return mapNativeFailure(
                binding, binding.pushError("HU_INVALID_PATH", "patch Lua file list is invalid or empty"));
        }
        if (paths.empty())
        {
            return mapNativeFailure(
                binding, binding.pushError("HU_PATCH_EMPTY", "patch Lua file list is invalid or empty"));
        }

        LuaTable output;
        binding.newTable(output);
        for (std::size_t i = 0; i < paths.size(); ++i)
        {
            if (!output.writeValue(static_cast<std::int64_t>(i + 1), paths[i]))
            {
                return mapNativeFailure(binding, binding.pushError());
            }
        }
        return mapNativeFailure(binding, binding.returnValues(output));
    }
    catch (...)
    {
        return pushNativeException(state);
    }
}

// Lua 可调用业务边界只返回 FlyWowResult；内部文件实现仍使用 Binding 的栈返回工具。
// Function 完成析构和异常转换后才构造结果表，此处没有需要跨 Lua 跳转析构的自动对象。
/// @tparam Function 文件操作入口；一个成功值或 nil/error 诊断位于栈顶。
/// @param state 当前 Lua 参数栈；转换后栈顶只返回一个结果表。
/// @return 一个 FlyWowResult；read_file 的成功 false 表示文件不存在。
template <flywow_lua_binding::Callback Function> int resultCallback(lua_State *state)
{
    const int count = LuaBinding::nativeCallback<Function>(state);
    // 原结果以绝对索引保存；push 新表不改变这些索引。
    const int value = lua_gettop(state) - count + 1;
    const bool failed = count == 2 && lua_isnil(state, value);
    lua_createtable(state, 0, failed ? 3 : 2);
    lua_pushboolean(state, !failed);
    lua_setfield(state, -2, "ok");
    if (failed)
    {
        lua_getfield(state, value + 1, "code");
        lua_setfield(state, -2, "code");
        lua_getfield(state, value + 1, "message");
        lua_setfield(state, -2, "message");
    }
    else
    {
        lua_pushvalue(state, value);
        lua_setfield(state, -2, "value");
    }
    return 1;
}

} // namespace

// 模块入口直接注册静态方法表；普通回调在注册处接入 C++ 异常边界。
extern "C" int luaopen_flywow_hotupgrade_native(lua_State *state)
{
    static const luaL_Reg functions[] = {
        {"resolve", &resultCallback<resolve>},
        {"list_lua", &resultCallback<list_lua>},
        {"read_file", &resultCallback<read_file>},
        {"replace_file", &resultCallback<replace_file>},
        {nullptr, nullptr},
    };
    luaL_newlib(state, functions);
    return 1;
}
