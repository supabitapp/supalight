import argparse
import contextlib
import csv
import http.client
import socket
import subprocess
import sys
import time

from cycles import NODE, order


PAYLOAD = b"a" * (8 * 1024 * 1024)
SMALL = b"b" * 32
EXPECTED = {"connect": SMALL, "keepalive": SMALL, "download": PAYLOAD, "upload": str(len(PAYLOAD)).encode()}
SERVER = """
const http = require("node:http")
const body = Buffer.alloc(8 * 1024 * 1024, 97)
const short = Buffer.alloc(32, 98)
const server = http.createServer((req, res) => {
    const send = value => {
        res.writeHead(200, {"Content-Length": value.length})
        res.end(value)
    }
    if (req.method === "POST") {
        let bytes = 0
        req.on("data", chunk => { bytes += chunk.length })
        req.on("end", () => send(Buffer.from(String(bytes))))
    } else send(req.url === "/large" ? body : short)
})
server.keepAliveTimeout = 60000
server.listen(9400, "0.0.0.0", () => console.log("ready"))
"""


@contextlib.contextmanager
def server(endpoint):
    def docker(*args):
        return subprocess.check_output(["docker", "--host", endpoint, *args], text=True, timeout=30).strip()

    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    container = docker("run", "-d", "--platform=linux/arm64", "--pull=never",
                       "-p", f"127.0.0.1:{port}:9400", NODE, "node", "-e", SERVER)
    try:
        deadline = time.monotonic() + 15
        while "ready" not in docker("logs", container):
            if time.monotonic() > deadline:
                raise RuntimeError(f"{endpoint} did not start the HTTP server")
            time.sleep(0.1)
        with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=10)) as connection:
            yield connection
    finally:
        docker("rm", "-f", container)


def measure(connection, workload):
    start = time.perf_counter_ns()
    if workload == "connect":
        connection = http.client.HTTPConnection(connection.host, connection.port, timeout=10)
        connection.request("GET", "/", headers={"Connection": "close"})
    elif workload == "upload":
        connection.request("POST", "/", body=PAYLOAD)
    else:
        connection.request("GET", "/large" if workload == "download" else "/")
    response = connection.getresponse()
    data = response.read()
    if workload == "connect":
        connection.close()
    elapsed = (time.perf_counter_ns() - start) / 1e6
    if response.status != 200 or data != EXPECTED[workload]:
        raise RuntimeError(f"{workload} returned HTTP {response.status}, {len(data)} bytes")
    return round(elapsed, 4), len(PAYLOAD) if workload == "upload" else len(data)


def main():
    parser = argparse.ArgumentParser(description="Measure HTTP through published TCP ports on Mac loopback.")
    parser.add_argument("engine", nargs="+", metavar="NAME=unix:///path/to/docker.sock")
    parser.add_argument("--rounds", type=int, default=60)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    endpoints = {}
    for endpoint in args.engine:
        label, _, url = endpoint.partition("=")
        if not label or label in endpoints or not url.startswith("unix:///"):
            parser.error("give each absolute Unix socket a unique name")
        endpoints[label] = url
    with contextlib.ExitStack() as stack:
        connections = {name: stack.enter_context(server(url)) for name, url in endpoints.items()}
        writer = csv.writer(sys.stdout, lineterminator="\n")
        writer.writerow(["engine", "workload", "network", "round", "position", "total_ms", "bytes"])
        for trial in range(args.rounds + 1):
            for workload in EXPECTED:
                for position, name in enumerate(order(list(connections), trial), 1):
                    elapsed, size = measure(connections[name], workload)
                    writer.writerow([name, workload, "tcp4", trial, position, elapsed, size])
            sys.stdout.flush()


if __name__ == "__main__":
    main()
