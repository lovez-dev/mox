#!/usr/bin/env python3
"""Exercise the real HTTP runtime using only Python's standard library.

Build with `zig build http-smoke-server`, then run:
    python tests/http/smoke.py zig-out/bin/mox-http-smoke[.exe]
The child receives an upstream port and an absolute temporary static-file path.
"""

from __future__ import annotations

import argparse
import base64
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import queue
import select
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


def request(
    method: str,
    path: str,
    body: bytes = b"",
    *,
    close: bool = False,
    headers: bytes = b"",
) -> bytes:
    connection = "close" if close else "keep-alive"
    return (
        f"{method} {path} HTTP/1.1\r\nHost: localhost\r\n"
        f"Connection: {connection}\r\nContent-Length: {len(body)}\r\n"
    ).encode("ascii") + headers + b"\r\n" + body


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


def application_helpers(port: int) -> None:
    def fixed_response(
        wire: Wire, expected_status: int = 200
    ) -> tuple[dict[bytes, bytes], bytes]:
        status, headers, body = wire.response()
        require(status == expected_status, f"helper status: {status}, body: {body!r}")
        require(b"transfer-encoding" not in headers, "fixed helper response was chunked")
        require(
            headers.get(b"content-length") == str(len(body)).encode("ascii"),
            "helper Content-Length does not match body",
        )
        require(headers.get(b"connection", b"").lower() != b"close", "helper disabled keepalive")
        return headers, body

    def json_response(wire: Wire, expected: object) -> None:
        headers, body = fixed_response(wire)
        require(
            headers.get(b"content-type") == b"application/json; charset=utf-8",
            "helper JSON content type mismatch",
        )
        require(json.loads(body) == expected, f"helper JSON mismatch: {body!r}")

    form = (
        b"value=hello+world%2B%26%3D%25%00&duplicate=first&duplicate=second"
        b"&empty=&bare&field+name=encoded%20name&field%20name=ignored"
    )
    expected_form = {
        "raw": "hello+world%2B%26%3D%25%00",
        "decoded": "hello world+&=%\x00",
        "duplicate": "first",
        "empty": "",
        "bare": "",
        "missing": None,
        "encoded_name": "encoded name",
    }
    with Wire(port) as wire:
        # Parse escaped JSON and retain the connection for the subsequent mixed pipeline.
        wire.send(request(
            "POST", "/json", b'{"message":"line\\n\\u96ea","count":6}',
            headers=b"Content-Type: application/json\r\n",
        ))
        json_response(wire, {"message": "line\n雪", "next": 7, "accepted": True})

        pipeline = bytearray()
        # Exceed the fixture's eight-request admission limit to cross batch boundaries.
        for index in range(3):
            payload = json.dumps({"message": f"batch-{index}", "count": index}).encode("utf-8")
            cookie = f"token-{index}=raw%2B+value".encode("ascii")
            pipeline.extend(request(
                "POST", "/json", payload, headers=b"Content-Type: application/json\r\n",
            ))
            pipeline.extend(request(
                "POST", "/form", form,
                headers=b"Content-Type: Application/X-Www-Form-Urlencoded; charset=UTF-8\r\n",
            ))
            cookie_headers = (
                b"Cookie: session=" + cookie + b"; session=ignored; SESSION=wrong; empty=; "
                b'quoted="a%20+b=c"\r\n'
                b"Cookie: session=second-header\r\n"
            )
            for name in ("session", "empty", "quoted"):
                pipeline.extend(request("GET", f"/cookie/{name}", headers=cookie_headers))
            pipeline.extend(request("GET", "/redirect"))
            pipeline.extend(request("GET", f"/redirect/item-{index}"))
        pipeline.extend(request("GET", "/value/helpers-done", close=True))
        wire.send(bytes(pipeline))

        for index in range(3):
            json_response(wire, {"message": f"batch-{index}", "next": index + 1, "accepted": True})
            json_response(wire, expected_form)
            for expected_cookie in (
                f"token-{index}=raw%2B+value".encode("ascii"), b"", b'"a%20+b=c"'
            ):
                headers, body = fixed_response(wire)
                require(
                    headers.get(b"content-type") == b"application/octet-stream",
                    "borrowed cookie response content type mismatch",
                )
                require(body == expected_cookie, f"borrowed cookie mismatch: {body!r}")
            for status, location in (
                (303, b"/value/static"),
                (307, f"/value/item-{index}?from=redirect".encode("ascii")),
            ):
                headers, body = fixed_response(wire, status)
                require(body == b"", "redirect unexpectedly has a body")
                require(headers.get(b"location") == location, "redirect lost Location")
        headers = expect_response(wire, b"value:helpers-done\n")
        require(headers.get(b"connection", b"").lower() == b"close", "final response lost close")
        wire.eof()


