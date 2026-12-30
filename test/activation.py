import os
import subprocess
import sys

from idle import output
from jobs import checked_cycle, container, jobs, rejected, url
from streams import get
from tasks import IMAGE, check, docker


def restart_jobs(cli):
    output(cli, "stop")
    ready = output(cli, "start", "--jobs")
    check(f"DOCKER_HOST={url}" in ready, "start --jobs did not advertise the jobs socket")


def check_dormant(cli):
    check("Docker dormant" in output(cli, "status"), "expected jobs without Docker")
    with get("jobs", "/_ping") as ping:
        check(ping.read() == b"OK" and ping.getheader("Supalight-Engine") == "dormant", "status woke Docker")


def check_limits(service):
    mib = 1024 * 1024
    fields = "{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.PidsLimit}}"
    config = docker("inspect", "-f", fields, service)
    check(config == f"{64 * mib} {96 * mib} 48", f"wrong Docker limits: {config}")
    limits = docker("exec", service, "cat", "/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory.swap.max",
                    "/sys/fs/cgroup/pids.max")
    check(limits == f"{64 * mib}\n{32 * mib}\n48", f"wrong service limits: {limits}")


def handle_output(image):
    with container(image, "sh", "-ec", "echo ${HANDLE:-plain}") as job:
        jobs("start", job)
        check(jobs("wait", job) == "0", f"job from {image} failed")
        return jobs("logs", job)


def check_handles(cli):
    tag, moved = "local/handle:check", "local/handle:moved"
    source = docker("create", IMAGE, "true")
    try:
        docker("commit", "-c", "ENV HANDLE=moved", source, moved)
    finally:
        docker("rm", source)
    try:
        docker("tag", IMAGE, tag)
        check(handle_output(tag) == "plain", "tag selected the wrong image")
        docker("tag", moved, tag)
        check(handle_output(tag) == "moved", "repointed tag kept the old image")
        restart_jobs(cli)
        check_dormant(cli)
        check(handle_output(tag) == "moved", "repointed tag ran a stale image after restart")
        check_dormant(cli)
        docker("image", "rm", tag)
        restart_jobs(cli)
        check_dormant(cli)
        rejected("create", tag, "true")
        check(handle_output(moved) == "moved", "removing one tag broke the image under its other tag")
    finally:
        subprocess.run(["docker", "image", "rm", tag, moved], capture_output=True, timeout=20)


def main(cli):
    running = "Running at " + os.environ["DOCKER_HOST"]
    restart_jobs(cli)
    check(not jobs("ps", "-aq"), "unexpected jobs after restart")
    check_dormant(cli)
    service = docker("run", "-d", "--pull=never", "--restart=always", IMAGE,
                     "sh", "-ec", "trap 'exit 0' TERM; sleep 120 & wait")
    try:
        check(output(cli, "status") == running, "first Docker command did not activate the engine")
        docker("exec", service, "sh", "-ec", "echo saved >/proof")
        docker("update", "--memory=64m", "--memory-swap=96m", "--pids-limit=48", service)
        check_limits(service)
        restart_jobs(cli)
        check(output(cli, "status") == running, "Docker stayed dormant with a restart policy")
        check(docker("exec", service, "cat", "/proof") == "saved", "service did not resume with its files")
        check_limits(service)
    finally:
        docker("rm", "-f", service)

    checked_cycle(None)
    restart_jobs(cli)
    check_dormant(cli)
    checked_cycle(None)
    check_dormant(cli)
    check_handles(cli)
    output(cli, "start")
    check(output(cli, "status") == running, "plain start left Docker dormant")


if __name__ == "__main__":
    main(sys.argv[1])
