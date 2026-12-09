import assert from "node:assert/strict";
import { once } from "node:events";
import { createConnection } from "node:net";
import { pathToFileURL } from "node:url";
import { connectGateway, HandshakeClient } from "../clients/h5/handshake.mjs";

const host = "127.0.0.1";
const port = 19021;
const version = 4;
const enter = 1;
const notice = 2;
const leave = 3;

// 样例只发 field 1 的单字节 uint32。完整 Protobuf 应由对应生成代码处理。
function request(command, player) {
    return Uint8Array.of(8, version, 16, command, 26, 2, 8, player);
}

// 回包仍是三字段 Envelope。字段顺序由服务端编码器决定。
function decode(bytes) {
    const fields = new Map();
    for (let offset = 0; offset < bytes.length;) {
        const tag = bytes[offset++];
        assert(!fields.has(tag));
        if (tag === 8 || tag === 16) {
            fields.set(tag, bytes[offset++]);
        } else {
            assert.equal(tag, 26);
            assert.equal(bytes[offset++], 2);
            assert.equal(bytes[offset++], 8);
            fields.set(tag, bytes[offset++]);
        }
    }
    assert.equal(fields.get(8), version);
    assert(Number.isInteger(fields.get(26)));
    return [fields.get(16), fields.get(26)];
}

// 校验入场和公告能以任意顺序到达。同一命令重复或收到别人回包都会失败。
function verify(response, expected) {
    const [command, value] = response;
    assert(expected.has(command), "收到意外或重复命令 " + command);
    assert.equal(value, expected.get(command));
    expected.delete(command);
}

// SDK 把 WebSocket binary message 交给回调。先确认 A 入场，再发起 B 入场。
async function runWebSocket() {
    const readyA = Promise.withResolvers();
    const doneA = Promise.withResolvers();
    const doneB = Promise.withResolvers();
    const connections = [];
    const expectedA = new Map([[enter, 1], [notice, 7]]);
    const expectedB = new Map([[enter, 2], [notice, 7]]);
    try {
        const a = await connectGateway("ws://" + host + ":" + port, {
            onmessage(bytes) {
                try {
                    const response = decode(bytes);
                    verify(response, expectedA);
                    if (response[0] === enter) readyA.resolve();
                    if (expectedA.size === 0) doneA.resolve();
                } catch (error) {
                    readyA.reject(error);
                    doneA.reject(error);
                }
            },
        });
        connections.push(a);
        a.send(request(enter, 1));
        await readyA.promise;
        const b = await connectGateway("ws://" + host + ":" + port, {
            onmessage(bytes) {
                try {
                    verify(decode(bytes), expectedB);
                    if (expectedB.size === 0) doneB.resolve();
                } catch (error) {
                    doneB.reject(error);
                }
            },
        });
        connections.push(b);
        b.send(request(enter, 2));
        await Promise.all([doneA.promise, doneB.promise]);
        console.log("GATEWAY_WS_SAMPLE_OK players=2 scene=7");
    } finally {
        for (const connection of connections) connection.close();
    }
}

// TCP 的 chunk 可以切断一帧或包含多帧。按大端长度切出完整 payload，保留剩余字节。
async function* readFrames(socket) {
    let pending = Buffer.alloc(0);
    for await (const chunk of socket) {
        pending = Buffer.concat([pending, chunk]);
        while (pending.length >= 2) {
            const size = pending.readUInt16BE();
            assert(size > 0, "不允许空帧");
            if (pending.length < size + 2) break;
            yield pending.subarray(2, size + 2);
            pending = pending.subarray(size + 2);
        }
    }
    assert.equal(pending.length, 0, "EOF 前还有未读满的帧");
}

// 建立一个真实 TCP 连接。调用者可选择完成握手，或保留待握手状态做配额实验。
async function openTcp(connections, targetPort = port) {
    const socket = createConnection({ host, port: targetPort });
    connections.push(socket);
    // async iterator 会把 Socket 错误传给读帧方。此监听覆盖读帧前的事件空窗。
    socket.on("error", () => {});
    await once(socket, "connect");
    return { socket, frames: readFrames(socket) };
}

function sendFrame(connection, bytes) {
    const header = Buffer.alloc(2);
    header.writeUInt16BE(bytes.length);
    connection.socket.write(Buffer.concat([header, bytes]));
}

async function receiveFrame(connection) {
    const frame = await connection.frames.next();
    assert(!frame.done, "收到预期帧前已 EOF");
    return frame.value;
}

// 复用 H5 SDK 导出的握手状态机。TCP 自己只负责传输每条握手载荷。
async function handshake(connection) {
    const client = new HandshakeClient();
    try {
        sendFrame(connection, await client.begin());
        sendFrame(connection, await client.respond(await receiveFrame(connection)));
        await client.complete(await receiveFrame(connection));
    } finally {
        client.close();
    }
}

// 测试与样例共用真实握手入口。失败时销毁本函数创建的连接，避免调用方拿不到句柄却遗留 Socket。
export async function connectTcp(targetPort = port, connections = []) {
    const connection = await openTcp(connections, targetPort);
    try {
        await handshake(connection);
        return connection;
    } catch (error) {
        connection.socket.destroy();
        throw error;
    }
}

async function runTcp(mode) {
    const connections = [];
    try {
        const a = await connectTcp(port, connections);
        sendFrame(a, request(enter, 1));
        assert.deepEqual(decode(await receiveFrame(a)), [enter, 1]);

        if (mode === "tcp-failures") {
            // A 占一个名额，第二个连接只完成 TCP connect。第三个连接应立即被拒绝。
            const pending = await openTcp(connections);
            const excess = await openTcp(connections);
            const start = performance.now();
            assert((await excess.frames.next()).done, "超出配额的连接应 EOF");
            assert(performance.now() - start < 2500, "超额连接应该立即释放");
            assert((await pending.frames.next()).done, "停在 HELLO 前的连接应在握手超时后 EOF");
            assert(performance.now() - start >= 2500, "第二个连接应该等到握手超时才释放");
        }

        // 定向回包和 Gateway 广播异步到达，两条链路分别校验。
        const b = await connectTcp(port, connections);
        sendFrame(b, request(enter, 2));
        assert.deepEqual(decode(await receiveFrame(a)), [notice, 7]);
        const expectedB = new Map([[enter, 2], [notice, 7]]);
        verify(decode(await receiveFrame(b)), expectedB);
        verify(decode(await receiveFrame(b)), expectedB);

        // B 请求离场后必须收到干净的 EOF，A 仍可完成一次请求往返。
        sendFrame(b, request(leave, 2));
        assert((await b.frames.next()).done, "B 离场后应 EOF");
        sendFrame(a, request(enter, 1));
        assert.deepEqual(decode(await receiveFrame(a)), [enter, 1]);
        console.log(mode === "tcp" ? "GATEWAY_TCP_SAMPLE_OK" : "GATEWAY_TCP_FAILURES_OK");
    } finally {
        for (const socket of connections) socket.destroy();
    }
}

// 导入 connectTcp 做失败测试时不启动样例；只有显式运行此文件才进入 CLI。
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    const mode = process.argv[2] ?? "websocket";
    const timeout = setTimeout(() => {
        console.error("等待实验消息超时，请核对 LAB_READY 和服务端连接日志");
        process.exit(1);
    }, 15000);
    try {
        if (mode === "websocket") {
            await runWebSocket();
        } else {
            assert(mode === "tcp" || mode === "tcp-failures", "模式应为 websocket、tcp 或 tcp-failures");
            await runTcp(mode);
        }
    } finally {
        clearTimeout(timeout);
    }
}