def mixed_pipeline(port: int) -> None:
    expected: list[bytes] = []
    requests = bytearray()
    for index in range(49):
        if index % 2:
            payload = bytes([index]) * (index * 17 + 1)
            requests.extend(request("POST", "/echo", payload))
            expected.append(payload)
        else:
            requests.extend(request("GET", f"/value/{index}"))
            expected.append(f"value:{index}\n".encode("ascii"))
    requests.extend(request("GET", "/stream"))
    expected.append(b"first\nsecond\nthird\n")
    requests.extend(request("GET", "/value/last", close=True))
    expected.append(b"value:last\n")
    with Wire(port) as wire:
        wire.send(bytes(requests))
        for body in expected:
            expect_response(wire, body)
        wire.eof()

    # Flush the ready response without waiting for the next request's missing bytes.
    with Wire(port) as wire:
        partial = request("POST", "/echo", b"partial-body")
        wire.send(request("GET", "/value/first") + partial[:-5])
        expect_response(wire, b"value:first\n")
        wire.send(partial[-5:] + request("GET", "/value/last", close=True))
        expect_response(wire, b"partial-body")
        expect_response(wire, b"value:last\n")
        wire.eof()

    with Wire(port) as wire:
        wire.send(request("GET", "/value/before") + b"INVALID\r\n\r\n"
                  + request("GET", "/value/ignored"))
        expect_response(wire, b"value:before\n")
        expect_response(wire, b"bad_request", status=400)
        wire.eof()

    with Wire(port) as wire:
        wire.send(request("GET", "/value/closed", close=True)
                  + request("GET", "/value/ignored"))
        expect_response(wire, b"value:closed\n")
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


def upload_state(port: int, upload_id: int) -> tuple[int, ...]:
    with Wire(port) as wire:
        wire.send(request("GET", f"/upload-state/{upload_id}", close=True))
        status, _, body = wire.response()
        require(status == 200, f"upload status failed: {status}")
        return tuple(map(int, body.split()))


def wait_upload(port: int, upload_id: int, expected: tuple[int, ...]) -> None:
    deadline = time.monotonic() + 5
    while True:
        actual = upload_state(port, upload_id)
        if actual == expected:
            return
        require(time.monotonic() < deadline, f"upload {upload_id}: {actual}, expected {expected}")


def chunked_head(path: str, extra: bytes = b"") -> bytes:
    return (
        f"POST {path} HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n".encode("ascii")
        + extra + b"\r\n"
    )


