import os
import socket
import sys
import time
from concurrent.futures import ThreadPoolExecutor

from network import docker, lan


ECHO = """
const server = require("node:dgram").createSocket("udp4")
server.on("message", (data, peer) => server.send(data, peer.port, peer.address))
server.bind(9000, "0.0.0.0", () => {
    server.setRecvBufferSize(4 * 1024 * 1024)
    console.log("ready")
})
"""


def exercise(port, index, sizes):
    family, address = [(socket.AF_INET6, "::1"), (socket.AF_INET, "127.0.0.1"), (socket.AF_INET, lan())][index % 3]
    with socket.socket(family, socket.SOCK_DGRAM) as client:
        client.settimeout(3)
        for option in (socket.SO_SNDBUF, socket.SO_RCVBUF):
            client.setsockopt(socket.SOL_SOCKET, option, 262144)
        client.connect((address, port))
        for size in sizes:
            message = os.urandom(size)
            client.send(message)
            if client.recv(65536) != message:
                raise RuntimeError(f"wrong datagram for client {index}, size {size}")


def shared_port(port):
    with socket.socket(type=socket.SOCK_DGRAM) as near, socket.socket(type=socket.SOCK_DGRAM) as far:
        near.bind(("127.0.0.1", 0))
        far.bind((lan(), near.getsockname()[1]))
        for client in (near, far):
            client.settimeout(3)
            client.connect((client.getsockname()[0], port))
        for _ in range(8):
            near.send(b"near")
            far.send(b"far")
            if near.recv(16) != b"near" or far.recv(16) != b"far":
                raise RuntimeError("two clients on one port number received each other's replies")


def main(image, platform):
    container = docker("run", "-d", "--pull=never", "--platform", platform, "-p", "9000/udp", image,
                       "node", "-e", ECHO)
    try:
        deadline = time.monotonic() + 30
        while docker("logs", container) != "ready":
            if time.monotonic() > deadline:
                raise RuntimeError("UDP echo server did not start")
            time.sleep(0.1)
        port = int(docker("port", container, "9000/udp").splitlines()[0].split(":")[-1])
        for index in range(3):
            exercise(port, index, [0, 1, 8192, 49000, 65507, 256])
        shared_port(port)
        with ThreadPoolExecutor(max_workers=8) as clients:
            list(clients.map(lambda i: exercise(port, i, [16, 1452, 8192, 128]), range(64)))
        reply = docker("run", "--rm", "--network=host", "alpine:3.23", "sh", "-ec",
                       f"echo guest | nc -u -w 1 127.0.0.1 {port}")
        if reply != "guest":
            raise RuntimeError("UDP guest forwarding failed")
    finally:
        docker("rm", "-f", container)


if __name__ == "__main__":
    main(*sys.argv[1:])
