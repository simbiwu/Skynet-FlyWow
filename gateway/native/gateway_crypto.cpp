// 职责：使用 OpenSSL 3 EVP 执行 Gateway P-256/HKDF/HMAC 握手，不实现自有密码算法。
// 边界：FlyWow Native Lua Binding；输入固定握手字节，输出包含 challenge/ready 的 FlyWowResult。
// 生命周期：challenge 构建函数局部持有并释放私钥；Lua userdata 独占证明密钥和摘要，close/__gc 擦除，不共享可变 scratch。
// 不负责：不访问 Socket、Skynet、业务、登录或文件；私钥和 secret 不返回 Lua 字符串。
#include "lua_binding.h"
#include <array>
#include <cstring>
#include <exception>
#include <memory>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/kdf.h>
#include <openssl/params.h>
#include <openssl/rand.h>
#include <stdexcept>
#include <string>

namespace flywow_gateway
{
namespace
{
using flywow_lua_binding::LuaBinding;
constexpr const char *kCryptoMetatable = "flywow.gateway.crypto";
constexpr std::size_t kHelloSize       = 67; // HELLO：类型、版本及 65 字节非压缩公钥。
constexpr std::size_t kChallengeSize   = 99; // CHALLENGE：类型、版本、公钥及 32 字节随机 salt。
constexpr std::size_t kProofSize     = 33; // CLIENT_PROOF 与 SERVER_READY 均为类型加 32 字节 HMAC。
constexpr std::size_t kPublicKeySize = 65; // SEC1 非压缩 P-256 公钥：04 || X || Y。
constexpr std::size_t kPublicKeyOffset = 2; // HELLO/CHALLENGE 的类型与版本各占一字节。
constexpr std::size_t kSaltOffset =
    kPublicKeyOffset + kPublicKeySize;            // CHALLENGE 公钥之后的随机 salt 起点。
constexpr unsigned char kHandshakeVersion    = 1; // 框架握手版本，独立于业务版本。
constexpr unsigned char kClientHelloType     = 1; // 客户端首次握手消息。
constexpr unsigned char kServerChallengeType = 2; // 服务端挑战消息。
constexpr unsigned char kClientProofType     = 3; // 客户端证明消息。
constexpr unsigned char kServerReadyType     = 4; // 服务端证明消息。
struct CryptoContext
{
    std::array<unsigned char, 32> proof_key       = {};    ///< 验证结束或关闭时擦除的证明密钥。
    std::array<unsigned char, 32> transcript_hash = {};    ///< 双向证明共用的 transcript 摘要。
    bool                          active          = false; ///< 是否仍允许验证一次客户端证明。
    ~CryptoContext() noexcept;
};
template <class T, void (*Free)(T *)> using CryptoHandle = std::unique_ptr<T, decltype(Free)>;

/// 检查 EVP 操作是否成功，失败时抛出由 Lua 回调捕获的运行错误。
/// @param ok 当前 EVP 操作的返回值是否满足成功条件。
/// @param code 操作所属的稳定错误码，不包含密钥或输入字节。
/// @return 正常返回表示操作成功。
void requireCryptoSuccess(bool ok, const char *code)
{
    if (!ok)
    {
        throw std::runtime_error(code);
    }
}

/// 由 close、验证结束或析构调用，幂等释放密钥并擦除敏感数组。
/// @param crypto_context 当前 userdata 独占的已构造对象；不释放 userdata 内存。
/// @return 无返回值，不执行 I/O 或 yield。
void clearCryptoContext(CryptoContext *crypto_context)
{
    crypto_context->active = false;
    OPENSSL_cleanse(crypto_context->proof_key.data(), crypto_context->proof_key.size());
    OPENSSL_cleanse(crypto_context->transcript_hash.data(), crypto_context->transcript_hash.size());
}

CryptoContext::~CryptoContext() noexcept
{
    clearCryptoContext(this);
}

/// 为客户端或服务端证明计算 HMAC-SHA256；EVP 失败抛出运行错误。
/// @param key 当前握手派生的 32 字节密钥，仅在调用期间借用。
/// @param message 证明方向字符串与 transcript 摘要拼接后的消息。
/// @param output_mac 调用方提供的至少 32 字节输出区。
/// @return 无返回值，成功时输出区包含完整 HMAC。
void computeHmac(const unsigned char *key, const std::string &message, unsigned char *output_mac)
{
    // algorithm 是 OpenSSL provider 提供的 HMAC 实现，句柄离开作用域时释放。
    CryptoHandle<EVP_MAC, EVP_MAC_free> algorithm(EVP_MAC_fetch(nullptr, "HMAC", nullptr),
                                                  EVP_MAC_free);
    requireCryptoSuccess(bool(algorithm), "CRYPTO_PROVIDER");

    // mac_context 独占本次消息的 HMAC 运算状态，不跨调用共享。
    CryptoHandle<EVP_MAC_CTX, EVP_MAC_CTX_free> mac_context(EVP_MAC_CTX_new(algorithm.get()),
                                                            EVP_MAC_CTX_free);
    requireCryptoSuccess(bool(mac_context), "CRYPTO_ALLOC");

    char       digest[] = "SHA256"; // 本次 HMAC 运算使用的摘要算法名称。
    // params 指定本次 HMAC 运算使用的 SHA-256 摘要。
    OSSL_PARAM params[] = {OSSL_PARAM_construct_utf8_string(OSSL_MAC_PARAM_DIGEST, digest, 0),
                           OSSL_PARAM_construct_end()};
    size_t     size     = 0; // EVP_MAC_final 写出的 MAC 长度，必须为 32 字节。
    requireCryptoSuccess(EVP_MAC_init(mac_context.get(), key, 32, params) == 1 &&
                             EVP_MAC_update(mac_context.get(),
                                            reinterpret_cast<const unsigned char *>(message.data()),
                                            message.size()) == 1 &&
                             EVP_MAC_final(mac_context.get(), output_mac, &size, 32) == 1 &&
                             size == 32,
                         "CRYPTO_HMAC");
}

/// 在 create_context 回调中根据已校验的 CLIENT_HELLO 创建挑战并派生证明密钥。
/// @param crypto_context 新构造 userdata，接收派生密钥及 transcript 摘要。
/// @param hello 入口已确认长度为 67 字节且版本有效的完整 HELLO。
/// @return 99 字节 SERVER_CHALLENGE；EVP 失败抛错，由入口清理 crypto_context。
// ECDH 使用原始32字节Z，不使用各平台默认的二次散列；临时共享秘密离开函数时擦除。
std::string buildChallenge(CryptoContext *crypto_context, const char *hello)
{
    // keygen_context 配置 P-256 keygen，完成后不参与后续派生。
    CryptoHandle<EVP_PKEY_CTX, EVP_PKEY_CTX_free> keygen_context(
        EVP_PKEY_CTX_new_from_name(nullptr, "EC", nullptr), EVP_PKEY_CTX_free);
    requireCryptoSuccess(bool(keygen_context), "CRYPTO_ALLOC");

    char       group[]        = "prime256v1"; // OpenSSL EC group 参数，固定为协议要求的 P-256。
    OSSL_PARAM group_params[] = {
        OSSL_PARAM_construct_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, group, 0),
        OSSL_PARAM_construct_end()};
    EVP_PKEY  *raw_server_key = nullptr; // keygen 产生的服务端私钥，立即交给本函数的 RAII owner。
    const bool key_generated  = EVP_PKEY_keygen_init(keygen_context.get()) == 1 &&
                               EVP_PKEY_CTX_set_params(keygen_context.get(), group_params) == 1 &&
                               EVP_PKEY_generate(keygen_context.get(), &raw_server_key) == 1;
    CryptoHandle<EVP_PKEY, EVP_PKEY_free> server_key(raw_server_key, EVP_PKEY_free);
    requireCryptoSuccess(key_generated && bool(server_key), "CRYPTO_KEYGEN");

