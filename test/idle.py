import contextlib
import http.client
import os
import socket
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

from network import IMAGE, docker


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def supalight(*args, **settings):
    return subprocess.check_output([sys.argv[1], *args], text=True, timeout=35, env={**os.environ, **settings})


def connect(timeout=5):
    client = socket.socket(socket.AF_UNIX)
    client.settimeout(timeout)
    client.connect(os.environ["DOCKER_HOST"].removeprefix("unix://"))
    return client


def ask(client, path):
    client.sendall(f"GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode())


@contextlib.contextmanager
def answer(client, path):
    with http.client.HTTPResponse(client) as reply:
        reply.begin()
        check(reply.status == 200, f"{path} returned {reply.status}")
        yield reply


@contextlib.contextmanager
def get(path):
    with connect() as client:
        ask(client, path)
        with answer(client, path) as reply:
            yield reply


def wait_for_sleep():
    for _ in range(4):
        time.sleep(2)
        if supalight("status").startswith("Sleeping at "):
            return
    raise RuntimeError("Supalight did not sleep after the last client left")


def boot_id():
    return docker("run", "--rm", "--pull=never", IMAGE, "cat", "/proc/sys/kernel/random/boot_id")


def mac_address():
    return docker("run", "--rm", "--pull=never", "--network=host", IMAGE, "cat", "/sys/class/net/eth0/address")


def wake_together():
    with contextlib.ExitStack() as clients:
        pings = []
        for _ in range(12):
            pings.append(clients.enter_context(connect(15)))
            ask(pings[-1], "/_ping")
        for client in pings:
            with answer(client, "/_ping") as reply:
                check(reply.read() == b"OK", "Docker ping failed on wake")


def main():
    supalight("start", SUPALIGHT_IDLE_SECONDS="1")
    initial = boot_id()
    address = mac_address()
    name = docker("run", "-d", "--rm", IMAGE, "sleep", "120")
    try:
        time.sleep(2)
        docker("pause", name)
        time.sleep(2)
        docker("unpause", name)
        check(boot_id() == initial, "VM restarted with a live container")
    finally:
        docker("rm", "-f", name)

    with get("/events"):
        time.sleep(2)
        check(boot_id() == initial, "VM restarted with an open event stream")

    stopped = docker("create", "--restart=always", IMAGE, "true")
    try:
        time.sleep(2)
        check(boot_id() == initial, "VM restarted despite a container restart policy")
        docker("update", "--restart=no", stopped)
        docker("start", "-a", stopped)
        wait_for_sleep()
    except Exception:
        docker("rm", "-f", stopped)
        raise
    with ThreadPoolExecutor(max_workers=4) as clients:
        boots = list(clients.map(lambda _: boot_id(), range(4)))
    check(len(set(boots)) == 1 and boots[0] != initial, "Clients did not wake the same new VM")
    check(mac_address() == address, "MAC address changed on wake")
    check(docker("inspect", "-f", "{{.State.Status}}", stopped) == "exited", "Stopped container missing after wake")
    docker("rm", stopped)
    wait_for_sleep()
    wake_together()
    wait_for_sleep()
    supalight("stop")
    check(not os.path.exists(os.environ["DOCKER_HOST"].removeprefix("unix://")),
          "Socket survived an explicit stop while asleep")


if __name__ == "__main__":
    main()
