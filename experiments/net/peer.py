"""Measures a link between two private networks.

peer.py serve PORT                    answer on every address
peer.py rtt  PORT FROM TO             median round trip of 21 small messages, in milliseconds
peer.py rate PORT FROM TO BYTES       bytes per second that TO can send to FROM
"""
import os
import signal
import socket
import sys
import threading
import time


def serve(port):
    def talk(c):
        try:
            while data := c.recv(65536):
                if data[:1] == b"S":
                    left, block = int(data[1:]), b"x" * 65536
                    while left > 0:
                        c.sendall(block[:min(left, 65536)])
                        left -= 65536
                else:
                    c.sendall(data)
        except OSError:
            pass
    listener = socket.create_server(("0.0.0.0", port))
    while True:
        threading.Thread(target=talk, args=(listener.accept()[0],), daemon=True).start()


mode, port = sys.argv[1], int(sys.argv[2])
if mode == "serve":
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))   # so that the shell has nothing to report
    serve(port)
c = socket.create_connection((sys.argv[4], port), timeout=30, source_address=(sys.argv[3], 0))
if mode == "rate":
    want, got, start = int(sys.argv[5]), 0, time.perf_counter()
    c.sendall(b"S%d" % want)
    while got < want:
        got += len(c.recv(65536))
    print(int(want / (time.perf_counter() - start)))
elif mode == "rtt":
    times = []
    for _ in range(21):
        start, got = time.perf_counter(), 0
        c.sendall(b"e" * 200)
        while got < 200:
            got += len(c.recv(200))
        times.append((time.perf_counter() - start) * 1000)
    print("%.2f" % sorted(times)[10])