    // import_context 把 HELLO 中的公钥字节导入为 EVP 公钥对象。
    CryptoHandle<EVP_PKEY_CTX, EVP_PKEY_CTX_free> import_context(
        EVP_PKEY_CTX_new_from_name(nullptr, "EC", nullptr), EVP_PKEY_CTX_free);
    requireCryptoSuccess(bool(import_context), "CRYPTO_ALLOC");
    // peer_params 描述曲线与客户端公钥的固定字节区间 [2,67)。
    OSSL_PARAM peer_params[] = {
        OSSL_PARAM_construct_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, group, 0),
        OSSL_PARAM_construct_octet_string(
            OSSL_PKEY_PARAM_PUB_KEY, const_cast<char *>(hello + kPublicKeyOffset), kPublicKeySize),
        OSSL_PARAM_construct_end()};
    EVP_PKEY  *raw_peer = nullptr; // EVP 导入产生的所有权指针，下一行交给 RAII 句柄。
    const bool imported =          // 区分导入操作失败；peer 句柄随后统一释放成功导入的对象。
        EVP_PKEY_fromdata_init(import_context.get()) == 1 &&
        EVP_PKEY_fromdata(import_context.get(), &raw_peer, EVP_PKEY_PUBLIC_KEY, peer_params) == 1;
    CryptoHandle<EVP_PKEY, EVP_PKEY_free> peer(raw_peer,
                                               EVP_PKEY_free); // 当前 HELLO 提供的客户端公钥。
    requireCryptoSuccess(imported, "INVALID_PUBLIC_KEY");

