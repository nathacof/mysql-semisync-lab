#!/usr/bin/env python3
"""A tiny network-partition simulator for the raft experiments. No root needed.

It relays TCP connections and knows which "host" is at each end. Host 1 is the
primary's host: orchestrator node 1 and the primary's mysqld. While the file
<dir>/isolated exists, bytes between host 1 and anyone else are held, not
refused, which is how a cut cable looks: connections stay open and time out.

usage: netsim.py DIR LISTEN:TARGET:dst1|dst0 ... --host1 PIDFILE ...
"""
import asyncio, os, sys

args = sys.argv[1:]
DIR = args.pop(0)
split = args.index("--host1")
routes = [a.split(":") for a in args[:split]]
host1_pidfiles = args[split + 1:]

def host1_inodes():
    inodes = set()
    for pidfile in host1_pidfiles:
        try:
            fds = "/proc/%d/fd" % int(open(pidfile).read())
            for fd in os.listdir(fds):
                try:
                    link = os.readlink(os.path.join(fds, fd))
                except OSError:
                    continue
                if link.startswith("socket:["):
                    inodes.add(link[8:-1])
        except (OSError, ValueError):
            pass
    return inodes

def from_host1(client_port, listen_port):
    """Does the process at the other end of this connection live on host 1?"""
    mine = host1_inodes()
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        for line in open(table).readlines()[1:]:
            f = line.split()
            if (int(f[1].split(":")[1], 16) == client_port
                    and int(f[2].split(":")[1], 16) == listen_port):
                return f[9] in mine
    return False

def cut(crosses):
    return crosses and os.path.exists(os.path.join(DIR, "isolated"))

async def pump(reader, writer, crosses):
    try:
        while True:
            data = await reader.read(65536)
            while cut(crosses):
                await asyncio.sleep(0.1)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except OSError:
        pass
    finally:
        writer.close()

def handler(listen, target, dst1):
    async def handle(reader, writer):
        src1 = from_host1(writer.get_extra_info("peername")[1], listen)
        crosses = src1 != dst1
        while cut(crosses):
            if reader.at_eof():
                return writer.close()
            await asyncio.sleep(0.1)
        try:
            up_reader, up_writer = await asyncio.open_connection("127.0.0.1", target)
        except OSError:
            return writer.close()
        await asyncio.gather(pump(reader, up_writer, crosses),
                             pump(up_reader, writer, crosses))
    return handle

async def main():
    servers = [await asyncio.start_server(handler(int(l), int(t), d == "dst1"),
                                          "127.0.0.1", int(l)) for l, t, d in routes]
    await asyncio.gather(*(s.serve_forever() for s in servers))

asyncio.run(main())
