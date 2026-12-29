import contextlib
import os
import socket
import subprocess


def check_streams():
    path = os.environ["DOCKER_HOST"].removeprefix("unix://")
    with contextlib.ExitStack() as streams:
        for _ in range(96):
            client = streams.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
            client.settimeout(5)
            client.connect(path)
            client.sendall(b"GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n")
            if not client.recv(1024).startswith(b"HTTP/1.1 200"):
                raise RuntimeError("Could not open event stream")
        subprocess.run(["docker", "version", "--format", "{{.Server.Version}}"],
                       timeout=5, check=True)


if __name__ == "__main__":
    check_streams()
