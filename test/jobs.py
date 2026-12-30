import concurrent.futures
import contextlib
import fcntl
import json
import os
import select
import signal
import struct
import subprocess
import sys
import termios
import time
from pathlib import Path

from network import listen
from tasks import IMAGE, check, docker

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
from cycles import Engine


url = subprocess.check_output([sys.argv[1], "jobs"], text=True).strip()
cli = ["docker", "--host", url]


def jobs(*args, env=None):
    return subprocess.check_output([*cli, *args], text=True, timeout=20, env=env).strip()


def rejected(*args):
    result = subprocess.run([*cli, *args], capture_output=True, timeout=10)
    check(result.returncode and b"Error response from daemon" in result.stderr, f"accepted {args}")


@contextlib.contextmanager
def container(*args, env=None):
    identifier = jobs("create", *args, env=env)
    try:
        yield identifier
    finally:
        jobs("rm", "-f", identifier)


def check_state():
    command = """
        test "$$" = 1
        if test -f /proof; then cat /proof; echo err >&2; exit 37; fi
        echo retained >/proof
        test ! -e /run/jobs
        test ! -e /run/docker.sock
        test ! -e /dev/vdb
        test "$(cat /proc/self/cgroup)" = 0::/
        grep -Eq '^CapEff:[[:space:]]+0+$' /proc/1/status
        grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/1/status
        grep -Eq '^Seccomp:[[:space:]]+2$' /proc/1/status
        if unshare -U true 2>/dev/null; then exit 1; fi
        if mount -t tmpfs tmpfs /tmp 2>/dev/null; then exit 1; fi
        getent hosts host.docker.internal | grep -q '^192.0.2.254 '
        ip route | grep -q 'default via .* dev eth0'
    """
    with container("--name", "probe", IMAGE, "sh", "-ec", command) as identifier:
        rejected("create", "--name", "probe", IMAGE, "false")
        rejected("ps", "-a", "--filter=label=missing")
        check(jobs("ps", "-aq", "--no-trunc") == identifier, "created job missing from list")
        jobs("start", "probe")
        check(jobs("wait", identifier) == "0", "jobs require an isolated sandbox")
        jobs("start", identifier[:12])
        check(jobs("wait", identifier) == "37", "writable layer lost across starts")
        result = subprocess.run([*cli, "logs", "probe"], capture_output=True, timeout=10, check=True)
        check(result.stdout == b"retained\n" and result.stderr == b"err\n", "wrong job streams")
        fields = "{{.State.Status}} {{.State.ExitCode}}"
        check(jobs("inspect", "-f", fields, identifier) == "exited 37", "wrong inspect state")
    rejected("start", "probe")


def check_foreground():
    run = [*cli, "run", "--rm", "--network=none", "--name", "foreground"]
    command = r"printf 'out\000'; printf 'err\377' >&2; exit 37"
    for _ in range(8):
        result = subprocess.run([*run, IMAGE, "sh", "-ec", command], capture_output=True, timeout=10)
        check((result.returncode, result.stdout, result.stderr) == (37, b"out\x00", b"err\xff"),
              f"wrong fast foreground result: {result!r}")
    result = subprocess.run([*run, "-a", "stdout", IMAGE, "sh", "-ec", command], capture_output=True, timeout=10)
    check((result.returncode, result.stdout, result.stderr) == (37, b"out\x00", b""), "wrong attach channels")
    command = "echo ready; head -c 16777233 /dev/zero; head -c 1048585 /dev/zero >&2; exit 37"
    with subprocess.Popen([*run, IMAGE, "sh", "-ec", command], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as process:
        try:
            check(select.select([process.stdout], [], [], 5)[0] and process.stdout.readline() == b"ready\n",
                  "missing live foreground output")
            time.sleep(.2)
            check(jobs("inspect", "-f", "{{.State.Running}}", "foreground") == "true",
                  "stalled reader failed to apply backpressure")
            out, err = process.communicate(timeout=20)
            check(process.returncode == 37 and out == bytes(16777233) and err == bytes(1048585),
                  "truncated foreground output")
        finally:
            if process.poll() is None:
                process.kill()
    master, slave = os.openpty()
    with os.fdopen(master, "rb", buffering=0) as reader, os.fdopen(slave, "wb") as terminal:
        fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack("HHHH", 31, 91, 0, 0))
        for sig in (signal.SIGINT, signal.SIGUSR1):
            command = f"test ! -t 1; trap 'exit 37' {sig.name[3:]}; echo ready; while :; do sleep .05; done"
            with subprocess.Popen([*run, "--detach-keys=ctrl-a,a", IMAGE, "sh", "-ec", command],
                                  stdout=terminal, stderr=subprocess.PIPE) as process:
                try:
                    check(select.select([reader], [], [], 5)[0] and reader.readline().strip() == b"ready",
                          "failed to attach from a terminal")
                    process.send_signal(sig)
                    _, err = process.communicate(timeout=5)
                    check(process.returncode == 37 and not err, f"missed {sig.name}")
                finally:
                    if process.poll() is None:
                        process.kill()
    rejected("run", "--rm", "--network=container:missing", IMAGE, "true")
    check(not jobs("ps", "-aq"), "foreground job survived removal")


