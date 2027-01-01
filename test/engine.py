import contextlib
import http.client
import json
import os
import subprocess
import urllib.parse
from pathlib import Path

from idle import check, connect, get
from network import IMAGE, docker
from settings import restart

SERVICE = ["sh", "-ec", "trap 'exit 0' TERM; while :; do sleep .1; done"]


class Api(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("localhost", timeout=30)

    def connect(self):
        self.sock = connect(self.timeout)

    def call(self, method, route, body=None):
        self.request(method, "/v1.48/containers/" + route, json.dumps(body) if body else None,
                     {"Content-Type": "application/json"})
        response = self.getresponse()
        payload = response.read()
        check(200 <= response.status < 300, f"{route}: HTTP {response.status} {payload!r}")
        return json.loads(payload) if payload else None


def check_sockets():
    home = Path(os.environ["SUPALIGHT_HOME"])
    found = sorted(path.name for path in home.iterdir() if path.is_socket())
    check(found == ["docker.sock", "stop.sock"], f"unexpected sockets: {found}")
    for name in found:
        check((home / name).stat().st_mode & 0o777 == 0o600, f"{name} must be private")


@contextlib.contextmanager
def events():
    filters = urllib.parse.quote(json.dumps({"type": ["container"]}))
    with get("/events?filters=" + filters) as stream:
        def actions(identifier, last):
            seen = []
            while last not in seen:
                event = json.loads(stream.readline())
                if event["Actor"]["ID"] == identifier:
                    seen.append(event["Action"])
            return seen
        yield actions


def in_order(seen, *expected):
    remaining = iter(seen)
    return all(action in remaining for action in expected)


def check_cli_container(api, actions):
    identifier = docker("create", "--name", "contract", "-i", IMAGE, "sh", "-ec", 'read line; echo "got $line"; exit 37')
    try:
        check(api.call("GET", identifier + "/json")["Name"] == "/contract", "API cannot see the CLI's container")
        check(docker("ps", "-aq", "--no-trunc", "--filter", "name=^contract$") == identifier, "CLI list lost the ID")
        result = subprocess.run(["docker", "start", "-ai", "contract"], input=b"hello\n", capture_output=True, timeout=20)
        check((result.returncode, result.stdout) == (37, b"got hello\n"), f"wrong attached run: {result!r}")
        check(api.call("POST", identifier + "/wait?condition=not-running")["StatusCode"] == 37, "API lost the exit code")
        check(docker("logs", "contract") == "got hello", "logs lost after exit")
        seen = actions(identifier, "die")
        check(in_order(seen, "create", "start", "die"), f"wrong events for the CLI's container: {seen}")
    finally:
        docker("rm", "-f", identifier)
    check(actions(identifier, "destroy")[-1] == "destroy", "missing removal event")


def check_api_container(api, actions):
    identifier = api.call("POST", "create", {"Image": IMAGE, "Cmd": SERVICE})["Id"]
    docker("network", "create", "contract")
    try:
        api.call("POST", identifier + "/start")
        check(docker("inspect", "-f", "{{.State.Running}}", identifier) == "true", "CLI cannot see the API's container")
        docker("network", "connect", "contract", identifier)
        networks = json.loads(docker("inspect", "-f", "{{json .NetworkSettings.Networks}}", identifier))
        check(sorted(networks) == ["bridge", "contract"], f"network not added after creation: {sorted(networks)}")
        check(docker("exec", identifier, "echo", "attached") == "attached", "cannot exec long after creation")
        docker("restart", "-t", "1", identifier)
        docker("kill", "-s", "TERM", identifier)
        check(docker("wait", identifier) == "0", "container missed its signal")
    finally:
        docker("rm", "-f", identifier)
        docker("network", "rm", "contract")
    seen = actions(identifier, "destroy")
    check(in_order(seen, "create", "start", "restart", "kill", "die", "destroy"),
          f"wrong events for the API's container: {seen}")


def check_limits(service):
    mib = 1024 * 1024
    fields = "{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.PidsLimit}}"
    config = docker("inspect", "-f", fields, service)
    check(config == f"{64 * mib} {96 * mib} 48", f"wrong Docker limits: {config}")
    limits = docker("exec", service, "cat", "/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory.swap.max",
                    "/sys/fs/cgroup/pids.max")
    check(limits == f"{64 * mib}\n{32 * mib}\n48", f"wrong service limits: {limits}")


def check_service():
    service = docker("run", "-d", "--pull=never", "--restart=always", IMAGE,
                     "sh", "-ec", "trap 'exit 0' TERM; sleep 120 & wait")
    try:
        docker("exec", service, "sh", "-ec", "echo saved >/proof")
        docker("update", "--memory=64m", "--memory-swap=96m", "--pids-limit=48", service)
        check_limits(service)
        restart()
        check(docker("exec", service, "cat", "/proof") == "saved", "service did not resume with its files")
        check_limits(service)
    finally:
        docker("rm", "-f", service)


def main():
    check_sockets()
    with events() as actions, contextlib.closing(Api()) as api:
        check_cli_container(api, actions)
        check_api_container(api, actions)
    check_service()


if __name__ == "__main__":
    main()
