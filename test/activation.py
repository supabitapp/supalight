import contextlib
import os
import subprocess
import sys

from idle import output, wait_for_sleep
from tasks import IMAGE, check, docker, run


def status(cli):
    return output(cli, "status").splitlines()[0]


def restart(cli, **settings):
    output(cli, "stop")
    subprocess.run([cli, "start"], check=True, timeout=35, env={**os.environ, **settings}, stdout=subprocess.DEVNULL)


@contextlib.contextmanager
def awake(cli, image):
    task = subprocess.Popen([cli, "run", image, "sh", "-ec", "echo ready; sleep 30"], stdout=subprocess.PIPE)
    try:
        check(task.stdout.readline() == b"ready\n", f"task from {image} did not start")
        yield
    finally:
        task.terminate()
        task.wait(timeout=5)


def handle(image):
    return run(image, "sh", "-ec", "echo ${HANDLE:-plain}")[0].decode().strip()


def check_limits(service):
    mib = 1024 * 1024
    fields = "{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.PidsLimit}}"
    config = docker("inspect", "-f", fields, service)
    check(config == f"{64 * mib} {96 * mib} 48", f"wrong Docker limits: {config}")
    limits = docker("exec", service, "cat", "/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory.swap.max",
                    "/sys/fs/cgroup/pids.max")
    check(limits == f"{64 * mib}\n{32 * mib}\n48", f"wrong service limits: {limits}")


def check_service(cli, running):
    service = docker("run", "-d", "--pull=never", "--restart=always", IMAGE,
                     "sh", "-ec", "trap 'exit 0' TERM; sleep 120 & wait")
    try:
        docker("exec", service, "sh", "-ec", "echo saved >/proof")
        docker("update", "--memory=64m", "--memory-swap=96m", "--pids-limit=48", service)
        check_limits(service)
        restart(cli)
        check(status(cli) == running, "Docker did not start with a restart policy")
        check(docker("exec", service, "cat", "/proof") == "saved", "service did not resume with its files")
        check_limits(service)
    finally:
        docker("rm", "-f", service)


def check_dormant(cli, running):
    dormant = running + " (Docker dormant)"
    tag, moved = "local/handle:check", "local/handle:moved"
    source = docker("create", IMAGE, "true")
    try:
        docker("commit", "-c", "ENV HANDLE=moved", source, moved)
    finally:
        docker("rm", source)
    try:
        docker("tag", IMAGE, tag)
        check(handle(tag) == "plain", "tag selected the wrong image")
        docker("tag", moved, tag)
        check(handle(tag) == "moved", "repointed tag kept the old image")
        wait_for_sleep(cli)
        with awake(cli, tag):
            check(status(cli) == dormant, "a prepared image started Docker")
            check(handle(tag) == "moved", "repointed tag ran a stale image after wake")
            check(status(cli) == dormant, "status or a second task started Docker")
            docker("image", "rm", tag)
            check(status(cli) == running, "first Docker command did not activate the engine")
        wait_for_sleep(cli)
        run(tag, "true", status=125)
        check(handle(moved) == "moved", "removing one tag broke the image under its other tag")
        saved = docker("create", IMAGE, "true")
        try:
            wait_for_sleep(cli)
            with awake(cli, moved):
                check(status(cli) == running, "Docker stayed dormant with a saved container")
        finally:
            docker("rm", saved)
    finally:
        subprocess.run(["docker", "image", "rm", tag, moved], capture_output=True, timeout=20)


def main(cli):
    running = "Running at " + os.environ["DOCKER_HOST"]
    check_service(cli, running)
    restart(cli, SUPALIGHT_IDLE_SECONDS="1")
    check(status(cli) == running, "start left Docker dormant")
    try:
        check_dormant(cli, running)
    finally:
        restart(cli)
    check(status(cli) == running, "plain start left Docker dormant")


if __name__ == "__main__":
    main(sys.argv[1])
