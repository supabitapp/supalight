import contextlib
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


def lan():
    with socket.socket(type=socket.SOCK_DGRAM) as probe:
        probe.connect(("192.0.2.1", 9))
        return probe.getsockname()[0]


def expect_refused(address, port):
    try:
        socket.create_connection((address, port), timeout=2).close()
    except ConnectionRefusedError:
        return
    raise RuntimeError(f"{address} accepted a connection on {port}")


@contextlib.contextmanager
def serving(mapping):
    container = docker("run", "-d", "--pull=never", "-p", mapping, IMAGE, *SERVER)
    try:
        yield int(docker("port", container, "8080/tcp").splitlines()[0].rsplit(":", 1)[1])
    finally:
        docker("rm", "-f", container)


def published():
    with serving("8080") as port:
        if port < 40000:
            raise RuntimeError(f"Docker chose port {port} from the range other engines use")
        for address in ("127.0.0.1", "::1", lan()):
            expect_ready(address, port)
    with socket.socket() as released:
        released.bind(("0.0.0.0", port))


def scoped():
    for bound, closed in (("127.0.0.1", lan()), (lan(), "127.0.0.1"), ("[::1]", "127.0.0.1")):
        with serving(f"{bound}::8080") as port:
            expect_ready(bound.strip("[]"), port)
            expect_refused(closed, port)


def refused(mapping, reason):
    result = subprocess.run(["docker", "run", "--rm", "--pull=never", "-p", mapping, IMAGE, "true"],
                            capture_output=True, timeout=30)
    if not result.returncode or reason.encode() not in result.stderr:
        raise RuntimeError(f"expected {reason} for {mapping}: {result.stderr!r}")


def privileged():
    for port in range(1023, 900, -1):
        with socket.socket() as free:
            try:
                free.bind(("0.0.0.0", port))
            except OSError:
                continue
        break
    with serving(f"{port}:8080"):
        expect_ready(lan(), port)
    refused(f"127.0.0.1:{port}:8080", f"bind 127.0.0.1:{port} on the Mac: Permission denied")


def conflict(protocol, address):
    kind = socket.SOCK_DGRAM if protocol == "udp" else socket.SOCK_STREAM
    with socket.socket(type=kind) as busy:
        busy.bind((address, 0))
        if protocol == "tcp":
            busy.listen()
        port = busy.getsockname()[1]
        mapping = f"{address}:{port}:8080/{protocol}"
        container = docker("create", "--pull=never", "-p", mapping, IMAGE, *SERVER)
        try:
            result = subprocess.run(["docker", "start", container], capture_output=True, timeout=10)
            if not result.returncode or f"bind {address}:{port} on the Mac: Address in use".encode() not in result.stderr:
                raise RuntimeError(f"expected Mac port conflict: {result.stderr!r}")
            busy.close()
            docker("start", container)
            for _ in range(2):
                if protocol == "tcp":
                    expect_ready(lan() if address == "0.0.0.0" else address, port)
                else:
                    with socket.socket(type=kind) as other:
                        try:
                            other.bind((address, port))
                        except OSError:
                            pass
                        else:
                            raise RuntimeError("UDP port was not reserved")
                docker("restart", "-t", "0", container)
        finally:
            docker("rm", "-f", container)


def datagram(address, family, bound="", reachable=True):
    container = docker("run", "-d", "--pull=never", "-p", f"{bound}9000/udp", IMAGE,
                       "nc", "-ul", "-p", "9000", "-e", "/bin/cat")
    try:
        mapping = docker("port", container, "9000/udp")
        port = int(mapping.splitlines()[0].split(":")[-1])
        with socket.socket(family, socket.SOCK_DGRAM) as client:
            client.settimeout(0.25)
            client.connect((address, port))
            message = bytes(range(256)) * 4
            for _ in range(12 if reachable else 4):
                try:
                    client.send(message)
                    if client.recv(2048) == message:
                        break
                except (ConnectionRefusedError, socket.timeout):
                    continue
            else:
                reachable = not reachable
            if not reachable:
                raise RuntimeError(f"Unexpected datagram outcome on {address} for {bound or 'every address'}")
    finally:
        docker("rm", "-f", container)
    if not bound:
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


def refused_upload(server):
    upload = f"nc host.docker.internal {server.getsockname()[1]} -e sh -c 'head -c 8388608 /dev/zero 2>/dev/null; cat >/answer'; cat /answer"
    for _ in range(8):
        with ThreadPoolExecutor(1) as pool:
            answer = pool.submit(docker, "run", "--rm", "--pull=never", IMAGE, "sh", "-c", upload)
            client, _ = server.accept()
            with client:
                client.recv(1)
                client.sendall(b"refused\n")
            if answer.result() != "refused":
                raise RuntimeError("a container lost the answer to an upload that the Mac refused")


if __name__ == "__main__":
    published()
    scoped()
    privileged()
    refused("192.0.2.77:8080:8080", "bind 192.0.2.77:8080 on the Mac: Address not available")
    git_context()
    for address in ("127.0.0.1", "0.0.0.0"):
        conflict("tcp", address)
        conflict("udp", address)
    datagram("127.0.0.1", socket.AF_INET)
    datagram("::1", socket.AF_INET6)
    datagram(lan(), socket.AF_INET)
    datagram(lan(), socket.AF_INET, "127.0.0.1::", reachable=False)
    datagram("127.0.0.1", socket.AF_INET, "127.0.0.1::")
    with listen() as server:
        refused_upload(server)
        callback(server)
        callback(server, "--add-host=host.docker.internal:host-gateway")
        network = docker("network", "create", f"test-{server.getsockname()[1]}")
        try:
            callback(server, "--network", network)
        finally:
            docker("network", "rm", network)