def authenticated_uploads(port: int) -> None:
    def check_state(upload_id: int, expected: tuple[int, ...]) -> None:
        deadline = time.monotonic() + 5
        while True:
            with Wire(port) as wire:
                wire.send(request("GET", f"/auth-upload-state/{upload_id}", close=True))
                status, _, body = wire.response()
                require(status == 200, f"auth upload state status: {status}")
                actual = tuple(map(int, body.split()))
            if actual == expected:
                return
            require(time.monotonic() < deadline, f"auth upload {upload_id}: {actual}, expected {expected}")

    cases = (
        (12, b"", 401, 0, 0),
        (13, b"Authorization: Bearer wrong\r\n", 401, 1, 0),
        (14, b"Authorization: Bearer upload-token\r\nauthorization: Bearer upload-token\r\n", 401, 0, 0),
        (15, b"Authorization: Bearer a=b\r\n", 401, 0, 0),
        (16, b"Authorization: Bearer unavailable\r\n", 503, 1, 1),
    )
    for upload_id, auth, status, calls, errors in cases:
        with Wire(port) as wire:
            # No body is sent: the response must precede body consumption or init.
            wire.send(chunked_head(f"/auth-upload/{upload_id}", auth))
            headers = expect_response(
                wire, b"auth unavailable\n" if errors else b"unauthorized\n", status
            )
            require(headers.get(b"connection") == b"close", "auth rejection allowed reuse")
            if not errors:
                require(headers.get(b"www-authenticate") == b"Bearer", "missing bearer challenge")
            wire.eof()
        check_state(upload_id, (0, 0, 0, 0, 0, calls, errors))

    # Already-buffered body and a pipelined request must not bypass rejection.
    with Wire(port) as wire:
        wire.send(request("POST", "/auth-upload/17", b"untrusted") + request("GET", "/"))
        headers = expect_response(wire, b"unauthorized\n", 401)
        require(headers.get(b"connection") == b"close", "buffered rejection allowed reuse")
        wire.eof()
    check_state(17, (0, 0, 0, 0, 0, 0, 0))

    for upload_id, chunked in ((18, False), (19, True)):
        payload = b"authorized upload" * 2048
        auth = b"Authorization: bEaReR   upload-token\r\n"
        with Wire(port) as wire:
            if chunked:
                head = chunked_head(f"/auth-upload/{upload_id}", auth)
            else:
                head = (
                    f"POST /auth-upload/{upload_id} HTTP/1.1\r\nHost: localhost\r\n"
                    f"Content-Length: {len(payload)}\r\n"
                ).encode("ascii") + auth + b"\r\n"
            wire.send(head)
            for offset in range(0, len(payload), 997):
                part = payload[offset : offset + 997]
                framed = f"{len(part):x}\r\n".encode("ascii") + part + b"\r\n" if chunked else part
                wire.send(framed)
            if chunked:
                wire.send(b"0\r\n\r\n")
            wire.send(request("GET", "/", close=True))
            expect_response(wire, b"uploaded\n")
            expect_response(wire, HELLO)
            wire.eof()
        check_state(upload_id, (1, 1, 1, len(payload), 1, 1, 0))


def streaming_uploads(port: int) -> None:
    payload = bytes(range(256)) * 4096
    with Wire(port) as wire:
        wire.send(chunked_head("/upload/0"))
        # The handler must observe a partial wire chunk before its CRLF or final chunk.
        wire.send(f"{len(payload):x};foo=\"a;b\"\r\n".encode("ascii") + payload[:997])
        wait_upload(port, 0, (1, 0, 0, 997, sum(payload[:997]), 0, 0))
        for offset in range(997, len(payload), 4093):
            wire.send(payload[offset : offset + 4093])
        for byte in b"\r\n0\r\nX-Digest: accepted\r\n\r\n":
            wire.send(bytes((byte,)))
        wire.send(request("GET", "/", close=True))
        expect_response(wire, b"uploaded\n")
        expect_response(wire, HELLO)
        wire.eof()
    wait_upload(port, 0, (1, 1, 1, len(payload), sum(payload), 0, 0))

    for upload_id, body in ((1, b"0\r\n\r\n"), (2, None)):
        with Wire(port) as wire:
            wire.send(
                chunked_head(f"/upload/{upload_id}") + body
                if body is not None
                else request("POST", f"/upload/{upload_id}")
            )
            expect_response(wire, b"uploaded\n")
            wire.send(request("GET", "/", close=True))
            expect_response(wire, HELLO)
            wire.eof()
        wait_upload(port, upload_id, (1, 1, 1, 0, 0, 0, 0))

    part = b"multipart\x00payload\xff" * 500
    multipart = (
        b"--BOUND\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"a.bin\"\r\n"
        b"Content-Type: application/octet-stream\r\n\r\n" + part + b"\r\n--BOUND--\r\n"
    )
    with Wire(port) as wire:
        wire.send(chunked_head("/multipart/3", b"Content-Type: multipart/form-data; boundary=BOUND\r\n"))
        for offset in range(0, len(multipart), 7):
            chunk = multipart[offset : offset + 7]
            wire.send(f"{len(chunk):x}\r\n".encode("ascii") + chunk + b"\r\n")
        wire.send(b"0\r\n\r\n" + request("GET", "/", close=True))
        expect_response(wire, b"uploaded\n")
        expect_response(wire, HELLO)
        wire.eof()
    wait_upload(port, 3, (1, 1, 1, len(part), sum(part), 1, 1))