    // public_key_check 验证导入点是否为有效曲线公钥。
    CryptoHandle<EVP_PKEY_CTX, EVP_PKEY_CTX_free> public_key_check(
        EVP_PKEY_CTX_new(peer.get(), nullptr), EVP_PKEY_CTX_free);
    requireCryptoSuccess(bool(public_key_check) &&
                             EVP_PKEY_public_check(public_key_check.get()) == 1,
                         "INVALID_PUBLIC_KEY");

    // CHALLENGE：类型/版本占前 2 字节，公钥占 [2,67)，随机 salt 占 [67,99)。
    std::string challenge_bytes(kChallengeSize,
                                '\0'); // 固定长度 SERVER_CHALLENGE，按协议字段偏移填充。
    challenge_bytes[0]     = kServerChallengeType;
    challenge_bytes[1]     = kHandshakeVersion;
    size_t public_key_size = 0; // 接收 OpenSSL 写入的服务端 P-256 公钥长度，协议要求恰为 65 字节。
    requireCryptoSuccess(EVP_PKEY_get_octet_string_param(
                             server_key.get(), OSSL_PKEY_PARAM_PUB_KEY,
                             reinterpret_cast<unsigned char *>(&challenge_bytes[kPublicKeyOffset]),
                             kPublicKeySize, &public_key_size) == 1 &&
                             public_key_size == kPublicKeySize,
                         "CRYPTO_PUBLIC_KEY");
    requireCryptoSuccess(
        RAND_bytes(reinterpret_cast<unsigned char *>(&challenge_bytes[kSaltOffset]), 32) == 1,
        "CRYPTO_RANDOM");

    // derive_context 使用服务端私钥和客户端公钥计算原始 ECDH Z。
    CryptoHandle<EVP_PKEY_CTX, EVP_PKEY_CTX_free> derive_context(
        EVP_PKEY_CTX_new(server_key.get(), nullptr), EVP_PKEY_CTX_free);
    requireCryptoSuccess(bool(derive_context), "CRYPTO_ALLOC");
    struct SharedSecret
    {
        unsigned char bytes[32] = {}; ///< 当前 challenge 派生出的原始 ECDH 秘密；离开作用域即擦除。
        // 所有正常和异常退出都擦除Z；不执行I/O。
        ~SharedSecret()
        {
            OPENSSL_cleanse(bytes, sizeof(bytes));
        }
    } shared_secret; // 本次 ECDH 的原始秘密，交给 HKDF 后随作用域退出擦除。

    size_t shared_secret_size =
        sizeof(shared_secret.bytes); // EVP_PKEY_derive 的输出容量，成功后改写为实际长度。
    requireCryptoSuccess(
        EVP_PKEY_derive_init(derive_context.get()) == 1 &&
            EVP_PKEY_derive_set_peer(derive_context.get(), peer.get()) == 1 &&
            EVP_PKEY_derive(derive_context.get(), shared_secret.bytes, &shared_secret_size) == 1 &&
            shared_secret_size == 32,
        "CRYPTO_DERIVE");

