#!/usr/bin/env python3
"""Relay TCP connections with added network delay. No root needed.

usage: delay.py LISTEN_PORT TARGET_PORT ROUND_TRIP_MS [BYTES_PER_SECOND [shared]]
Each direction is held for half of the round trip.
BYTES_PER_SECOND caps what flows from the target back to the caller,
for each connection. With "shared", all connections together get that much.
"""
import asyncio, sys

listen, target = int(sys.argv[1]), int(sys.argv[2])
one_way = float(sys.argv[3]) / 2000
rate = float(sys.argv[4]) if len(sys.argv) > 4 else 0
one_link = asyncio.Lock() if sys.argv[5:] == ["shared"] else None

async def pipe(reader, writer, cap=0):
    # A capped queue is bounded, so a slow link pushes back on the sender.
    queue, loop = asyncio.Queue(16 if cap else 0), asyncio.get_running_loop()

    async def read():
        try:
            while data := await reader.read(65536):
                await queue.put((loop.time() + one_way, data))
        finally:
            await queue.put((0, None))

    async def write():
        while True:
            due, data = await queue.get()
            if data is None:
                return writer.close()
            if (wait := due - loop.time()) > 0:
                await asyncio.sleep(wait)
            if cap and one_link:
                async with one_link:
                    await asyncio.sleep(len(data) / cap)
            elif cap:
                await asyncio.sleep(len(data) / cap)
            writer.write(data)
            await writer.drain()

    await asyncio.gather(read(), write())

async def handle(reader, writer):
    up_reader, up_writer = await asyncio.open_connection("127.0.0.1", target)
    await asyncio.gather(pipe(reader, up_writer), pipe(up_reader, writer, rate),
                         return_exceptions=True)

async def main():
    server = await asyncio.start_server(handle, "127.0.0.1", listen)
    await server.serve_forever()

asyncio.run(main())
