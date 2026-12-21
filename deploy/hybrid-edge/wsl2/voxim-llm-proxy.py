#!/usr/bin/env python3
"""本机 WSL2 侧轻量 TCP 转发：让容器经 host.docker.internal:24655 访问云端 wg0 对端 LLM 网关。"""
import asyncio
import os

LISTEN_HOST = os.environ.get("LLM_PROXY_LISTEN_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("LLM_PROXY_LISTEN_PORT", "24655"))
UPSTREAM_HOST = os.environ.get("LLM_PROXY_UPSTREAM_HOST", "10.99.0.1")
UPSTREAM_PORT = int(os.environ.get("LLM_PROXY_UPSTREAM_PORT", "24655"))


async def pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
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


async def handle(cr: asyncio.StreamReader, cw: asyncio.StreamWriter) -> None:
    try:
        ur, uw = await asyncio.open_connection(UPSTREAM_HOST, UPSTREAM_PORT)
    except Exception:
        cw.close()
        return
    await asyncio.gather(pipe(cr, uw), pipe(ur, cw))


async def main() -> None:
    srv = await asyncio.start_server(handle, LISTEN_HOST, LISTEN_PORT)
    async with srv:
        await srv.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