    // transcript 严格拼接完整 HELLO 与 CHALLENGE，不包含 TCP/WS 帧头。
    std::string transcript(
        hello, kHelloSize); // 完整 CLIENT_HELLO；追加 challenge 后计算 transcript 摘要。
    transcript += challenge_bytes;
    unsigned int hash_size = 0; // EVP 实际写入的摘要长度，必须等于 SHA-256 的 32 字节。
    requireCryptoSuccess(EVP_Digest(transcript.data(), transcript.size(),
                                    crypto_context->transcript_hash.data(), &hash_size,
                                    EVP_sha256(), nullptr) == 1 &&
                             hash_size == 32,
                         "CRYPTO_HASH");

    // HKDF info 用固定协议域与 transcript 摘要隔离不同握手及用途。
    std::string info = "flywow/handshake/v1"; // HKDF 域分离前缀，后接 transcript_hash。
    info.append(reinterpret_cast<const char *>(crypto_context->transcript_hash.data()), 32);

    // algorithm 是 OpenSSL provider 的 HKDF 实现。
    CryptoHandle<EVP_KDF, EVP_KDF_free> algorithm(EVP_KDF_fetch(nullptr, "HKDF", nullptr),
                                                  EVP_KDF_free);
    requireCryptoSuccess(bool(algorithm), "CRYPTO_PROVIDER");
    // kdf 保存本次 HKDF 参数与派生过程，不跨连接共享。
    CryptoHandle<EVP_KDF_CTX, EVP_KDF_CTX_free> kdf(EVP_KDF_CTX_new(algorithm.get()),
                                                    EVP_KDF_CTX_free);
    requireCryptoSuccess(bool(kdf), "CRYPTO_ALLOC");

    char       digest[] = "SHA256"; // HKDF 的 Extract/Expand 固定使用 SHA-256。
    // params 将原始 Z、随机 salt 与域分离信息交给 OpenSSL HKDF。
    OSSL_PARAM params[] = {
        OSSL_PARAM_construct_utf8_string(OSSL_KDF_PARAM_DIGEST, digest, 0),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_KEY, shared_secret.bytes, 32),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_SALT, &challenge_bytes[kSaltOffset], 32),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_INFO, &info[0], info.size()),
        OSSL_PARAM_construct_end()};
    requireCryptoSuccess(EVP_KDF_derive(kdf.get(), crypto_context->proof_key.data(), 32, params) ==
                             1,
                         "CRYPTO_HKDF");

    // HELLO 的派生全部成功后才允许验证一次客户端证明，失败对象不会变成可用状态。
    crypto_context->active = true;
    return challenge_bytes;
}

/// Lua 握手模块 在 hello 阶段调用 create_context，创建独占密码上下文及挑战。
/// @param state 栈索引 1 是完整 HELLO 字节串；由 LuaBinding 校验参数。
/// @return Binding 内部载荷为 userdata/challenge；注册边界统一发布 FlyWowResult。
// newUserdata 构造并在 registry 保活对象后恢复参数栈 [hello]；returnValues 再压入 userdata 与 challenge。
// 失败时清理其密钥，userdata 内存仍由 Lua GC 回收，不手工析构两次。
int create_context(lua_State *state)
{
    LuaBinding  lua_binding(state); // 当前回调借用 Lua State；退出时归还本次 userdata 保活引用。
    std::string hello;              // 从参数复制的完整 CLIENT_HELLO，校验后才用于密钥派生。
    if (!lua_binding.readValue(1, hello))
    {
        return lua_binding.pushError();
    }

    // CLIENT_HELLO 固定为 67 字节：2 字节头部，加上 65 字节客户端 P-256 公钥。
    // [0] 是消息类型 1，[1] 是握手版本 1；[2..66] 按 SEC1 非压缩格式编码：
    // 0x04 || X[32] || Y[32]，X/Y 各 32 字节且使用大端序。
    // 长度检查必须先于索引读取；|| 从左向右短路，长度不符时不会读取 [0..2]，
    // 精确长度也会拒绝协议未定义的尾随字节。
    if (hello.size() != kHelloSize || hello[0] != kClientHelloType ||
        hello[1] != kHandshakeVersion || static_cast<unsigned char>(hello[kPublicKeyOffset]) != 4)
    {
        lua_binding.setError("HANDSHAKE_HELLO", "invalid handshake hello");
        return lua_binding.pushError();
    }

    // 从 Lua 栈借用已构造对象；本回调只保活引用，对象内存与析构仍归 userdata。
    CryptoContext *crypto_context = nullptr;
    if (!lua_binding.newUserdata(kCryptoMetatable, crypto_context))
    {
        return lua_binding.pushError();
    }

    std::string challenge_bytes; // buildChallenge 产生的公开挑战消息，成功后交还 Lua。
    try
    {
        challenge_bytes = buildChallenge(crypto_context, hello.data());
    }
    catch (const std::runtime_error &error)
    {
        clearCryptoContext(crypto_context);
        lua_binding.setError(error.what(), error.what());
        return lua_binding.pushError();
    }

    // 当前 Binding 已保活该 userdata；最终把原对象与公开挑战压栈交给 Lua。
    return lua_binding.returnValues(crypto_context, challenge_bytes);
}