def rejected_uploads(port: int) -> None:
    cases = (
        (4, "/upload/4", b"1\r\naX", 400, 1, ord("a")),
        (5, "/upload/5", b"0\r\nContent-Length: 1\r\n\r\n", 400, 0, 0),
        (6, "/upload/6", b"400001\r\n", 413, 0, 0),
        (7, "/abort/7", b"1\r\na\r\n0\r\n\r\n", 400, 0, 0),
        (8, "/upload/8", b"1;foo=\"bad\r\na\r\n0\r\n\r\n", 400, 0, 0),
        (9, "/upload/9", b"0\r\nX: a\x00b\r\n\r\n", 400, 0, 0),
    )
    for upload_id, path, body, status, length, checksum in cases:
        with Wire(port) as wire:
            wire.send(chunked_head(path) + body)
            actual, headers, _ = wire.response()
            require(actual == status, f"upload {upload_id}: status {actual}, expected {status}")
            require(headers.get(b"connection") == b"close", "invalid upload allowed reuse")
            wire.eof()
        wait_upload(port, upload_id, (1, 1, 0, length, checksum, 0, 0))

    # EOF in a payload or the final trailer terminator must clean up without success.
    for upload_id, body, length, checksum in (
        (10, b"3\r\na", 1, ord("a")),
        (11, b"0\r\nX: yes\r\n\r", 0, 0),
    ):
        with Wire(port) as wire:
            wire.send(chunked_head(f"/upload/{upload_id}") + body)
            wire.socket.shutdown(socket.SHUT_WR)
            wire.eof()
        wait_upload(port, upload_id, (1, 1, 0, length, checksum, 0, 0))


def file_conditions(port: int, path: Path, data: bytes) -> None:
    # Two versions with equal sizes and distinct mtimes within the same second.
    stamp = 1709208000_100000000  # 2024-02-29 12:00:00.1 UTC
    os.utime(path, ns=(stamp, stamp))
    modified = b"Thu, 29 Feb 2024 12:00:00 GMT"
    with Wire(port) as wire:
        wire.send(request("GET", "/file"))
        headers = expect_response(wire, data)
        require(headers.get(b"last-modified") == modified, f"wrong file mtime: {headers!r}")
        tag = headers[b"etag"]
        require(tag.startswith(b'W/"') and tag.endswith(b'"'), "expected weak metadata tag")
        require(headers.get(b"accept-ranges") == b"bytes", "missing byte range support")

        for condition in (
            b"If-Modified-Since: " + modified,
            b"If-Modified-Since: Fri, 01 Mar 2024 00:00:00 GMT",
            b"If-None-Match: *",
            b'If-None-Match: "other", ' + tag[2:],
            b'If-None-Match: "other"\r\nIf-None-Match: ' + tag,
        ):
            wire.send(request("GET", "/file", headers=condition + b"\r\nRange: bytes=1-3\r\n"))
            cached = expect_response(wire, b"", 304)
            require(cached.get(b"etag") == tag, "304 must preserve the validator")
            require(b"content-range" not in cached, "condition must precede range selection")

        for condition in (
            b"If-Modified-Since: Thu, 29 Feb 2024 11:59:59 GMT",
            b"If-Modified-Since: Fri, 31 Feb 2024 12:00:00 GMT",
            b'If-None-Match: "other"\r\nIf-Modified-Since: ' + modified,
        ):
            wire.send(request("GET", "/file", headers=condition + b"\r\n"))
            expect_response(wire, data)

        wire.send(request("HEAD", "/file", headers=b"Range: bytes=2-4\r\n"))
        status, head, _ = wire.response(head_only=True)
        require(status == 200 and b"content-range" not in head, "HEAD must ignore Range")
        require(int(head[b"content-length"]) == len(data), "HEAD must report full size")
        wire.send(request("HEAD", "/file", headers=b"If-None-Match: " + tag + b"\r\n"))
        expect_response(wire, b"", 304)

        updated = b"X" + data[1:]
        path.write_bytes(updated)
        stamp += 500_000_000
        os.utime(path, ns=(stamp, stamp))
        wire.send(request("GET", "/file", headers=b"If-None-Match: " + tag + b"\r\n"))
        fresh = expect_response(wire, updated)
        require(fresh[b"etag"] != tag, "stale validator after subsecond edit")
        require(fresh[b"last-modified"] == modified, "HTTP date lost second precision")
    path.write_bytes(data)


