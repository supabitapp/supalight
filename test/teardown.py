import concurrent.futures
import contextlib
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

from network import IMAGE, SERVER, conflict, expect_ready
from tasks import check, docker

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
from cycles import Engine
from latency import instance

NETWORK = "teardown"
MONITOR = "teardown-monitor"
WITNESSES = {"teardown-a": NETWORK, "teardown-b": NETWORK, "teardown-c": "bridge"}
WORKERS, BATCHES = 8, 4
KINDS = ["exit", "kill", "exit", "kill", "exit", "publish", "exit", "kill"]
SNAPSHOT = r"""
ls /sys/class/net | sed 's/^veth.*/veth/' | sort | uniq -c
ls /run/docker/netns | wc -l
grep ' /run/docker/netns/' /proc/self/mountinfo | wc -l
for pid in /proc/[0-9]*; do readlink "$pid/ns/net" || :; done 2>/dev/null | sort -u | wc -l
for save in iptables-save ip6tables-save; do
    "$save" | grep -v '^#' | sed 's/\[[0-9]*:[0-9]*\]//; s/--dport [0-9]*/--dport published/'
done
"""


def address(container, device="eth0"):
    return docker("exec", container, "ip", "-4", "-o", "addr", "show", device).split()[3]


def state():
    leases = {network: docker("run", "--rm", "--pull=never", "--network", network, IMAGE,
                              "ip", "-4", "-o", "addr", "show", "eth0").split()[3] for network in (NETWORK, "bridge")}
    endpoints = {}
    for network in (NETWORK, "bridge"):
        attached = json.loads(docker("network", "inspect", network, "--format", "{{json .Containers}}"))
        endpoints[network] = sorted((item["Name"], item["IPv4Address"]) for item in attached.values())
    return {
        "leases": leases,
        "endpoints": endpoints,
        "containers": sorted(docker("ps", "-a", "--format", "{{.Names}} {{.State}}").splitlines()),
        "witnesses": {name: address(name) for name in WITNESSES},
        "guest": docker("exec", MONITOR, "nsenter", "-t", "1", "-m", "-n", "sh", "-ec", SNAPSHOT),
    }


def links(found):
    return [row for row in found["guest"].splitlines() if row.endswith(" veth")]


def settled(baseline, step):
    deadline = time.monotonic() + 5
    while (found := state()) != baseline and time.monotonic() < deadline:
        time.sleep(0.1)
    changed = {key: (baseline[key], found[key]) for key in baseline if baseline[key] != found[key]}
    check(not changed, f"{step} changed {json.dumps(changed, indent=1)}")
    for name in WITNESSES:
        expect_ready("127.0.0.1", int(docker("port", name, "8080/tcp").splitlines()[0].rsplit(":", 1)[1]))


def cycle(engine, name, network, kind):
    body = {"Image": IMAGE, "Cmd": ["/bin/true"], "HostConfig": {"NetworkMode": network}}
    if kind == "kill":
        body["Cmd"] = ["sleep", "60"]
    elif kind == "publish":
        body["Cmd"] = SERVER
        body["ExposedPorts"] = {"8080/tcp": {}}
        body["HostConfig"]["PortBindings"] = {"8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": ""}]}
    container = engine.api("POST", f"create?name={name}&platform=linux%2Farm64", body)["Id"]
    try:
        engine.api("POST", container + "/start")
        if kind == "exit":
            status = engine.api("POST", container + "/wait?condition=not-running")
            check(status == {"StatusCode": 0}, f"{name} exited with {status}")
        elif kind == "publish":
            published = int(engine.api("GET", container + "/json")["NetworkSettings"]["Ports"]["8080/tcp"][0]["HostPort"])
            expect_ready("127.0.0.1", published)
    finally:
        engine.remove(container)
    if kind == "publish":
        with socket.socket() as released:
            released.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            released.bind(("127.0.0.1", published))


def stress(url, baseline):
    with contextlib.ExitStack() as stack, concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        engines = [Engine("stress=" + url) for _ in range(WORKERS)]
        for engine in engines:
            stack.callback(engine.close)
        for network in (NETWORK, "bridge"):
            for batch in range(BATCHES):
                list(pool.map(lambda worker: [cycle(engines[worker], f"teardown-{worker}", network, kind)
                                              for kind in KINDS], range(WORKERS)))
                settled(baseline, f"batch {batch} on {network}")
    return 2 * BATCHES * WORKERS * len(KINDS)


