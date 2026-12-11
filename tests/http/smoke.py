#!/usr/bin/env python3
"""Exercise the real HTTP runtime using only Python's standard library.

Build with `zig build http-smoke-server`, then run:
    python tests/http/smoke.py zig-out/bin/mox-http-smoke[.exe]
The child receives an upstream port and an absolute temporary static-file path.
"""

from __future__ import annotations

import base64
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import queue
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time


HELLO = b"hello from io-core\n"
BODY_LIMIT = 8 * 1024 * 1024
CASE_TIMEOUT = 15.0


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


class Wire:
    """Small bounded HTTP/WS reader that preserves bytes between pipelined messages."""

    def __init__(self, port: int):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buffer = bytearray()
        self.deadline = time.monotonic() + CASE_TIMEOUT

    def __enter__(self) -> Wire:
        return self

    def __exit__(self, *_: object) -> None:
        self.socket.close()

    def remaining(self) -> None:
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("network scenario exceeded its deadline")
        self.socket.settimeout(remaining)

    def send(self, data: bytes) -> None:
        self.remaining()
        self.socket.sendall(data)

    def receive(self) -> bytes:
        self.remaining()
        return self.socket.recv(16384)

    def take(self, length: int) -> bytes:
        require(0 <= length <= BODY_LIMIT, f"invalid read length: {length}")
        while len(self.buffer) < length:
            chunk = self.receive()
            require(bool(chunk), f"unexpected EOF: need {length}, have {len(self.buffer)}")
            self.buffer.extend(chunk)
        result = bytes(self.buffer[:length])
        del self.buffer[:length]
        return result

    def line(self) -> bytes:
        while True:
            end = self.buffer.find(b"\r\n")
            if end >= 0:
                require(end <= 65536, "HTTP line exceeds limit")
                result = bytes(self.buffer[:end])
                del self.buffer[: end + 2]
                return result
            require(len(self.buffer) <= 65536, "unterminated HTTP line exceeds limit")
            chunk = self.receive()
            require(bool(chunk), "unexpected EOF while reading HTTP line")
            self.buffer.extend(chunk)

    def head(self) -> tuple[int, dict[bytes, bytes]]:
        status = self.line().split(b" ", 2)
        require(len(status) >= 2 and status[0] == b"HTTP/1.1", f"bad status: {status!r}")
        headers: dict[bytes, bytes] = {}
        for _ in range(128):
            line = self.line()
            if not line:
                return int(status[1]), headers
            name, value = line.split(b":", 1)
            headers[name.lower()] = value.strip()
        raise AssertionError("too many response headers")

    def response(self, *, head_only: bool = False) -> tuple[int, dict[bytes, bytes], bytes]:
        status, headers = self.head()
        if head_only or status in (101, 204, 304):
            return status, headers, b""
        if headers.get(b"transfer-encoding", b"").lower() == b"chunked":
            chunks = bytearray()
            for _ in range(65536):
                length = int(self.line().split(b";", 1)[0], 16)
                if length == 0:
                    for _ in range(128):
                        if not self.line():
                            return status, headers, bytes(chunks)
                    raise AssertionError("too many chunk trailers")
                require(len(chunks) + length <= BODY_LIMIT, "chunked response exceeds limit")
                chunks.extend(self.take(length))
                require(self.take(2) == b"\r\n", "bad chunk terminator")
            raise AssertionError("too many response chunks")
        require(b"content-length" in headers, "response has no bounded body framing")
        return status, headers, self.take(int(headers[b"content-length"]))

    def eof(self) -> None:
        require(not self.buffer, f"unexpected trailing bytes: {self.buffer[:80]!r}")
        require(self.receive() == b"", "connection did not end at the response boundary")

    def frame(self) -> tuple[int, bytes]:
        first, second = self.take(2)
        require(first & 0x80 != 0 and first & 0x70 == 0, "unexpected WS fragmentation/RSV")
        require(second & 0x80 == 0, "server WebSocket frames must be unmasked")
        length = second & 0x7F
        if length == 126:
            length = struct.unpack("!H", self.take(2))[0]
        elif length == 127:
            length = struct.unpack("!Q", self.take(8))[0]
        return first & 0x0F, self.take(length)


