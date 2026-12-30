import concurrent.futures
import contextlib
import http.client
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

from tasks import IMAGE, check

KEEPER = "if [ -e /kept ]; then cat /kept /data/result; else echo kept >/kept; echo saved >/data/result; fi"
STORED = 'cd /store && ls | grep -v "^$(hostname)" || true'


class Instance:
    def __init__(self, cli, home):
        self.cli = cli
        self.home = home
        self.env = {**os.environ, "SUPALIGHT_HOME": home, "DOCKER_HOST": f"unix://{home}/docker.sock"}

    def control(self, *args):
        subprocess.run([self.cli, *args], env=self.env, check=True, timeout=60, stdout=subprocess.DEVNULL)

    def docker(self, *args):
        return subprocess.check_output(["docker", *args], env=self.env, text=True, timeout=60).strip()

    def request(self, method, path):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(60)
            client.connect(os.path.join(self.home, "docker.sock"))
            client.sendall(f"{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode())
            with http.client.HTTPResponse(client, method=method) as reply:
                reply.begin()
                return reply.status, reply.read()

    def listed(self):
        status, body = self.request("GET", "/containers/json?all=1")
        check(status == 200, f"Container list returned {status}")
        return {container["Id"] for container in json.loads(body)}

    def stored(self):
        mount = "type=bind,source=/var/lib/docker/containers,target=/store,readonly"
        return set(self.docker("run", "--rm", "--network=none", "--mount", mount, IMAGE, "sh", "-c", STORED).split())

    def interrupt(self):
        worker = int(subprocess.check_output(["pgrep", "-f", f"supalight-vm {self.home} "], text=True))
        os.kill(worker, signal.SIGKILL)
        deadline = time.monotonic() + 20
        while os.path.exists(os.path.join(self.home, "docker.sock")):
            check(time.monotonic() < deadline, "Supalight kept serving after its VM was interrupted")
            time.sleep(0.01)


def delete(instance, container, force=False):
    status, body = instance.request("DELETE", f"/containers/{container}?force={int(force)}")
    check(status == 204, f"Removing {container} returned {status}: {body!r}")


def remove_exited(instance):
    container = instance.docker("run", "-d", "--network=none", IMAGE, "sh", "-c", "echo doomed >/doomed")
    instance.docker("wait", container)
    delete(instance, container)
    return [container]


def remove_running(instance):
    container = instance.docker("run", "-d", "--network=none", IMAGE, "sleep", "600")
    delete(instance, container, force=True)
    return [container]


def remove_automatically(instance):
    container = instance.docker("create", "--rm", "--network=none", IMAGE, "sh", "-c", "echo doomed >/doomed")
    with concurrent.futures.ThreadPoolExecutor() as pool:
        removed = pool.submit(instance.request, "POST", f"/containers/{container}/wait?condition=removed")
        time.sleep(0.2)
        instance.docker("start", container)
        status, body = removed.result()
    check(status == 200 and json.loads(body)["StatusCode"] == 0, f"Automatic removal returned {status}: {body!r}")
    return [container]


def remove_concurrently(instance):
    containers = [instance.docker("create", "--network=none", IMAGE, "true") for _ in range(4)]
    with concurrent.futures.ThreadPoolExecutor(16) as pool:
        replies = list(pool.map(lambda container: instance.request("DELETE", f"/containers/{container}"), containers * 4))
    for index, container in enumerate(containers):
        statuses = sorted(status for status, _ in replies[index::4])
        check(statuses[0] == 204 and set(statuses) <= {204, 404, 409}, f"Concurrent removal returned {statuses}")
    return containers


def recover(cli, origin, keeper, doomed):
    home = tempfile.mkdtemp(prefix="supalight.", dir="/tmp")
    instance = Instance(cli, home)
    try:
        subprocess.run(["cp", "-c", os.path.join(origin.home, "data.raw"), home], check=True)
        instance.control("start")
        listed = instance.listed()
        check(listed == {keeper}, f"Recovery listed {sorted(listed - {keeper})} beside the kept container")
        for container in doomed:
            status, _ = instance.request("GET", f"/containers/{container}/json")
            check(status == 404, f"Recovery answered {status} for removed container {container}")
        stored = instance.stored()
        check(stored == {keeper}, f"Recovery stored {sorted(stored - {keeper})} beside the kept container")
        check(instance.docker("start", "-a", keeper) == "kept\nsaved", "Recovery lost unrelated data")
    finally:
        with contextlib.suppress(subprocess.SubprocessError):
            instance.control("stop")
        shutil.rmtree(home, ignore_errors=True)


def main(cli, rounds):
    origin = Instance(cli, os.environ["SUPALIGHT_HOME"])
    origin.control("start")
    for container in origin.listed():
        delete(origin, container, force=True)
    keeper = origin.docker("run", "-d", "--network=none", "-v", "durable:/data", IMAGE, "sh", "-c", KEEPER)
    origin.docker("wait", keeper)
    origin.docker("run", "--rm", "--network=none", IMAGE, "sync")
    for _ in range(rounds):
        for remove in (remove_exited, remove_running, remove_automatically, remove_concurrently):
            doomed = remove(origin)
            listed = origin.listed()
            check(listed == {keeper}, f"{remove.__name__} left {sorted(listed - {keeper})} listed")
            origin.interrupt()
            for _ in range(2):
                recover(cli, origin, keeper, doomed)
            origin.control("start")
    delete(origin, keeper)
    origin.docker("volume", "rm", "durable")
    origin.control("stop")


if __name__ == "__main__":
    main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 1)
