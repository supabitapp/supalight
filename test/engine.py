import contextlib
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

from idle import check
from network import IMAGE, docker
from settings import restart
from streams import get


SERVICE = ["sh", "-ec", "trap 'exit 0' TERM; while :; do sleep .1; done"]


class Api(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("localhost", timeout=30)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(os.environ["DOCKER_HOST"].removeprefix("unix://"))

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
    check(found == ["docker.sock", "probe.sock", "stop.sock"], f"unexpected sockets: {found}")
    for name in found:
        check((home / name).stat().st_mode & 0o777 == 0o600, f"{name} must be private")


@contextlib.contextmanager
def events():
    filters = urllib.parse.quote(json.dumps({"type": ["container"]}))
    with get("docker", "/events?filters=" + filters) as stream:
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


def check_compose(api, actions):
    if subprocess.run(["docker", "compose", "version"], capture_output=True, timeout=10).returncode:
        print("Skipping the Compose check because the plugin is missing", file=sys.stderr)
        return
    project = tempfile.mkdtemp(prefix="supalight-compose.")
    env = {key: value for key, value in os.environ.items() if not key.startswith("COMPOSE_")}
    compose = ["docker", "compose", "--project-directory", project, "-p", "contract", "-f", project + "/compose.yaml"]
    try:
        Path(project, "compose.yaml").write_text(json.dumps({"services": {"web": {
            "image": IMAGE, "command": SERVICE, "pull_policy": "never", "stop_grace_period": "1s"}}}))
        subprocess.run([*compose, "up", "-d"], check=True, capture_output=True, timeout=60, env=env)
        identifier = subprocess.check_output([*compose, "ps", "-q", "--no-trunc", "web"], text=True, timeout=20, env=env).strip()
        labels = api.call("GET", identifier + "/json")["Config"]["Labels"]
        check(labels["com.docker.compose.service"] == "web", "API cannot see the Compose container")
        check(docker("inspect", "-f", "{{.State.Running}}", identifier) == "true", "CLI cannot see the Compose container")
        subprocess.run([*compose, "down", "-t", "1"], check=True, capture_output=True, timeout=60, env=env)
        seen = actions(identifier, "destroy")
        check(in_order(seen, "create", "start", "die", "destroy"), f"wrong events for the Compose container: {seen}")
    finally:
        subprocess.run([*compose, "down", "-t", "1"], capture_output=True, timeout=60, env=env)
        shutil.rmtree(project)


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


def main(cli):
    with events() as actions, contextlib.closing(Api()) as api:
        check_cli_container(api, actions)
        check_api_container(api, actions)
        check_compose(api, actions)
    check_service()


if __name__ == "__main__":
    main(sys.argv[1])
