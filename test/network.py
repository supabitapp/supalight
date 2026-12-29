import socket
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=30).strip()


def published():
    container = docker(
        "run", "-d", "--pull=never", "-p", "8080", "alpine:3.23", "sh", "-ec",
        "while :; do echo ready | nc -l -p 8080; done",
    )
    try:
        mapping = docker("port", container, "8080/tcp").splitlines()
        port = int(next(row for row in mapping if row.startswith("0.0.0.0:")).split(":")[1])
        for address in ("127.0.0.1", "::1"):
            deadline = time.monotonic() + 8
            while True:
                try:
                    with socket.create_connection((address, port), timeout=2) as client:
                        with client.makefile("rb") as response:
                            if response.readline() == b"ready\n":
                                break
                except OSError:
                    pass
                if time.monotonic() > deadline:
                    raise RuntimeError(f"no response from {address} on {port}")
                time.sleep(0.05)
    finally:
        docker("rm", "-f", container)
    with socket.socket() as released:
        released.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        released.bind(("127.0.0.1", port))


def callback():
    with socket.socket() as server, ThreadPoolExecutor(1) as pool:
        server.settimeout(10)
        server.bind(("127.0.0.1", 0))
        server.listen()
        port = server.getsockname()[1]
        result = pool.submit(
            docker, "run", "--rm", "--pull=never", "--add-host=host.docker.internal:host-gateway",
            "alpine:3.23", "sh", "-ec", f"echo request | nc -w 5 host.docker.internal {port}",
        )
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
    callback()
