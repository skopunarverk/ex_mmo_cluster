#!/usr/bin/env python3
"""本机 WSL2 侧轻量 TCP 转发：让容器经 host.docker.internal:24655 访问云端 wg0 对端 LLM 网关。"""
import asyncio
import os
import sys

LISTEN_HOST = os.environ.get("LLM_PROXY_LISTEN_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("LLM_PROXY_LISTEN_PORT", "24655"))
UPSTREAM_HOST = os.environ.get("LLM_PROXY_UPSTREAM_HOST", "10.99.0.1")
UPSTREAM_PORT = int(os.environ.get("LLM_PROXY_UPSTREAM_PORT", "24655"))


async def pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
    writer.write_eof()


async def handle(cr: asyncio.StreamReader, cw: asyncio.StreamWriter) -> None:
    writers = [cw]
    tasks = []
    try:
        ur, uw = await asyncio.wait_for(
            asyncio.open_connection(UPSTREAM_HOST, UPSTREAM_PORT), timeout=10
        )
        writers.append(uw)
        tasks = [asyncio.create_task(pipe(cr, uw)), asyncio.create_task(pipe(ur, cw))]
        await asyncio.gather(*tasks)
    except (OSError, asyncio.TimeoutError, RuntimeError) as exc:
        print(f"llm_proxy warning error={type(exc).__name__}", file=sys.stderr)
    finally:
        for task in tasks:
            task.cancel()
        for writer in writers:
            writer.close()
        await asyncio.gather(*tasks, return_exceptions=True)
        for writer in writers:
            try:
                await writer.wait_closed()
            except OSError as exc:
                print(f"llm_proxy close error={type(exc).__name__}", file=sys.stderr)


async def main() -> None:
    srv = await asyncio.start_server(handle, LISTEN_HOST, LISTEN_PORT)
    async with srv:
        await srv.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
