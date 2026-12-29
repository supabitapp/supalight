import concurrent.futures
import contextlib
import http.client
import os
import socket
import subprocess
import sys
import time


def output(*args):
    return subprocess.check_output(args, text=True, timeout=20).strip()


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def boot_id():
    return output("docker", "run", "--rm", "--pull=never", "alpine:3.23",
                  "cat", "/proc/sys/kernel/random/boot_id")


def mac_address():
    return output("docker", "run", "--rm", "--pull=never", "--network=host", "alpine:3.23",
                  "cat", "/sys/class/net/eth0/address")


def wait_for_sleep(cli):
    for _ in range(4):
        time.sleep(2)
        if output(cli, "status").startswith("Sleeping at "):
            return
    raise RuntimeError("Supalight did not sleep after the last client left")


def wake_listeners(image):
    with contextlib.ExitStack() as clients:
        def send(service, request):
            stream = clients.enter_context(socket.socket(socket.AF_UNIX))
            stream.settimeout(15)
            stream.connect(os.path.join(os.environ["SUPALIGHT_HOME"], service + ".sock"))
            stream.sendall(request)
            return stream

        ping = b"GET /_ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        task = image.encode() + b"\0none\0/bin/sh\0-c\0exit 37\0"
        jobs = [send("jobs", ping) for _ in range(6)]
        tasks = [send("run", len(task).to_bytes(4, "big") + task) for _ in range(6)]
        for stream in jobs:
            with http.client.HTTPResponse(stream) as reply:
                reply.begin()
                check(reply.status == 200 and reply.read() == b"OK", "Jobs ping failed on wake")
        for stream in tasks:
            with stream.makefile("rb") as reply:
                check(reply.read(4) == bytes([3, 0, 0, 37]), "Wrong task exit status on wake")


def main(cli):
    os.environ["SUPALIGHT_IDLE_SECONDS"] = "1"
    output(cli, "start")
    initial = boot_id()
    address = mac_address()
    image = output("docker", "image", "inspect", "--format", "{{.Id}}", "alpine:3.23")
    name = output("docker", "run", "-d", "--rm", "alpine:3.23", "sleep", "120")
    try:
        time.sleep(2)
        output("docker", "pause", name)
        time.sleep(2)
        output("docker", "unpause", name)
        check(boot_id() == initial, "VM restarted with a live container")
    finally:
        output("docker", "rm", "-f", name)

    with socket.socket(socket.AF_UNIX) as stream:
        stream.settimeout(5)
        stream.connect(os.environ["DOCKER_HOST"].removeprefix("unix://"))
        stream.sendall(b"GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n")
        check(stream.recv(1024).startswith(b"HTTP/1.1 200"), "No event stream")
        time.sleep(2)
        check(boot_id() == initial, "VM restarted with an open event stream")

    stopped = output("docker", "create", "--restart=always", "alpine:3.23", "true")
    try:
        time.sleep(2)
        check(boot_id() == initial, "VM restarted despite a container restart policy")
        output("docker", "update", "--restart=no", stopped)
        output("docker", "start", "-a", stopped)
        wait_for_sleep(cli)
    except Exception:
        output("docker", "rm", "-f", stopped)
        raise
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as clients:
        boots = list(clients.map(lambda _: boot_id(), range(4)))
    check(len(set(boots)) == 1 and boots[0] != initial, "Clients did not wake the same new VM")
    check(mac_address() == address, "MAC address changed on wake")
    check(output("docker", "inspect", "-f", "{{.State.Status}}", stopped) == "exited",
          "Stopped container missing after wake")
    output("docker", "rm", stopped)
    wait_for_sleep(cli)
    wake_listeners(image)
    wait_for_sleep(cli)
    task_boot = output(cli, "run", image, "sh", "-ec", "cat /proc/sys/kernel/random/boot_id; sleep 3")
    check(task_boot != boots[0] and task_boot == boot_id(), "Task failed to wake or keep the VM awake")
    wait_for_sleep(cli)
    jobs = ["docker", "--host", output(cli, "jobs")]
    job = output(*jobs, "run", "-d", "alpine:3.23", "cat", "/proc/sys/kernel/random/boot_id")
    try:
        check(output(*jobs, "wait", job) == "0", "Job failed to wake the VM")
        time.sleep(2)
        job_boot = output(*jobs, "logs", job)
        check(task_boot != job_boot and job_boot == boot_id(), "VM slept with a retained job")
    finally:
        output(*jobs, "rm", "-f", job)
    wait_for_sleep(cli)
    output(cli, "stop")
    check(not os.path.exists(os.environ["DOCKER_HOST"].removeprefix("unix://")),
          "Socket survived an explicit stop while asleep")
    check(not os.path.exists(jobs[-1].removeprefix("unix://")), "Job socket survived stop")
    check(not os.path.exists(os.path.join(os.environ["SUPALIGHT_HOME"], "run.sock")), "Task socket survived stop")


if __name__ == "__main__":
    main(sys.argv[1])
