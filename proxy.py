#!/usr/bin/env python3
"""Forest Max relay front-door.

Render (like every HTTP host) talks HTTP to the container port. A pure Godot
WebSocket server never answers a plain GET, so the platform health check fails and
clients get 502. This proxy sits on $PORT and:
  * answers any non-WebSocket request with 200 OK ("relay is running")
  * pipes a WebSocket upgrade byte-for-byte to the Godot server
No third-party packages needed.
"""
import asyncio
import os
import sys

UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = int(os.environ.get("WS_PORT", "9081"))
LISTEN_PORT = int(os.environ.get("PORT", "9080"))
BODY = b"Forest Max relay is running\n"


async def _pipe(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def handle(reader, writer):
    try:
        head = b""
        while b"\r\n\r\n" not in head and len(head) < 16384:
            chunk = await reader.read(4096)
            if not chunk:
                break
            head += chunk
        if not head:
            return
        if b"upgrade: websocket" in head.lower():
            up_r, up_w = await asyncio.open_connection(UPSTREAM_HOST, UPSTREAM_PORT)
            up_w.write(head)
            await up_w.drain()
            await asyncio.gather(_pipe(reader, up_w), _pipe(up_r, writer))
        else:
            resp = (b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
                    b"Content-Length: " + str(len(BODY)).encode() + b"\r\n"
                    b"Cache-Control: no-store\r\nConnection: close\r\n\r\n" + BODY)
            writer.write(resp)
            await writer.drain()
    except Exception as exc:
        sys.stderr.write("proxy error: %r\n" % (exc,))
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def main():
    server = await asyncio.start_server(handle, "0.0.0.0", LISTEN_PORT)
    print("[proxy] listening on 0.0.0.0:%d -> ws %s:%d" % (LISTEN_PORT, UPSTREAM_HOST, UPSTREAM_PORT), flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