def request(method: str, path: str, body: bytes = b"", *, close: bool = False) -> bytes:
    connection = "close" if close else "keep-alive"
    return (
        f"{method} {path} HTTP/1.1\r\nHost: localhost\r\n"
        f"Connection: {connection}\r\nContent-Length: {len(body)}\r\n\r\n"
    ).encode("ascii") + body


def expect_response(wire: Wire, expected: bytes, status: int = 200) -> dict[bytes, bytes]:
    actual_status, headers, body = wire.response()
    require(
        actual_status == status,
        f"HTTP status {actual_status}, expected {status}: {body[:200]!r}",
    )
    require(body == expected, f"body mismatch: {len(body)} bytes, expected {len(expected)}")
    return headers


def keepalive_pipeline(port: int) -> None:
    with Wire(port) as wire:
        wire.send(request("GET", "/"))
        expect_response(wire, HELLO)
        # One write contains two requests; response parsing must keep the second's bytes.
        wire.send(request("GET", "/") + request("GET", "/", close=True))
        expect_response(wire, HELLO)
        expect_response(wire, HELLO)
        wire.eof()


def fragmented_posts(port: int) -> None:
    payload = bytes(range(256)) * 513
    head, body = request("POST", "/echo", payload).split(b"\r\n\r\n", 1)
    with Wire(port) as wire:
        for offset in range(0, len(head) + 4, 7):
            wire.send((head + b"\r\n\r\n")[offset : offset + 7])
        for offset in range(0, len(body), 997):
            wire.send(body[offset : offset + 997])
        expect_response(wire, payload)

        wire.send(b"POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n")
        chunks = [b"chunk-one\x00", b"chunk-two" * 1000, b"last\xff"]
        for chunk in chunks:
            framed = f"{len(chunk):x}\r\n".encode("ascii") + chunk + b"\r\n"
            for offset in range(0, len(framed), 113):
                wire.send(framed[offset : offset + 113])
        wire.send(b"0\r\n\r\n" + request("GET", "/", close=True))
        expect_response(wire, b"".join(chunks))
        expect_response(wire, HELLO)
        wire.eof()