def file_ranges(port: int, path: Path, data: bytes) -> None:
    total = len(data)
    with Wire(port) as wire:
        for spec, start, stop in (
            ("0-0", 0, 1), ("17-90000", 17, 90001), ("31-", 31, total),
            ("-9", total - 9, total), ("-999999", 0, total), ("9-999999", 9, total),
        ):
            wire.send(request("GET", "/file", headers=f"Range: bytes={spec}\r\n".encode()))
            headers = expect_response(wire, data[start:stop], 206)
            expected = f"bytes {start}-{stop - 1}/{total}".encode()
            require(headers.get(b"content-range") == expected, f"incorrect range: {spec}")

        for spec in (f"{total}-", "-0"):
            wire.send(request("GET", "/file", headers=f"Range: bytes={spec}\r\n".encode()))
            rejected = expect_response(wire, b"", 416)
            require(rejected.get(b"content-range") == f"bytes */{total}".encode(), "wrong size")

        for fields in (
            b"Range: items=1-2", b"Range: bytes=1-2,4-5", b"Range: bytes=1-x",
            b"Range: bytes=2-1", b"Range: bytes=1-2\r\nRange: bytes=4-5",
            b'Range: bytes=1-2\r\nIf-Range: "stale"',
            b"Range: bytes=1-2\r\nIf-Range: " + headers[b"etag"],
            b"Range: bytes=1-2\r\nIf-Range: Sun, 06 Nov 1994 08:49:37 GMT",
        ):
            wire.send(request("GET", "/file", headers=fields + b"\r\n"))
            full = expect_response(wire, data)
            require(b"content-range" not in full, f"unexpected partial response: {fields!r}")

        path.write_bytes(b"")
        wire.send(request("GET", "/file") + request("GET", "/file", headers=b"Range: bytes=-1\r\n"))
        expect_response(wire, b"")
        empty = expect_response(wire, b"", 416)
        require(empty.get(b"content-range") == b"bytes */0", "wrong empty file range")
    path.write_bytes(data)


