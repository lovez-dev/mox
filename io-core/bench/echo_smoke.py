#!/usr/bin/env python3
"""Verify fragmented, half-closed TCP echo traffic against a native Mox server."""

import argparse
import concurrent.futures
import queue
import socket
import subprocess
import sys
import threading


def run(server, clients, timeout):
    process = subprocess.Popen(
        [str(server), "0", str(clients + 4), "4096"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    ready = queue.Queue(maxsize=1)

    def read_ready():
        try:
            ready.put(process.stderr.readline())
        except OSError as error:
            ready.put(error)

    reader = threading.Thread(target=read_ready, daemon=True)
    reader.start()
    try:
        try:
            line = ready.get(timeout=timeout)
        except queue.Empty as error:
            raise TimeoutError("server did not report readiness") from error
        if isinstance(line, Exception):
            raise RuntimeError(f"could not read server readiness: {line}")
        if not line.startswith("READY "):
            raise RuntimeError(f"server exited without readiness: {line.rstrip()!r}, exit={process.poll()}")
        port = int(line.split()[1])

        def exchange(index):
            payload = bytes((index * 31 + position * 17) & 0xFF
                            for position in range(index * 43 + 1))
            with socket.create_connection(("127.0.0.1", port), timeout=timeout) as stream:
                stream.settimeout(timeout)
                fragment = 7 + index
                for offset in range(0, len(payload), fragment):
                    stream.sendall(payload[offset:offset + fragment])
                stream.shutdown(socket.SHUT_WR)
                response = bytearray()
                while True:
                    chunk = stream.recv(4096)
                    if not chunk:
                        break
                    response.extend(chunk)
                if response != payload:
                    raise AssertionError(
                        f"client {index}: echo mismatch ({len(response)} != {len(payload)} bytes)"
                    )

        with concurrent.futures.ThreadPoolExecutor(max_workers=clients) as executor:
            list(executor.map(exchange, range(clients)))
        print(
            f"native echo protocol smoke passed: {clients} concurrent clients; "
            "fragmented writes, half-close, verified payloads and EOF"
        )
    finally:
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)
        if process.stderr is not None:
            process.stderr.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server")
    parser.add_argument("--clients", type=int, default=12)
    parser.add_argument("--timeout", type=float, default=5.0)
    args = parser.parse_args()
    if args.clients < 1 or args.timeout <= 0:
        parser.error("--clients and --timeout must be positive")
    try:
        run(args.server, args.clients, args.timeout)
    except Exception as error:  # show an actionable failure in CI logs
        print(f"native echo protocol smoke failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