def reconnect(baseline):
    docker("run", "-d", "--pull=never", "--name", "teardown-mover", IMAGE, "sleep", "600")
    try:
        first = address("teardown-mover")
        for _ in range(3):
            docker("network", "connect", NETWORK, "teardown-mover")
            check(address("teardown-mover", "eth1") == baseline["leases"][NETWORK], "connect took an unexpected address")
            docker("exec", "teardown-mover", "ping", "-c", "1", "-W", "2", "teardown-a")
            docker("network", "disconnect", NETWORK, "teardown-mover")
            check(address("teardown-mover") == first, "disconnect removed the remaining interface")
            missing = subprocess.run(["docker", "exec", "teardown-mover", "ip", "link", "show", "eth1"], capture_output=True)
            check(missing.returncode, "disconnect left the interface behind")
    finally:
        docker("rm", "-f", "teardown-mover")
    settled(baseline, "connect and disconnect")


def shared(baseline):
    docker("run", "-d", "--pull=never", "--name", "teardown-owner", "--network", NETWORK, IMAGE, "sleep", "600")
    docker("run", "-d", "--pull=never", "--name", "teardown-sharer", "--network", "container:teardown-owner",
           IMAGE, "sleep", "600")
    try:
        docker("exec", "teardown-sharer", "ip", "link", "show", "eth0")
        docker("rm", "-f", "teardown-owner")
        held = subprocess.run(["docker", "exec", "teardown-sharer", "ip", "link", "show", "eth0"], capture_output=True)
        check(held.returncode, "a namespace kept alive by another container kept the removed container's interface")
        found = state()
        check(all(found[key] == baseline[key] for key in ("leases", "endpoints")) and
              links(found) == links(baseline), "a held namespace delayed the release of an interface or address")
    finally:
        docker("rm", "-f", "teardown-sharer", "teardown-owner")
    settled(baseline, "shared namespace")


def shim_death(baseline):
    container = docker("run", "-d", "--pull=never", "--name", "teardown-orphan", "--network", NETWORK, IMAGE, "sleep", "611")
    try:
        docker("exec", MONITOR, "pkill", "-KILL", "-f", f"moby -id {container}")
        deadline = time.monotonic() + 10
        while docker("inspect", "--format", "{{.State.Status}}", container) != "exited":
            check(time.monotonic() < deadline, "a killed shim left its container marked as running")
            time.sleep(0.1)
        orphan = subprocess.run(["docker", "exec", MONITOR, "pgrep", "-f", "sleep 611"], capture_output=True)
        check(orphan.returncode, "a killed shim left its container's process running")
    finally:
        docker("rm", "-f", container)
    settled(baseline, "shim death")


def restart(baseline):
    for name in WITNESSES:
        docker("restart", "-t", "0", name)
        docker("exec", name, "ip", "link", "show", "eth0")
    settled(baseline, "restart")


def resolve():
    docker("exec", "teardown-a", "ping", "-c", "1", "-W", "2", "teardown-b")
    docker("exec", "teardown-b", "ping", "-c", "1", "-W", "2", "teardown-a")


def failed_start(baseline):
    for network in (NETWORK, "bridge"):
        docker("create", "--pull=never", "--name", "teardown-broken", "--network", network, IMAGE, "/missing")
        try:
            result = subprocess.run(["docker", "start", "teardown-broken"], capture_output=True, text=True, timeout=30)
            check(result.returncode and "/missing" in result.stderr, f"expected the runtime to reject /missing: {result!r}")
        finally:
            docker("rm", "-f", "teardown-broken")
        settled(baseline, f"failed start on {network}")
    conflict("tcp")
    settled(baseline, "port conflict")


def main():
    with instance(sys.argv[1] if len(sys.argv) > 1 else ".build/supalight") as url:
        os.environ["DOCKER_HOST"] = url
        subprocess.run([Path(__file__).with_name("pull"), "--platform", "linux/arm64", IMAGE], check=True)
        docker("network", "create", NETWORK)
        for name, network in WITNESSES.items():
            docker("run", "-d", "--pull=never", "--name", name, "--network", network, "-p", "127.0.0.1::8080", IMAGE, *SERVER)
        docker("run", "-d", "--pull=never", "--name", MONITOR, "--privileged", "--pid=host", "--network=host",
               IMAGE, "sleep", "3600")
        baseline = state()
        settled(baseline, "baseline")
        cycles = stress(url, baseline)
        resolve()
        reconnect(baseline)
        shared(baseline)
        shim_death(baseline)
        restart(baseline)
        resolve()
        failed_start(baseline)
        print(f"{cycles} concurrent cycles with reused names, then connect, disconnect, a held namespace, a killed shim, restart, "
              "DNS and failed starts left no interface, namespace, endpoint, rule or address behind")


if __name__ == "__main__":
    main()