def check_cli_environment():
    name = "SUPALIGHT_TEST_JOB_VALUE"
    for value in ("from-client", None):
        client = os.environ.copy()
        client.pop(name, None)
        if value is not None:
            client[name] = value
        with container("--network=none", "--env", name, IMAGE, "/bin/busybox", "env", env=client) as identifier:
            config = json.loads(jobs("inspect", "-f", "{{json .Config}}", identifier))
            declared = [item for item in config["Env"] if item.partition("=")[0] == name]
            expected = [name + "=" + value] if value is not None else []
            check(declared == (expected or [name]), "wrong CLI environment in inspect")
            jobs("start", identifier)
            check(jobs("wait", identifier) == "0", "environment probe failed")
            launched = [item for item in jobs("logs", identifier).splitlines() if item.partition("=")[0] == name]
            check(launched == expected, "wrong CLI environment at launch")


def check_options():
    command = 'test "$PWD" = /tmp && test "$NODE_ENV" = production && test -n "$PATH"'
    with container("--env=NODE_ENV=production", "--workdir=/tmp//./", IMAGE, "sh", "-ec", command) as identifier:
        config = json.loads(jobs("inspect", "-f", "{{json .Config}}", identifier))
        check(config["WorkingDir"] == "/tmp" and "NODE_ENV=production" in config["Env"],
              "job options missing from inspect")
        for _ in range(2):
            jobs("start", identifier)
            check(jobs("wait", identifier) == "0", "job environment or working directory lost")


def check_workdir_errors():
    for directory in (f"/missing-{time.monotonic_ns()}", "/bin/busybox"):
        with container("--network=none", "--workdir", directory, IMAGE, "/bin/echo", "payload-ran") as identifier:
            start = subprocess.run([*cli, "start", identifier], capture_output=True, timeout=10)
            if start.returncode:
                check(b"Error response from daemon" in start.stderr, "job start request failed")
            else:
                check(int(jobs("wait", identifier)) != 0, f"accepted invalid working directory {directory}")
            logs = subprocess.run([*cli, "logs", identifier], capture_output=True, timeout=10, check=True)
            check(b"payload-ran" not in logs.stdout + logs.stderr, f"payload ran despite invalid {directory}")
            check(directory.encode() in start.stderr + logs.stderr, f"missing diagnostic for {directory}")


def check_api_environment():
    env = ["A=old", "A=x=y", "A", "B=", "PATH=/x", "PATH", "HOSTNAME=job", "HOSTNAME"]
    body = {"Image": IMAGE, "Cmd": ["/bin/busybox", "env"], "Env": env,
            "WorkingDir": "/tmp//./", "HostConfig": {"NetworkMode": "none"}}
    with contextlib.closing(Engine("jobs=" + url)) as client:
        identifier = client.api("POST", "create", body)["Id"]
        try:
            config = client.api("GET", identifier + "/json")["Config"]
            check(config["WorkingDir"] == "/tmp", "inspect returned an unclean working directory")
            check(config["Env"][:len(env)] == env, "inspect lost declared environment entries")
            client.api("POST", identifier + "/start")
            check(client.api("POST", identifier + "/wait")["StatusCode"] == 0, "environment probe failed")
            keys = {"A", "B", "PATH", "HOSTNAME"}
            actual = [item for item in jobs("logs", identifier).splitlines() if item.partition("=")[0] in keys]
            check(sorted(actual) == ["A=x=y", "B="], "wrong process environment after overrides")
        finally:
            client.remove(identifier)


def check_callback():
    with listen() as server:
        port = server.getsockname()[1]
        with container(IMAGE, "sh", "-ec", f"echo request | nc -w 3 host.docker.internal {port}") as child:
            jobs("start", child)
            client, _ = server.accept()
            with client, client.makefile("rb") as stream:
                client.settimeout(5)
                check(stream.readline() == b"request\n", "missing job callback")
                client.sendall(b"received\n")
            check(jobs("wait", child) == "0" and jobs("logs", child) == "received", "callback reply lost")


def check_bridge_ports():
    serve = """
        test "$NODE_ENV" = production
        test "$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)" = 0
        readlink /proc/self/ns/net
        nc -ul -s 127.0.0.1 -p 80 -e /bin/cat &
        exec nc -l -s 127.0.0.1 -p 80 -e /bin/pwd
    """
    fetch = """
        test "$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)" = 0
        for i in $(seq 1 50); do
            if grep -q '0100007F:0050 ' /proc/net/udp && reply=$(nc -w 2 127.0.0.1 80); then
                test "$reply" = /tmp
                exec readlink /proc/self/ns/net
            fi
            sleep .05
        done
        exit 1
    """
    with container("--env=NODE_ENV=production", "--workdir=/tmp", IMAGE, "sh", "-ec", serve) as owner:
        network = "--network=container:" + owner
        with container(network, IMAGE, "sleep", "60") as keep_first_namespace:
            namespaces = []
            for _ in range(2):
                jobs("start", owner)
                if not namespaces:
                    jobs("start", keep_first_namespace)
                with container(network, IMAGE, "sh", "-ec", fetch) as reader:
                    jobs("start", reader)
                    check(jobs("wait", reader) == "0", "joined reader could not reach the bridge job")
                    check(jobs("wait", owner) == "0", "bridge server failed")
                    namespace = jobs("logs", reader)
                    check(namespace.startswith("net:[") and namespace not in namespaces, "expected a fresh bridge")
                    namespaces.append(namespace)
                    check(jobs("logs", owner).splitlines() == namespaces, "reader joined the wrong network")


