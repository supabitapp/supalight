import resource
import socket
import sys
import threading
import time

from network import docker

SERVER = 'require("node:net").createServer(s => s.on("error", () => {}).pipe(s)).listen(8080, "::", 4096, () => console.log("ready"))'
CLIENTS = 100
HELD = 15


def main(image):
    _, most = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (min(most, 8192), most))
    container = docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", image, "node", "-e", SERVER)
    try:
        port = int(docker("port", container, "8080").rsplit(":", 1)[1])
        deadline = time.monotonic() + 30
        while "ready" not in docker("logs", container):
            if time.monotonic() > deadline:
                raise RuntimeError("the server did not start")
        gate = threading.Barrier(CLIENTS, timeout=60)
        failures = []

        def client():
            held = []
            try:
                gate.wait()
                for _ in range(HELD):
                    held.append(socket.create_connection(("127.0.0.1", port), timeout=20))
                gate.wait()
                for connection in held:
                    connection.sendall(b"x")
                    if connection.recv(1) != b"x":
                        raise RuntimeError("closed early")
            except (OSError, RuntimeError, threading.BrokenBarrierError) as error:
                gate.abort()
                failures.append(repr(error))
            for connection in held:
                connection.close()

        threads = [threading.Thread(target=client) for _ in range(CLIENTS)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        if failures:
            raise RuntimeError(f"{len(failures)} of {CLIENTS} clients failed, first {failures[0]}")
        if docker("inspect", "-f", "{{.State.Running}}", container) != "true":
            raise RuntimeError("the container did not survive the crowd")
    finally:
        docker("rm", "-f", container)
    print(f"{CLIENTS * HELD} connections opened by {CLIENTS} clients at once and held together")


if __name__ == "__main__":
    main(sys.argv[1])