def large_file_and_streams(port: int, static_data: bytes) -> None:
    with Wire(port) as wire:
        wire.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
        wire.send(request("GET", "/large"))
        size = 4 * 1024 * 1024
        pattern = bytes(range(251))
        expect_response(wire, (pattern * (size // 251 + 1))[:size])
        wire.send(request("GET", "/file"))
        expect_response(wire, static_data)

        wire.send(request("GET", "/stream"))
        headers = expect_response(wire, b"first\nsecond\nthird\n")
        require(headers.get(b"transfer-encoding") == b"chunked", "stream must be chunked")
        wire.send(request("GET", "/stream-closed"))
        expect_response(wire, b"1\n")

        # HEAD must not call the producer, and its empty body must preserve reuse.
        wire.send(request("HEAD", "/stream") + request("GET", "/stream-closed"))
        status, _, body = wire.response(head_only=True)
        require(status == 200 and body == b"", "HEAD stream response is invalid")
        expect_response(wire, b"2\n")

    with Wire(port) as wire:
        wire.send(request("GET", "/events", close=True))
        status, headers, body = wire.response()
        require(status == 200, f"SSE status: {status}")
        require(
            body.replace(b"\r\n", b"\n") == b"event: ready\ndata: hello\ndata: world\n\n",
            f"SSE event mismatch: {body!r}",
        )
        require(headers.get(b"content-type", b"").startswith(b"text/event-stream"), "bad SSE type")
        wire.eof()


def send_frame(wire: Wire, opcode: int, payload: bytes, *, final: bool = True) -> None:
    mask = b"\x12\x34\x56\x78"
    first = (0x80 if final else 0) | opcode
    if len(payload) < 126:
        head = bytes((first, 0x80 | len(payload)))
    elif len(payload) <= 65535:
        head = bytes((first, 0xFE)) + struct.pack("!H", len(payload))
    else:
        head = bytes((first, 0xFF)) + struct.pack("!Q", len(payload))
    wire.send(head + mask + bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload)))


def websocket(port: int, path: str, *, worker: bool) -> None:
    with Wire(port) as wire:
        key = base64.b64encode(b"mox-smoke-key123")
        wire.send(
            f"GET {path} HTTP/1.1\r\nHost: localhost\r\n".encode("ascii")
            + b"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
            + b"Sec-WebSocket-Key: " + key + b"\r\n\r\n"
        )
        status, headers = wire.head()
        accept = base64.b64encode(
            hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()
        )
        require(status == 101, f"WebSocket upgrade failed: {status}")
        require(headers.get(b"sec-websocket-accept") == accept, "invalid WebSocket accept")
        require(headers.get(b"upgrade", b"").lower() == b"websocket", "missing upgrade header")

        payload = b"worker echo " * 300 if worker else b"fragmented echo " * 300
        send_frame(wire, 1, payload[:31], final=False)
        send_frame(wire, 0, payload[31:])
        require(wire.frame() == (1, payload), "WebSocket text echo mismatch")
        if not worker:
            binary = bytes(range(256)) * 4
            send_frame(wire, 2, binary)
            require(wire.frame() == (2, binary), "WebSocket binary echo mismatch")
        send_frame(wire, 9, b"alive")
        require(wire.frame() == (10, b"alive"), "WebSocket ping/pong mismatch")
        send_frame(wire, 8, struct.pack("!H", 1000))
        opcode, close_payload = wire.frame()
        require(opcode == 8, "missing WebSocket close response")
        require(close_payload[:2] == struct.pack("!H", 1000), "unexpected WebSocket close code")
        wire.eof()


class Upstream(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle(self) -> None:
        self.request.settimeout(5)
        super().handle()

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        require(0 <= length <= BODY_LIMIT, "upstream request exceeds limit")
        body = self.rfile.read(length)
        require(len(body) == length, "truncated upstream request")
        response = b"upstream:" + self.path.encode("ascii") + b"\n" + body
        self.send_response(201)
        self.send_header("Content-Length", str(len(response)))
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("X-Smoke-Upstream", "yes")
        self.end_headers()
        # Multiple writes exercise the proxy receive accumulation, independent of packet boundaries.
        for offset in range(0, len(response), 1021):
            self.wfile.write(response[offset : offset + 1021])

    def log_message(self, *_: object) -> None:
        pass


def proxy(port: int) -> None:
    payload = bytes(range(256)) * 300
    with Wire(port) as wire:
        wire.send(request("POST", "/proxy?mode=smoke", payload, close=True))
        headers = expect_response(wire, b"upstream:/proxy?mode=smoke\n" + payload, status=201)
        require(headers.get(b"x-smoke-upstream") == b"yes", "proxy lost upstream header")
        wire.eof()


def concurrent_clients(port: int) -> None:
    def client(index: int) -> None:
        with Wire(port) as wire:
            payload = f"client-{index}:".encode("ascii") * 1000
            wire.send(request("POST", "/echo", payload) + request("GET", "/", close=True))
            expect_response(wire, payload)
            expect_response(wire, HELLO)
            wire.eof()

    with ThreadPoolExecutor(max_workers=6) as executor:
        list(executor.map(client, range(12)))


def shutdown(port: int, child: subprocess.Popen[bytes]) -> None:
    with ExitStack() as stack:
        idle = stack.enter_context(Wire(port))
        partial = stack.enter_context(Wire(port))
        for wire in (idle, partial):
            wire.send(request("GET", "/"))
            expect_response(wire, HELLO)
        # Both connections are known to be accepted. Leave one idle read and one
        # incomplete body in flight to force cancellation after the shutdown grace.
        partial.send(
            b"POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\nx"
        )
        with Wire(port) as wire:
            wire.send(request("POST", "/shutdown", close=True))
            expect_response(wire, b"shutting down\n")
            wire.eof()
        require(child.wait(timeout=8) == 0, "server did not exit cleanly")
        idle.eof()
        partial.eof()
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=3):
            raise AssertionError("listener still accepts after server exit")
    except ConnectionRefusedError:
        pass


def run(executable: Path) -> None:
    upstream = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
    upstream.daemon_threads = False
    upstream_thread = threading.Thread(target=upstream.serve_forever, name="smoke-upstream")
    upstream_thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix="mox-http-smoke-") as directory:
            static_path = Path(directory) / "fixture.bin"
            static_data = b"disk fixture\x00\xff\n" * 8192
            static_path.write_bytes(static_data)
            with tempfile.TemporaryFile() as stderr:
                child = subprocess.Popen(
                    [str(executable), str(upstream.server_port), str(static_path)],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=stderr,
                )
                lines: deque[bytes] = deque(maxlen=32)
                ready: queue.Queue[bytes] = queue.Queue(maxsize=1)

                def read_stdout() -> None:
                    assert child.stdout is not None
                    first = True
                    while line := child.stdout.readline(4096):
                        lines.append(line)
                        if first:
                            ready.put_nowait(line)
                            first = False

                reader = threading.Thread(target=read_stdout, name="smoke-child-stdout")
                reader.start()
                # A last-resort deadline also bounds a failed child that continuously
                # produces data or ignores connection-level cancellation.
                watchdog = threading.Timer(90, child.kill)
                watchdog.start()
                try:
                    line = ready.get(timeout=15)
                    require(line.startswith(b"READY "), f"invalid ready line: {line!r}")
                    port = int(line.split()[1])
                    require(0 < port < 65536, f"invalid bound port: {port}")
                    cases = (
                        ("keepalive and pipelining", lambda: keepalive_pipeline(port)),
                        ("fragmented and chunked POST", lambda: fragmented_posts(port)),
                        (
                            "large body, disk file, stream and SSE",
                            lambda: large_file_and_streams(port, static_data),
                        ),
                        ("WebSocket echo and close", lambda: websocket(port, "/ws", worker=False)),
                        ("worker WebSocket echo", lambda: websocket(port, "/ws-worker", worker=True)),
                        ("HTTP upstream proxy", lambda: proxy(port)),
                        ("concurrent worker handlers", lambda: concurrent_clients(port)),
                        ("shutdown and pending read cancellation", lambda: shutdown(port, child)),
                    )
                    for name, case in cases:
                        case()
                        print(f"PASS {name}", flush=True)
                    reader.join(timeout=2)
                    require(not reader.is_alive(), "stdout reader did not finish")
                    require(b"STOPPED\n" in lines, "serve() did not report stopped state")
                except BaseException:
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=5)
                    reader.join(timeout=2)
                    stderr.seek(0)
                    sys.stderr.write(stderr.read(65536).decode("utf-8", errors="replace"))
                    sys.stderr.write(b"".join(lines).decode("utf-8", errors="replace"))
                    raise
                finally:
                    watchdog.cancel()
                    watchdog.join(timeout=2)
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=5)
                    reader.join(timeout=2)
                    if child.stdout is not None:
                        child.stdout.close()
    finally:
        upstream.shutdown()
        upstream.server_close()
        upstream_thread.join(timeout=5)
        require(not upstream_thread.is_alive(), "upstream thread did not stop")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: python tests/http/smoke.py PATH_TO_MOX_HTTP_SMOKE")
    run(Path(sys.argv[1]).resolve(strict=True))
    print("HTTP io-core smoke passed", flush=True)
