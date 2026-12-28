#!/usr/bin/env python3
"""Relay TCP connections with added network delay. No root needed.

usage: delay.py LISTEN_PORT TARGET_PORT ROUND_TRIP_MS
Each direction is held for half of the round trip.
"""
import asyncio, sys

listen, target = int(sys.argv[1]), int(sys.argv[2])
one_way = float(sys.argv[3]) / 2000

async def pipe(reader, writer):
    queue, loop = asyncio.Queue(), asyncio.get_running_loop()

    async def read():
        try:
            while data := await reader.read(65536):
                queue.put_nowait((loop.time() + one_way, data))
        finally:
            queue.put_nowait((0, None))

    async def write():
        while True:
            due, data = await queue.get()
            if data is None:
                return writer.close()
            if (wait := due - loop.time()) > 0:
                await asyncio.sleep(wait)
            writer.write(data)
            await writer.drain()

    await asyncio.gather(read(), write())

async def handle(reader, writer):
    up_reader, up_writer = await asyncio.open_connection("127.0.0.1", target)
    await asyncio.gather(pipe(reader, up_writer), pipe(up_reader, writer),
                         return_exceptions=True)

async def main():
    server = await asyncio.start_server(handle, "127.0.0.1", listen)
    await server.serve_forever()

asyncio.run(main())