/// Lua 握手模块 在 proof 阶段验证客户端证明并生成服务端证明。
/// @param state 索引 1 为本模块 userdata，索引 2 为 33 字节 CLIENT_PROOF。
/// @return Binding 内部载荷为 SERVER_READY；注册边界统一发布 FlyWowResult。
// 只借用栈中的 userdata；returnValues 追加输出，LuaBinding 负责错误结果与栈平衡。
int verify(lua_State *state)
{
    LuaBinding lua_binding(state); // 只在本回调内管理参数转换和 userdata 强引用，不拥有 Lua State。
    // 从 Lua 栈借用已构造对象；本回调只保活引用，对象内存与析构仍归 userdata。
    CryptoContext *crypto_context = nullptr;
    std::string    proof_bytes; // 从第二个参数复制的完整 CLIENT_PROOF，验证期间只读。
    if (!lua_binding.readUserdata(1, kCryptoMetatable, crypto_context) ||
        !lua_binding.readValue(2, proof_bytes))
    {
        return lua_binding.pushError();
    }

    if (!crypto_context->active || proof_bytes.size() != kProofSize ||
        proof_bytes[0] != kClientProofType)
    {
        clearCryptoContext(crypto_context);
        lua_binding.setError("HANDSHAKE_PROOF", "invalid handshake proof");
        return lua_binding.pushError();
    }

    // 预期客户端 HMAC，与收到的证明做常量时间比较。
    std::array<unsigned char, 32> expected_client_proof = {};
    std::string                   ready_bytes; // 密码运算成功后交给 Lua 的 SERVER_READY。
    try
    {
        // 以用途前缀与 transcript 摘要计算预期客户端证明，不接受来自其他连接的证明。
        std::string message = "client-proof"; // 证明用途前缀，后接握手摘要。
        message.append(reinterpret_cast<const char *>(crypto_context->transcript_hash.data()), 32);

        // EVP 计算失败也须落入本回调的清理与错误返回路径。
        computeHmac(crypto_context->proof_key.data(), message, expected_client_proof.data());
        requireCryptoSuccess(
            CRYPTO_memcmp(expected_client_proof.data(), proof_bytes.data() + 1, 32) == 0,
            "HANDSHAKE_PROOF");

        // 客户端证明通过后生成反方向的服务端证明；生成完成立即擦除跨调用保存的密钥。
        message = "server-ready";
        message.append(reinterpret_cast<const char *>(crypto_context->transcript_hash.data()), 32);
        ready_bytes.assign(kProofSize, '\0'); // SERVER_READY：1 字节类型加 32 字节服务端证明。
        ready_bytes[0] = kServerReadyType;
        computeHmac(crypto_context->proof_key.data(), message,
                    reinterpret_cast<unsigned char *>(&ready_bytes[1]));
        clearCryptoContext(crypto_context);
    }
    catch (const std::runtime_error &error)
    {
        clearCryptoContext(crypto_context);
        lua_binding.setError(error.what(), error.what());
        return lua_binding.pushError();
    }

    // 密码状态已清理；Native 返回值转换异常交注册入口处理。
    return lua_binding.returnValues(ready_bytes);
}

