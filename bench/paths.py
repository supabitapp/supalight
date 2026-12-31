import argparse
import hashlib
import http.client
import os
import socket
import statistics
import subprocess
import time

from cycles import NODE


GIB = 1 << 30
NETWORK = f"paths-{os.getpid()}"
SERVER = """
const http = require("node:http"), crypto = require("node:crypto")
const block = crypto.randomBytes(64 << 20)
const sent = crypto.createHash("sha256")
for (let i = 0; i < 16; i++) sent.update(block)
const digest = sent.digest("hex")
let chunks = []
http.createServer((req, res) => {
    if (req.method === "POST") {
        chunks = []
        req.on("data", chunk => chunks.push(chunk))
        req.on("end", () => res.end(String(chunks.reduce((n, c) => n + c.length, 0))))
    } else if (req.url === "/down") {
        res.writeHead(200, {"Content-Length": 16 * block.length, "X-Digest": digest})
        let left = 16
        const more = () => {
            while (left && res.write(block)) left--
            if (!left) return res.end()
            left--
            res.once("drain", more)
        }
        more()
    } else if (req.url === "/sum") {
        const hash = crypto.createHash("sha256")
        chunks.forEach(chunk => hash.update(chunk))
        chunks = []
        res.end(hash.digest("hex"))
    } else res.end(req.socket.remoteAddress)
}).listen(9400, "::", () => console.log("ready"))
"""


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=60).strip()


def serve(name, address, *flags):
    with socket.socket(socket.AF_INET6 if ":" in address else socket.AF_INET) as probe:
        probe.bind((address, 0))
        port = probe.getsockname()[1]
    host = f"[{address}]" if ":" in address else address
    docker("run", "-d", "--pull=never", "--name", f"{NETWORK}-{name}", *flags, "-p", f"{host}:{port}:9400", NODE, "node", "-e", SERVER)
    deadline = time.monotonic() + 30
    while "ready" not in docker("logs", f"{NETWORK}-{name}"):
        if time.monotonic() > deadline:
            raise RuntimeError(f"{name} did not start")
        time.sleep(0.1)
    return address, port


def download(target):
    buffer = bytearray(GIB)
    view = memoryview(buffer)
    with socket.create_connection(target, timeout=60) as client:
        client.sendall(b"GET /down HTTP/1.1\r\nHost: bench\r\nConnection: close\r\n\r\n")
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            byte = client.recv(1)
            if not byte:
                raise RuntimeError("the server closed before its headers ended")
            head += byte
        start = time.perf_counter()
        received = 0
        while received < GIB:
            count = client.recv_into(view[received:], GIB - received)
            if not count:
                raise RuntimeError("download ended early")
            received += count
        elapsed = time.perf_counter() - start
    if f"X-Digest: {hashlib.sha256(buffer).hexdigest()}".encode() not in head:
        raise RuntimeError("download checksum differs")
    return 1024 / elapsed


def upload(target, payload, digest):
    with socket.create_connection(target, timeout=60) as client:
        start = time.perf_counter()
        client.sendall(b"POST / HTTP/1.1\r\nHost: bench\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % GIB)
        client.sendall(payload)
        with client.makefile("rb") as reply:
            answer = reply.read()
        elapsed = time.perf_counter() - start
    if not answer.endswith(str(GIB).encode()) or fetch(target, "/sum")[1] != digest:
        raise RuntimeError("upload length or checksum differs")
    return 1024 / elapsed


def fetch(target, path="/"):
    start = time.perf_counter()
    connection = http.client.HTTPConnection(*target, timeout=30)
    try:
        connection.request("GET", path)
        body = connection.getresponse().read().decode()
    finally:
        connection.close()
    return time.perf_counter() - start, body


def connections(target, count):
    start = time.perf_counter()
    samples = [fetch(target) for _ in range(count)]
    total = time.perf_counter() - start
    times = sorted(sample[0] for sample in samples)
    sources = {}
    for _, source in samples:
        sources[source] = sources.get(source, 0) + 1
    return count / total, statistics.median(times) * 1e6, times[count * 99 // 100] * 1e6, sources


def main():
    parser = argparse.ArgumentParser(description="Compare the direct route and virtio sockets on published TCP ports.")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--connections", type=int, default=1000)
    args = parser.parse_args()
    names = ("direct", "vsock")
    docker("network", "create", "--ipv6", "--ipv4=false", NETWORK)
    try:
        targets = {"direct": serve("direct", "127.0.0.1"), "vsock": serve("vsock", "::1", "--network", NETWORK)}
        payload = os.urandom(64 << 20) * 16
        digest = hashlib.sha256(payload).hexdigest()
        for target in targets.values():
            download(target)
        for trial in range(args.rounds):
            for name in names:
                print(f"{name} round {trial}: download {download(targets[name]):.0f} MiB/s, "
                      f"upload {upload(targets[name], payload, digest):.0f} MiB/s", flush=True)
        for trial in range(args.rounds):
            for name in names:
                rate, median, slow, sources = connections(targets[name], args.connections)
                print(f"{name} round {trial}: {rate:.0f} connections/s, median {median:.0f} us, p99 {slow:.0f} us, "
                      f"peers seen by the container {sources}", flush=True)
    finally:
        subprocess.run(["docker", "rm", "-f", *(f"{NETWORK}-{name}" for name in names)], capture_output=True)
        docker("network", "rm", NETWORK)


if __name__ == "__main__":
    main()
