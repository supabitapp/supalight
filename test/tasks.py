import concurrent.futures
import os
import signal
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path


IMAGE = "alpine:3.23"


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=30).strip()


def run(*args, status=0):
    result = subprocess.run([sys.argv[1], "run", *args], capture_output=True, timeout=20)
    if result.returncode != status:
        raise RuntimeError(f"{args!r} returned {result.returncode}: {result.stderr[:512]!r}")
    return result.stdout, result.stderr


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def isolated(index):
    value = str(index)
    result = run(IMAGE, "sh", "-ec", """
        test "$$" = 1
        test ! -e /proof
        echo "$1" >/proof
        sleep 0.05
        cat /proof
        echo err >&2
        exit 37
    """, "test", value, status=37)
    check(result == ((value + "\n").encode(), b"err\n"), f"wrong output from job {index}")


def check_placement():
    run(IMAGE, "sh", "-ec", """
        test "$$" = 1
        getent hosts host.docker.internal | grep -q '^192.0.2.254 '
        test ! -e /run/docker.sock
        test ! -e /dev/vdb
        test ! -e /sys/fs/cgroup/cgroup.procs
        test ! -e /proof
        test "$(cat /proc/self/cgroup)" = 0::/
        grep -Eq '^CapEff:[[:space:]]+0+$' /proc/1/status
        grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/1/status
        grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/1/status
        grep -Eq '^Seccomp:[[:space:]]+2$' /proc/1/status
        if unshare -U true 2>/dev/null; then exit 1; fi
        if mount -t tmpfs tmpfs /tmp 2>/dev/null; then exit 1; fi
        ip route | grep -q 'default via .* dev eth0'
    """)
    out, err = run(IMAGE, "sh", "-ec", """
        cat /proc/sys/net/ipv4/ip_unprivileged_port_start
        exec timeout -s KILL 3 nc -l -s 127.0.0.1 -p 80
    """, status=1)
    check(out == b"1024\n" and b"Permission denied" in err, "one-shot bridge must deny port 80")
    run("--network=none", IMAGE, "sh", "-ec", 'test -z "$(ip route)"; ! ip link show eth0')
    for network in ["bridge", "host"]:
        container = docker("run", "-d", "--network", network, IMAGE, "sleep", "120")
        try:
            mode = "--network=container:" + container
            if network == "host":
                run(mode, IMAGE, "true", status=125)
            else:
                ns = docker("exec", container, "readlink", "/proc/self/ns/net")
                output, _ = run(mode, IMAGE, "readlink", "/proc/self/ns/net")
                check(output.decode().strip() == ns, "wrong sidecar network")
        finally:
            docker("rm", "-f", container)
        run(mode, IMAGE, "true", status=125)


def check_tags():
    for image, expected in [(IMAGE, b""), ("local/smoke", b"built\n"), (IMAGE, b"")]:
        docker("tag", image, "local/moving")
        out, _ = run("local/moving", "sh", "-c", "cat /check 2>/dev/null || true")
        check(out == expected, "moved tag ran a stale image")
    docker("rmi", "local/moving")
    run("local/moving", "true", status=125)


def frame(*fields):
    payload = b"".join(field + b"\0" for field in fields)
    return struct.pack("!I", len(payload)) + payload


def exchange(request, *, leave_after=None):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(10)
        client.connect(os.path.join(os.environ["SUPALIGHT_HOME"], "run.sock"))
        client.sendall(request)
        with client.makefile("rb") as reply:
            return reply.read(leave_after)


def check_framing():
    invalid = b"\x02\x00\x00\x15Invalid task request\n\x03\x00\x00\x7d"
    image = IMAGE.encode()
    requests = {
        "oversize": struct.pack("!I", 65537),
        "unterminated": struct.pack("!I", 21) + image + b"\0bridge\0tr",
        "missing command": frame(image, b"bridge"),
        "empty command": frame(image, b"bridge", b""),
        "empty image": frame(b"", b"bridge", b"true"),
        "image with a newline": frame(b"alpine\n:3.23", b"bridge", b"true"),
        "long image": frame(b"a" * 4097, b"bridge", b"true"),
        "too many arguments": frame(image, b"bridge", *[b"a"] * 1023),
    }
    for name, request in requests.items():
        check(exchange(request) == invalid, f"accepted a request with {name}")
    result = subprocess.run([sys.argv[1], "run", IMAGE], capture_output=True, timeout=10)
    check(result.returncode == 2 and b"Usage" in result.stderr, "CLI accepted a run without a command")
    for image in ("", "a" * 4097):
        run(image, "true", status=125)


