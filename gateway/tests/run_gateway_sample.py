"""构建独立 Sample 协议并验收真实 WebSocket/TCP；可从任意目录调用本文件。

依赖所在宿主的固定 protoc、Skynet、lua-protobuf 和已构建 Gateway Native。
只启动并终止本 runner 创建的进程，日志和协议产物写入 FlyWow build。
"""
from pathlib import Path
import os
import subprocess
import time

ROOT = Path(__file__).resolve().parents[2]
SERVER = ROOT.parents[1]
SAMPLE = ROOT / "gateway/sample"
OUTPUT = ROOT / "build/gateway-sample-ci"


def prepare_protocol(output: Path) -> Path:
    """样例与慢读回归各自生成独立的协议产物，返回描述文件路径。"""
    output.mkdir(parents=True, exist_ok=True)
    protocol = SERVER.parent / "shared/protocol"
    descriptor = output / "world.pb"
    subprocess.run([
        str(SERVER / "third_party/protoc-36.2/bin/protoc"),
        "-I", str(protocol), "-I", str(SAMPLE / "proto"),
        "--descriptor_set_out=" + str(descriptor),
        str(protocol / "wire_header.proto"), str(SAMPLE / "proto/world.proto"),
    ], check=True)
    subprocess.run([
        "python3", str(ROOT / "gateway/tools/generate_gateway_registry.py"),
        "--proto", str(SAMPLE / "proto/world.proto"),
        "--envelope-type", ".battle.transport.v1.Envelope",
        "--output", str(output / "world_registry.lua"),
    ], check=True)

    return descriptor


def run() -> None:
    """生成协议后依次验收两种传输，任一失败抛出并保留日志。"""
    descriptor = prepare_protocol(OUTPUT)
    # OS 环境经 Skynet 配置加载器进入各 Service，避免依赖调用者当前目录。
    env = os.environ.copy()
    env.update({
        "LAB_SERVER": str(SERVER),
        "LAB_FLYWOW": str(ROOT),
        "LAB_GENERATED": str(OUTPUT),
        "GATEWAY_SAMPLE_DESCRIPTOR": str(descriptor),
    })
    for transport in ("websocket", "tcp"):
        env["GATEWAY_SAMPLE_TRANSPORT"] = transport
        log = OUTPUT / (transport + ".log")
        with log.open("w") as stream:
            child = subprocess.Popen(
                [str(SERVER / "third_party/skynet/skynet"), "skynet_config.lua"],
                cwd=SAMPLE, env=env, stdout=stream, stderr=stream,
            )
            try:
                deadline = time.monotonic() + 10
                while "LAB_READY" not in log.read_text(errors="replace"):
                    if child.poll() is not None:
                        raise RuntimeError("Gateway 启动退出")
                    if time.monotonic() >= deadline:
                        raise TimeoutError("等待 LAB_READY 超时")
                    time.sleep(0.05)

                # 每个客户端负责断言业务内容，超时和非零退出都使 CI 失败。
                subprocess.run(["node", str(SAMPLE / "client.mjs"), transport],
                               check=True, timeout=20, env=env)
                if transport == "tcp":
                    time.sleep(0.2)
                    subprocess.run(["node", str(SAMPLE / "client.mjs"), "tcp-failures"],
                                   check=True, timeout=20, env=env)
            except Exception:
                print(log.read_text(errors="replace"), flush=True)
                raise
            finally:
                if child.poll() is None:
                    child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
    print("GATEWAY_SAMPLE_INTEGRATION_OK")


if __name__ == "__main__":
    run()
