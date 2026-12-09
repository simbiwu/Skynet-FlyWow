# 职责：使用显式提供的 pinned Lua 运行 Gateway 真实源码合同测试。
# 边界：Test Runner；不下载解释器、不连接网络、不启动宿主服务。
# 输入/输出：SKYNET_LUA 与当前 FlyWow 根路径 -> unittest 结果。
# 生命周期：每次测试启动一个短命 Lua 子进程，超时后由 subprocess 终止。
# 不负责：没有解释器时明确跳过，不把跳过视为 Gateway 已验证。
import os
from pathlib import Path
import subprocess
import unittest


class GatewayAsyncTests(unittest.TestCase):
    # Codec 独占 Registry 的结构、类型和查询合同；使用可控 pb 替身，不启动 Gateway。
    def test_codec_registry_contract(self):
        lua = os.environ.get("SKYNET_LUA")
        if not lua:
            self.skipTest("需要显式设置 SKYNET_LUA 为 pinned Skynet 的 Lua")
        root = Path(__file__).resolve().parents[2]
        result = subprocess.run([lua, str(root / "gateway/tests/gateway_codec_test.lua"), str(root)],
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("GATEWAY_CODEC_UNIT_OK", result.stdout)

    # 使用宿主固定解释器加载 Gateway 与两个 Worker，验证直接入站和统一出站路由。
    def test_async_contract(self):
        lua = os.environ.get("SKYNET_LUA")
        if not lua:
            self.skipTest("需要显式设置 SKYNET_LUA 为 pinned Skynet 的 Lua")
        root = Path(__file__).resolve().parents[2]
        result = subprocess.run([lua, str(root / "gateway/tests/gateway_async_test.lua"), str(root)],
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("GATEWAY_ASYNC_UNIT_OK", result.stdout)


if __name__ == "__main__":
    unittest.main()
