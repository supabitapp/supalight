import contextlib
import errno
import http.client
import json
import os
import socket
import subprocess
import tarfile
import time


@contextlib.contextmanager
def get(service, path):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(os.path.join(os.environ["SUPALIGHT_HOME"], service + ".sock"))
        client.sendall(f"GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode())
        with http.client.HTTPResponse(client) as reply:
            reply.begin()
            if reply.status != 200:
                raise RuntimeError(f"{service} {path} returned {reply.status}")
            yield reply


def check_streams():
    with contextlib.ExitStack() as streams:
        for _ in range(96):
            streams.enter_context(get("docker", "/events"))
        subprocess.run(["docker", "version", "--format", "{{.Server.Version}}"],
                       timeout=5, check=True)


def check_rejected_upload():
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(os.path.join(os.environ["SUPALIGHT_HOME"], "docker.sock"))
        body = bytes(4 * 1024 * 1024)
        client.sendall("POST /build?version=invalid HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
                       f"Content-Type: application/x-tar\r\nContent-Length: {len(body)}\r\n\r\n".encode())
        try:
            client.sendall(body)
        except OSError as error:
            if error.errno not in (errno.EPIPE, errno.ECONNRESET, errno.ENOTCONN):
                raise
        with http.client.HTTPResponse(client) as reply:
            reply.begin()
            if reply.status != 400 or not json.loads(reply.read())["message"]:
                raise RuntimeError("Missing build error during upload")


def check_backpressure():
    container = subprocess.check_output(
        ["docker", "create", "-i", "--pull=never", "--network=none", "alpine:3.23", "tee", "/data"],
        text=True, timeout=15).strip()
    try:
        data = os.urandom(4 * 1024 * 1024 + 17)
        echoed = subprocess.check_output(["docker", "start", "-ai", container], input=data, timeout=20)
        if echoed != data:
            raise RuntimeError("Attached stream was corrupted or truncated")
        with get("docker", f"/containers/{container}/archive?path=/data") as reply:
            time.sleep(0.2)
            for service in ("jobs", "docker"):
                with get(service, "/_ping") as ping:
                    if ping.read() != b"OK":
                        raise RuntimeError(f"{service} ping failed with a stalled archive")
            with tarfile.open(fileobj=reply, mode="r|") as archive:
                if archive.extractfile(archive.next()).read() != data:
                    raise RuntimeError("Archive changed after the reader resumed")
    finally:
        subprocess.run(["docker", "rm", "-f", container], check=True, timeout=15)


if __name__ == "__main__":
    check_streams()
    check_rejected_upload()
    check_backpressure()