/// Gateway 关闭连接或完成握手时幂等释放密码资源。
/// @param state 索引 1 是仍由 Lua 持有的 userdata；仅清理内部资源。
/// @return Binding 内部无成功载荷；注册边界发布 FlyWowResult<nil>，类型错误发布失败结果。
// 不释放 userdata 内存；重复调用只将 active 置 false 并重新清零数组，GC 随后负责析构。
int close(lua_State *state)
{
    LuaBinding lua_binding(state); // 只在本回调内管理参数转换和 userdata 强引用，不拥有 Lua State。
    // 从 Lua 栈借用已构造对象；本回调只保活引用，对象内存与析构仍归 userdata。
    CryptoContext *crypto_context = nullptr;
    if (!lua_binding.readUserdata(1, kCryptoMetatable, crypto_context))
    {
        return lua_binding.pushError();
    }
    clearCryptoContext(crypto_context);
    return lua_binding.returnValues();
}

/// 将 Binding 内部返回栈发布为唯一 FlyWowResult；不暴露内部诊断对。
/// @param state 借用 Lua 栈，Binding 回调完成后只构造普通结果表。
/// @return 一个结果；create 成功载荷包含 context/challenge，verify 为 bytes，close 为空。
template <int (*Function)(lua_State *)> int resultCallback(lua_State *state)
{
    // 只解释本模块的三种成功栈尾：close 无载荷，verify 为 [READY]，
    // create_context 为 [userdata, challenge]。三者失败都返回 [nil, error]。
    const int  result_count       = LuaBinding::nativeCallback<Function>(state);
    const int  binding_result_top = lua_gettop(state); // 压入结果表前固定栈顶，后续取值不随压栈偏移。
    const bool failed             = result_count == 2 && lua_isnil(state, binding_result_top - 1);
    lua_createtable(state, 0, 3);
    lua_pushboolean(state, !failed);
    lua_setfield(state, -2, "ok");
    if (failed)
    {
        lua_getfield(state, binding_result_top, "code");
        lua_setfield(state, -2, "code");
        lua_getfield(state, binding_result_top, "message");
        lua_setfield(state, -2, "message");
    }
    else if (result_count == 2)
    {
        lua_createtable(state, 0, 2);
        lua_pushvalue(state, binding_result_top - 1);
        lua_setfield(state, -2, "context");
        lua_pushvalue(state, binding_result_top);
        lua_setfield(state, -2, "challenge");
        lua_setfield(state, -2, "value");
    }
    else if (result_count == 1)
    {
        lua_pushvalue(state, binding_result_top);
        lua_setfield(state, -2, "value");
    }
    return 1;
}
} // namespace
} // namespace flywow_gateway

/// require 加载当前 Lua State 的密码模块，注册 userdata 的 verify/close 方法。
/// @param state Lua 加载器提供的栈；模块表追加到栈顶交给 require。
/// @return 一个模块表；注册失败按 Lua 模块加载错误传播。
/// @note require 加载 flywow_gateway_crypto 时，Lua 固定查找 luaopen_flywow_gateway_crypto。
/// extern "C" 保留 Lua 加载器要求的未修饰 C ABI 导出符号名。
// 入口只使用静态方法表和 Lua 值，Lua 加载失败时没有待析构的 C++ 局部资源。
// __index 指向方法表，__gc 由 registerUserdata 安装，负责调用已构造对象的析构。
extern "C" int luaopen_flywow_gateway_crypto(lua_State *state)
{
    using namespace flywow_gateway;
    // 这两张静态表只描述模块 API；每个 Lua State 注册自己的元表，不在此创建密码上下文。
    static const luaL_Reg methods[] = {
        {"verify", &resultCallback<verify>},
        {"close", &resultCallback<close>},
        {nullptr, nullptr},
    };
    // 注册 CryptoContext 元表及 verify/close；内部安装 __index、托管 __gc，并恢复入口栈高度。
    LuaBinding::registerUserdata<CryptoContext>(state, kCryptoMetatable, methods);

    static const luaL_Reg functions[] = {
        {"create_context", &resultCallback<create_context>},
        {nullptr, nullptr},
    };
    // 将 create_context 注册到新建的模块表；该表压入栈顶，作为 require 的唯一返回值。
    luaL_newlib(state, functions);
    // Lua C API 按返回数量取栈顶结果；此处返回刚创建的模块表。
    return 1;
}