def check_command():
    source = docker("create", IMAGE, "true")
    try:
        docker("commit", "-c", 'ENTRYPOINT ["/bin/false"]', "-c", 'CMD ["ignored"]',
               "-c", "ENV GREETING=image", "-c", "WORKDIR /srv", source, "local/entry")
    finally:
        docker("rm", source)
    try:
        out, _ = run("local/entry", "sh", "-c", 'echo "$GREETING $PWD $#"')
        check(out == b"image /srv 0\n", f"command did not replace the image entrypoint: {out!r}")
    finally:
        docker("rmi", "local/entry")
    piped = subprocess.run([sys.argv[1], "run", IMAGE, "sh", "-c", "cat; echo closed"],
                           input=b"ignored\n", capture_output=True, timeout=20)
    check((piped.returncode, piped.stdout) == (0, b"closed\n"), "task received standard input")


def wait_clean():
    for _ in range(40):
        result = docker("run", "--rm", "--privileged", "--cgroupns=host", "--network=host",
                        "--pid=host", IMAGE, "nsenter", "-t", "1", "-m", "-p", "-n", "--", "sh", "-ec", """
            for path in /sys/fs/cgroup/supalight/[0-9]* /sys/class/net/sltask*; do
                if test -e "$path"; then echo busy; exit; fi
            done
            if grep -q 'tmp-overlay-upper' /proc/self/mountinfo; then echo busy; else echo clean; fi
        """)
        if result == "clean":
            return
        time.sleep(0.05)
    raise RuntimeError("task resources survived cancellation")


def check_interrupts():
    for sent in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        process = subprocess.Popen([sys.argv[1], "run", IMAGE, "sh", "-ec",
                                    "echo ready; exec >/dev/null 2>&1; sleep 120 & wait"], stdout=subprocess.PIPE,
                                   preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        try:
            check(process.stdout.readline() == b"ready\n", "task did not start")
        finally:
            process.send_signal(sent)
            process.wait(timeout=5)
        check(process.returncode == -sent, f"CLI survived {sent.name}")
        wait_clean()


def check_lost_clients():
    waiting = frame(IMAGE.encode(), b"bridge", b"sh", b"-ec", b"echo ready; sleep 120 & wait")
    check(exchange(waiting, leave_after=10) == b"\x01\x00\x00\x06ready\n", "task did not start")
    exchange(waiting[:12], leave_after=0)
    exchange(frame(b"local/no-such-image", b"bridge", b"true"), leave_after=0)
    wait_clean()
    run(IMAGE, "true")


def check_restart():
    image = docker("image", "inspect", "--format", "{{.Id}}", IMAGE)
    before = docker("ps", "-aq", "--no-trunc")
    for command in ("stop", "start"):
        subprocess.run([sys.argv[1], command], check=True, timeout=35, stdout=subprocess.DEVNULL)
    for reference in (IMAGE, IMAGE, image, image[7:], f"alpine@{image}"):
        out, _ = run(reference, "sh", "-ec", "test ! -e /proof; echo kept >/proof; cat /proof")
        check(out == b"kept\n", f"wrong output from {reference} after a restart")
    run(f"alpine@sha256:{'0' * 64}", "true", status=125)
    check(docker("ps", "-aq", "--no-trunc") == before, "a task left a Docker container")


def main():
    path = Path(os.environ["SUPALIGHT_HOME"]) / "run.sock"
    check(path.stat().st_mode & 0o777 == 0o600, "task socket must be private")
    check_framing()
    with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
        list(pool.map(isolated, range(48)))
    check_placement()
    run("--network=host", IMAGE, "true", status=125)
    run("local/no-such-image", "true", status=125)
    run("local/smoke", "sh", "-ec", 'test "$(cat /check)" = built; test -z "$1"', "check", "")
    image = docker("image", "inspect", "--format", "{{.Id}}", IMAGE)
    out, err = run(image, "sh", "-c", "head -c 1048585 /dev/zero; head -c 131073 /dev/zero >&2")
    check(out == bytes(1048585) and err == bytes(131073), "truncated binary streams")
    check_tags()
    check_command()
    check_interrupts()
    check_lost_clients()
    check_restart()


if __name__ == "__main__":
    main()
