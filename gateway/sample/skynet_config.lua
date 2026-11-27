-- Skynet 配置加载器展开 $LAB_SERVER、$LAB_FLYWOW 和 $LAB_GENERATED。
local server_root = "$LAB_SERVER"
local flywow_root = "$LAB_FLYWOW"
local generated_root = "$LAB_GENERATED"
local skynet_root = server_root .. "/third_party/skynet"

thread = 4
harbor = 0
bootstrap = "snlua bootstrap"
start = "gateway_lab"
lualoader = skynet_root .. "/lualib/loader.lua"

luaservice = "./service/?.lua;"
    .. flywow_root .. "/gateway/service/?.lua;"
    .. skynet_root .. "/service/?.lua"
lua_path = generated_root .. "/?.lua;"
    .. skynet_root .. "/lualib/?.lua;"
    .. skynet_root .. "/lualib/?/init.lua;"
    .. flywow_root .. "/common/lualib/?.lua;"
    .. flywow_root .. "/gateway/lualib/?.lua"
lua_cpath = flywow_root .. "/build/native/?.so;"
    .. server_root .. "/third_party/lua-protobuf-runtime/?.so;"
    .. skynet_root .. "/luaclib/?.so"
cpath = skynet_root .. "/cservice/?.so"
-- OS 环境变量经配置加载器进入 Skynet 环境，Service 才能用 skynet.getenv 读取。
GATEWAY_SAMPLE_TRANSPORT = "$GATEWAY_SAMPLE_TRANSPORT"
GATEWAY_SAMPLE_DESCRIPTOR = "$GATEWAY_SAMPLE_DESCRIPTOR"