def large_file_and_streams(port: int, static_data: bytes) -> None:
    with Wire(port) as wire:
        wire.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
        wire.send(request("GET", "/large"))
        size = 4 * 1024 * 1024
        pattern = bytes(range(251))
        expect_response(wire, (pattern * (size // 251 + 1))[:size])
        wire.send(request("GET", "/value/before-file") + request("GET", "/file")
                  + request("GET", "/value/after-file"))
        expect_response(wire, b"value:before-file\n")
        expect_response(wire, static_data)
        expect_response(wire, b"value:after-file\n")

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

        wire.send(request("GET", "/stream-failure"))
        expect_response(wire, b"first\nsecond\nthird\n", 503)
        wire.send(request("GET", "/failed-closes") + request("GET", "/stream-closed"))
        expect_response(wire, b"2")
        expect_response(wire, b"3\n")

    with Wire(port) as wire:
        wire.send(request("GET", "/value/before-sse") + request("GET", "/events", close=True))
        expect_response(wire, b"value:before-sse\n")
        status, headers, body = wire.response()
        require(status == 200, f"SSE status: {status}")
        require(
            body.replace(b"\r\n", b"\n") == b"event: ready\ndata: hello\ndata: world\n\n",
            f"SSE event mismatch: {body!r}",
        )
        require(headers.get(b"content-type", b"").startswith(b"text/event-stream"), "bad SSE type")
        wire.eof()


def delayed_sse_half_close(port: int) -> None:
    for half_close in ("none", "before-headers", "after-headers"):
        with Wire(port) as wire:
            wire.send(request("GET", "/events-delayed", close=True))
            if half_close == "before-headers":
                wire.socket.shutdown(socket.SHUT_WR)
            status, headers = wire.head()
            require(status == 200, f"delayed SSE status: {status}")
            require(headers.get(b"transfer-encoding") == b"chunked", "SSE must be chunked")
            if half_close == "after-headers":
                wire.socket.shutdown(socket.SHUT_WR)
            length = int(wire.line(), 16)
            require(
                wire.take(length) == b"event: delayed\r\ndata: after half-close\r\n\r\n",
                f"delayed SSE event missing after {half_close}",
            )
            require(wire.take(2) == b"\r\n", "invalid SSE chunk terminator")
            require(wire.line() == b"0" and wire.line() == b"", "missing final SSE chunk")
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
            request("GET", "/value/before-ws")
            + f"GET {path} HTTP/1.1\r\nHost: localhost\r\n".encode("ascii")
            + b"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
            + b"Sec-WebSocket-Key: " + key + b"\r\n\r\n"
        )
        expect_response(wire, b"value:before-ws\n")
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


def websocket_invalid_close(port: int) -> None:
    def close_count() -> int:
        with Wire(port) as probe:
            probe.send(request("GET", "/ws-closes", close=True))
            status, _, body = probe.response()
            require(status == 200, "WebSocket callback counter unavailable")
            probe.eof()
            return int(body)

    before = close_count()
    with Wire(port) as wire:
        key = base64.b64encode(b"mox-smoke-key123")
        wire.send(
            b"GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
            b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
            b"Sec-WebSocket-Key: " + key + b"\r\n\r\n"
        )
        status, _ = wire.head()
        require(status == 101, "invalid-close WebSocket upgrade failed")
        # First unmask yields illegal 745; a second unmask would turn it into 1000.
        wire.send(bytes.fromhex("88 82 01 01 00 00 03 e8"))
        require(wire.frame() == (8, struct.pack("!H", 1002)), "missing protocol-error Close")
        require(close_count() == before, "invalid Close was delivered as a valid callback")
        # A new valid peer acknowledgement may notify once and finish the handshake.
        send_frame(wire, 8, struct.pack("!H", 1000))
        wire.eof()
    require(close_count() == before + 1, "valid Close acknowledgement was not delivered once")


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
        wire.send(request("GET", "/value/before-proxy")
                  + request("POST", "/proxy?mode=smoke", payload, close=True))
        expect_response(wire, b"value:before-proxy\n")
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


def check_quiescent(port: int) -> dict[str, int]:
    # Read on a single connection so retries cannot create their own backlog.
    with Wire(port) as wire:
        deadline = time.monotonic() + 3
        while True:
            wire.send(request("GET", "/metrics"))
            status, _, body = wire.response()
            require(status == 200, f"metrics failed: {status}")
            counts = json.loads(body)
            # Only the probe itself should remain. Counter reads are not atomic as a group.
            finished = counts["completed_requests"] + counts["aborted_requests"]
            if (counts["active_conns"] == counts["active_requests"] == 1 and
                    counts["total_requests"] == finished + 1):
                require(counts["total_errors"] == 0, f"unexpected handler errors: {counts}")
                return counts
            require(time.monotonic() < deadline, f"resources did not retire: {counts}")
            time.sleep(0.05)


def soak(port: int, data: bytes, seconds: int) -> None:
    """Keep traffic flowing across idle/request deadlines, then check reclamation."""
    def traffic(until: float) -> None:
        while time.monotonic() < until:
            with Wire(port) as wire:
                wire.send(request("GET", "/") + request("POST", "/echo", data[:8192]))
                expect_response(wire, HELLO)
                expect_response(wire, data[:8192])
                wire.send(request("GET", "/file", close=True))
                expect_response(wire, data)
                wire.eof()
            # Limit connection churn and TIME_WAIT usage even in multi-hour runs.
            time.sleep(0.1)

    def deadlines() -> None:
        with Wire(port) as idle, Wire(port) as partial:
            idle.send(request("GET", "/"))
            expect_response(idle, HELLO)
            partial.send(chunked_head("/upload/30") + b"3\r\na")
            sockets = [idle.socket, partial.socket]
            # Progress halfway through must not renew the absolute request deadline.
            require(not select.select(sockets, [], [], 5)[0], "premature disconnect")
            partial.send(b"b")
            require(not select.select(sockets, [], [], 4)[0], "early idle or request timeout")
            limit = time.monotonic() + 4
            idle.deadline = partial.deadline = limit
            idle.eof()
            partial.eof()

    start = time.monotonic()
    end = start + seconds
    timeouts = 0
    half_closes = 0
    with ThreadPoolExecutor(max_workers=4) as pool:
        while time.monotonic() < end:
            until = min(end, time.monotonic() + 15)
            jobs = [pool.submit(traffic, until) for _ in range(3)]
            if until - time.monotonic() >= 11:
                jobs.append(pool.submit(deadlines))
                timeouts += 1
            with Wire(port) as wire:
                wire.send(chunked_head("/upload/31") + b"3\r\na")
                wire.socket.shutdown(socket.SHUT_WR)
                wire.eof()
            half_closes += 1
            for job in jobs:
                job.result()
            counts = check_quiescent(port)
            require(counts["aborted_requests"] == timeouts + half_closes,
                    f"unexpected abort count: {counts}")
            print(f"SOAK elapsed={time.monotonic() - start:.1f}s "
                  f"completed={counts['completed_requests']} aborted={counts['aborted_requests']} "
                  "active=probe-only", flush=True)
    for upload_id, attempts, payload in ((30, timeouts, b"ab"), (31, half_closes, b"a")):
        wait_upload(port, upload_id, (
            attempts, attempts, 0, attempts * len(payload), attempts * sum(payload), 0, 0,
        ))
    print("PASS sustained traffic, deadlines and connection retirement", flush=True)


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
        # Confirm a streaming consumer has borrowed request state before shutdown.
        # Unlike the buffered request above it must also receive exactly one deinit.
        upload = stack.enter_context(Wire(port))
        upload.send(chunked_head("/upload/29") + b"3\r\na")
        wait_upload(port, 29, (1, 0, 0, 1, ord("a"), 0, 0))
        with Wire(port) as wire:
            wire.send(request("POST", "/shutdown", close=True))
            expect_response(wire, b"shutting down\n")
            wire.eof()
        require(child.wait(timeout=8) == 0, "server did not exit cleanly")
        idle.eof()
        partial.eof()
        upload.eof()
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=3):
            raise AssertionError("listener still accepts after server exit")
    except ConnectionRefusedError:
        pass


def run(executable: Path, *, synchronous: bool = False, soak_seconds: int = 0) -> None:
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
                    [str(executable), str(upstream.server_port), str(static_path)]
                    + (["synchronous"] if synchronous else [])
                    + (["soak"] if soak_seconds else []),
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
                watchdog = threading.Timer(90 + soak_seconds, child.kill)
                watchdog.start()
                try:
                    line = ready.get(timeout=15)
                    require(line.startswith(b"READY "), f"invalid ready line: {line!r}")
                    port = int(line.split()[1])
                    require(0 < port < 65536, f"invalid bound port: {port}")
                    if soak_seconds:
                        mode = "synchronous" if synchronous else "worker"
                        print(f"SOAK mode={mode} pid={child.pid}", flush=True)
                        soak(port, static_data, soak_seconds)
                    cases = (
                        ("keepalive and pipelining", lambda: keepalive_pipeline(port)),
                        (
                            "JSON, form, borrowed cookies and redirects",
                            lambda: application_helpers(port),
                        ),
                        ("fragmented and chunked POST", lambda: fragmented_posts(port)),
                        ("pre-body bearer guard and connection isolation", lambda: authenticated_uploads(port)),
                        ("chunked streaming and multipart uploads", lambda: streaming_uploads(port)),
                        ("upload rejection, EOF and cleanup", lambda: rejected_uploads(port)),
                        (
                            "large body, disk file, stream and SSE",
                            lambda: large_file_and_streams(port, static_data),
                        ),
                        ("disk cache validators and HEAD", lambda: file_conditions(
                            port, static_path, static_data)),
                        ("disk ranges and If-Range", lambda: file_ranges(
                            port, static_path, static_data)),
                        ("bounded mixed pipeline and error boundaries", lambda: mixed_pipeline(port)),
                        ("delayed SSE after client write half-close", lambda: delayed_sse_half_close(port)),
                        ("invalid WebSocket Close and valid acknowledgement", lambda: websocket_invalid_close(port)),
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
    parser = argparse.ArgumentParser(description="Run HTTP regression cases in both handler modes.")
    parser.add_argument("executable", type=Path)
    parser.add_argument("--soak-seconds", type=int, default=0,
                        help="additional stability workload per mode (15 to 86400 seconds)")
    args = parser.parse_args()
    if args.soak_seconds and not 15 <= args.soak_seconds <= 86400:
        parser.error("--soak-seconds must be zero or between 15 and 86400")
    executable = args.executable.resolve(strict=True)
    run(executable, soak_seconds=args.soak_seconds)
    run(executable, synchronous=True, soak_seconds=args.soak_seconds)
    print("HTTP io-core smoke passed", flush=True)
