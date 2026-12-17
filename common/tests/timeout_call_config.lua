-- 从 FlyWow 根目录运行 ../skynet/skynet common/tests/timeout_call_config.lua。
-- 仅启动本机测试服务，路径指向宿主固定的 Skynet 和本仓库 common。
thread = 2
harbor = 0
bootstrap = "snlua bootstrap"
start = "flywow_timeout_call_test"
lualoader = "../skynet/lualib/loader.lua"
luaservice = "./common/tests/?.lua;../skynet/service/?.lua"
lua_path = "./common/lualib/?.lua;../skynet/lualib/?.lua;../skynet/lualib/?/init.lua"
lua_cpath = "../skynet/luaclib/?.so"
cpath = "../skynet/cservice/?.so"