def check_network():
    command = "trap 'exit 41' TERM; readlink /proc/self/ns/net; while true; do sleep .1; done"
    target = jobs("run", "-d", "--name", "target", IMAGE, "sh", "-ec", command)
    try:
        rejected("rm", target)
        rejected("start", target)
        with container("--network=container:target", IMAGE, "readlink", "/proc/self/ns/net") as child:
            jobs("start", child)
            check(jobs("wait", child) == "0", "shared network failed")
            source = jobs("logs", target)
            check(source.startswith("net:[") and jobs("logs", child) == source, "job namespace mismatch")
            jobs("stop", "--timeout", "2", target)
            check(jobs("wait", target) == "41", "process missed graceful stop")
            rejected("start", child)
        jobs("start", target)
        jobs("kill", target)
        check(jobs("wait", target) == "137", "forced termination failed")
    finally:
        jobs("rm", "-f", target)
    isolated = """
        test "$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)" = 1024
        test -z "$(ip route)"
        ! ip link show eth0
    """
    with container("--network=none", IMAGE, "sh", "-ec", isolated) as child:
        jobs("start", child)
        check(jobs("wait", child) == "0", "network isolation failed")
    for network in ("bridge", "host"):
        target = docker("run", "-d", "--network", network, IMAGE, "sleep", "120")
        try:
            with container("--network=container:" + target, IMAGE, "readlink", "/proc/self/ns/net") as child:
                if network == "host":
                    rejected("start", child)
                else:
                    jobs("start", child)
                    check(jobs("wait", child) == "0", "failed to share Docker network")
                    check(jobs("logs", child) == docker("exec", target, "readlink", "/proc/self/ns/net"),
                          "Docker namespace mismatch")
        finally:
            docker("rm", "-f", target)


def check_images():
    tag = "local/job-tag:check"
    docker("tag", IMAGE, tag)
    try:
        with container(tag, "sh", "-ec", "test ! -e /check") as original:
            docker("tag", "local/smoke", tag)
            with container(tag, "sh", "-ec", 'test "$(cat /check)" = built') as updated:
                docker("image", "rm", tag, "local/smoke")
                rejected("create", tag, "true")
                for identifier in (original, updated):
                    jobs("start", identifier)
                    check(jobs("wait", identifier) == "0", "mutable tag selected the wrong image")
    finally:
        subprocess.run(["docker", "image", "rm", tag], capture_output=True, timeout=20)
    for image in ("local/nonroot", "local/volume"):
        rejected("create", image, "true")
    for flag in ("--privileged", "--net=host", "--memory=128m", "--volume=/tmp", "-t", "-i",
                 "--user=1000", "--add-host=example.test:127.0.0.1"):
        rejected("create", flag, IMAGE, "true")


def checked_cycle(_):
    with contextlib.closing(Engine("jobs=" + url)) as client:
        client.cycle("arm64-write-read", "bridge")


def check_cleanup():
    for _ in range(20):
        result = docker("run", "--rm", "--privileged", "--cgroupns=host", "--network=host",
                        "--pid=host", IMAGE, "nsenter", "-t", "1", "-m", "-p", "-n", "--", "sh", "-ec", """
            for path in /run/jobs/* /sys/fs/cgroup/supalight/*/ /sys/class/net/sltask*; do
                if test -e "$path"; then echo "$path"; exit; fi
            done
            echo clean
        """)
        if result == "clean":
            return
        time.sleep(.05)
    raise RuntimeError(f"job resource survived removal: {result}")


def main():
    path = Path(os.environ["SUPALIGHT_HOME"]) / "jobs.sock"
    check(url == "unix://" + str(path) and path.stat().st_mode & 0o777 == 0o600, "job socket must be private")
    before = docker("ps", "-aq")
    check_state()
    check_options()
    check_workdir_errors()
    check_api_environment()
    check_cli_environment()
    check_foreground()
    check_network()
    check_bridge_ports()
    check_callback()
    check_images()
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(checked_cycle, range(48)))
    with container(IMAGE, "sh", "-ec", "sleep 120 & wait") as identifier:
        jobs("start", identifier)
    check(not jobs("ps", "-aq") and before == docker("ps", "-aq"), "job leaked into Docker")
    check_cleanup()


if __name__ == "__main__":
    main()
