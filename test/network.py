import secrets
import select
import socket
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, HTTPServer


IMAGE = "alpine:3.23"
SERVER = ["sh", "-ec", "while :; do echo ready | nc -l -p 8080; done"]


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=30).strip()


def expect_ready(address, port):
    deadline = time.monotonic() + 8
    while True:
        try:
            with socket.create_connection((address, port), timeout=2) as client:
                client.shutdown(socket.SHUT_WR)
                with client.makefile("rb") as response:
                    if response.readline() == b"ready\n":
                        return
        except OSError:
            pass
        if time.monotonic() > deadline:
            raise RuntimeError(f"no response from {address} on {port}")
        time.sleep(0.05)


def published():
    container = docker("run", "-d", "--pull=never", "-p", "8080", IMAGE, *SERVER)
    try:
        mapping = docker("port", container, "8080/tcp").splitlines()
        port = int(next(row for row in mapping if row.startswith("0.0.0.0:")).split(":")[1])
        for address in ("127.0.0.1", "::1"):
            expect_ready(address, port)
    finally:
        docker("rm", "-f", container)
    with socket.socket() as released:
        released.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        released.bind(("127.0.0.1", port))


def conflict(protocol):
    kind = socket.SOCK_DGRAM if protocol == "udp" else socket.SOCK_STREAM
    with socket.socket(type=kind) as busy:
        busy.bind(("127.0.0.1", 0))
        if protocol == "tcp":
            busy.listen()
        port = busy.getsockname()[1]
        mapping = f"127.0.0.1:{port}:8080/{protocol}"
        container = docker("create", "--pull=never", "-p", mapping, IMAGE, *SERVER)
        try:
            result = subprocess.run(["docker", "start", container], capture_output=True, timeout=10)
            if not result.returncode or b"bind Mac loopback" not in result.stderr:
                raise RuntimeError(f"expected Mac port conflict: {result.stderr!r}")
            busy.close()
            docker("start", container)
            for _ in range(2):
                if protocol == "tcp":
                    expect_ready("127.0.0.1", port)
                else:
                    with socket.socket(type=kind) as other:
                        try:
                            other.bind(("127.0.0.1", port))
                        except OSError:
                            pass
                        else:
                            raise RuntimeError("UDP port was not reserved")
                docker("restart", "-t", "0", container)
        finally:
            docker("rm", "-f", container)


def datagram(address, family):
    container = docker("run", "-d", "--pull=never", "-p", "9000/udp", IMAGE,
                       "nc", "-ul", "-p", "9000", "-e", "/bin/cat")
    try:
        mapping = docker("port", container, "9000/udp")
        port = int(mapping.splitlines()[0].split(":")[-1])
        with socket.socket(family, socket.SOCK_DGRAM) as client:
            client.settimeout(0.25)
            client.connect((address, port))
            message = bytes(range(256)) * 4
            for _ in range(12):
                client.send(message)
                try:
                    if client.recv(2048) == message:
                        break
                except (ConnectionRefusedError, socket.timeout):
                    continue
            else:
                raise RuntimeError(f"No datagram reply on {address}")
    finally:
        docker("rm", "-f", container)
    with socket.socket(family, socket.SOCK_DGRAM) as released:
        released.bind((address, port))


def git_context():
    repo = f"/{secrets.token_hex(12)}.git"
    discovered = False

    class MissingRepository(BaseHTTPRequestHandler):
        timeout = 5

        def do_GET(self):
            nonlocal discovered
            if self.path == f"{repo}/info/refs?service=git-upload-pack":
                discovered = True
            self.send_response_only(404)
            self.end_headers()

    with HTTPServer(("127.0.0.1", 0), MissingRepository) as server, ThreadPoolExecutor(1) as pool:
        url = f"http://192.0.2.254:{server.server_port}{repo}#smoke"
        serving = pool.submit(server.serve_forever, 0.05)
        try:
            result = subprocess.run(
                ["docker", "buildx", "build", "--builder", "default", "--network=none", "--pull=false", url],
                capture_output=True, timeout=30,
            )
        finally:
            server.shutdown()
            serving.result()
    if result.returncode <= 0 or not discovered:
        raise RuntimeError(f"expected Git discovery for a missing repository: {result.stderr!r}")


def listen():
    server = socket.socket()
    server.settimeout(10)
    server.bind(("127.0.0.1", 0))
    server.listen()
    return server


def callback(server, *flags, allowed=True, host="host.docker.internal"):
    with ThreadPoolExecutor(1) as pool:
        port = server.getsockname()[1]
        result = pool.submit(
            docker, "run", "--rm", "--pull=never", *flags, IMAGE, "sh", "-ec",
            f"echo request | nc -w 3 {host} {port} || true",
        )
        if not allowed:
            response = result.result()
            if response or select.select([server], [], [], 0.2)[0]:
                raise RuntimeError("denied callback reached the host")
            return
        client, _ = server.accept()
        with client, client.makefile("rb") as request:
            client.settimeout(5)
            if request.readline() != b"request\n":
                raise RuntimeError("callback payload did not arrive")
            client.sendall(b"response\n")
        if result.result() != "response":
            raise RuntimeError("callback response did not arrive")


if __name__ == "__main__":
    published()
    git_context()
    conflict("tcp")
    conflict("udp")
    datagram("127.0.0.1", socket.AF_INET)
    datagram("::1", socket.AF_INET6)
    with listen() as server:
        callback(server)
        callback(server, "--add-host=host.docker.internal:host-gateway")
        network = docker("network", "create", f"test-{server.getsockname()[1]}")
        try:
            callback(server, "--network", network)
        finally:
            docker("network", "rm", network)
