"""使用宿主固定 Skynet 验证真实慢读连接释放；不测量吞吐或延迟。"""
from pathlib import Path
import os
import socket
import subprocess
import unittest

from run_gateway_sample import prepare_protocol


class BackpressureTests(unittest.TestCase):
    def test_transport_release(self):
        """TCP/WS 告警后，底层 fd 必须从 Skynet netstat 消失。"""
        root = Path(__file__).resolve().parents[2]
        server = root.parents[1]
        output = root / "build/gateway-backpressure"
        descriptor = prepare_protocol(output)
        # 先取得系统分配的空闲端口，再交给子进程监听。
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        config = (root / "gateway/sample/skynet_config.lua").read_text()
        config = config.replace('start = "gateway_lab"', 'start = "gateway_backpressure_test"')
        config = config.replace('luaservice = "./service/?.lua;"', 'luaservice = "' + str(root / "gateway/tests/?.lua") + ';"')
        (output / "config.lua").write_text(config + f"\ntest_port = {port}\n")
        env = os.environ.copy()
        env.update(LAB_SERVER=str(server), LAB_FLYWOW=str(root), LAB_GENERATED=str(output),
                   GATEWAY_SAMPLE_TRANSPORT="tcp", GATEWAY_SAMPLE_DESCRIPTOR=str(descriptor))
        result = subprocess.run([str(server / "third_party/skynet/skynet"), str(output / "config.lua")],
                                cwd=root, env=env, capture_output=True, text=True, timeout=20)
        log = result.stdout + result.stderr
        (output / "result.log").write_text(log)
        self.assertEqual(result.returncode, 0, log)
        self.assertIn("TCP write buffer is large", log)
        self.assertIn("WebSocket write buffer is large", log)
        self.assertIn("BACKPRESSURE_RELEASE_OK tcp", log)
        self.assertIn("BACKPRESSURE_RELEASE_OK websocket", log)
