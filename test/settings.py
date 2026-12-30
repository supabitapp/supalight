import os
import platform
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

from idle import wait_for_sleep
from network import IMAGE, callback, docker, listen


def fresh_disk():
    with (Path(os.environ["SUPALIGHT_HOME"]) / "data.raw").open("rb") as disk:
        disk.seek(1024)
        superblock = disk.read(1024)
    if struct.unpack_from("<H", superblock, 0x38)[0] != 0xef53:
        raise RuntimeError("Expected an ext4 data disk")
    compat, _, ro_compat = struct.unpack_from("<III", superblock, 0x5c)
    has_journal = bool(compat & 0x4)
    fast_commit = bool(compat & 0x400)
    verity = bool(ro_compat & 0x8000)
    if not has_journal or fast_commit or not verity:
        raise RuntimeError(f"Unexpected ext4 features: {has_journal=}, {fast_commit=}, {verity=}")


def restart(**settings):
    cli = sys.argv[1]
    subprocess.run([cli, "stop"], check=True, timeout=35)
    subprocess.run([cli, "start"], check=True, timeout=35, env={**os.environ, **settings})


def start(**settings):
    return subprocess.run([sys.argv[1], "start"], capture_output=True, timeout=35, text=True,
                          env={**os.environ, **settings})


def status():
    return subprocess.run([sys.argv[1], "status"], capture_output=True, timeout=10, text=True).stdout.splitlines()


def refused(active, **settings):
    result = start(**active, **settings)
    reason = result.stderr
    named = all(f"{name}={value}" in reason for name, value in settings.items())
    if result.returncode != 1 or result.stdout or reason.count("\n") != 1 or not named or "supalight stop" not in reason:
        raise RuntimeError(f"start accepted or misreported changed settings {settings}: {result!r}")


def host_ports():
    with listen() as permitted, listen() as blocked:
        restart(SUPALIGHT_HOST_PORTS=str(permitted.getsockname()[1]))
        callback(permitted)
        callback(blocked, allowed=False)
        callback(blocked, allowed=False, host="192.0.2.254")
        restart(SUPALIGHT_HOST_PORTS="none")
        callback(permitted, allowed=False)
        if status()[1:] != ["Host callback ports: none", "Shared directory: none"]:
            raise RuntimeError(f"status hid the callback restriction: {status()}")


def repeated_start():
    restart()
    grants = ["Host callback ports: all", "Shared directory: none"]
    with tempfile.TemporaryDirectory(prefix="supalight grant ") as folder, listen() as service:
        changes = [{"SUPALIGHT_HOST_PORTS": "none"}, {"SUPALIGHT_SHARE": folder},
                   {"SUPALIGHT_SHARE": folder, "SUPALIGHT_SHARE_MODE": "rw"}, {"SUPALIGHT_CPUS": "2"}]
        for change in changes:
            refused({}, **change)
        if start().returncode or status() != ["Running at " + os.environ["DOCKER_HOST"], *grants]:
            raise RuntimeError(f"an unchanged start failed or status lost the grants: {status()}")
        callback(service)
        nap = {"SUPALIGHT_IDLE_SECONDS": "1"}
        restart(**nap)
        wait_for_sleep(sys.argv[1])
        for change in changes:
            refused(nap, **change)
        if status() != ["Sleeping at " + os.environ["DOCKER_HOST"], *grants]:
            raise RuntimeError(f"a refused start or status woke the VM: {status()}")
        restart(SUPALIGHT_HOST_PORTS="none")
        if status()[1] != "Host callback ports: none":
            raise RuntimeError(f"an explicit restart did not apply the new grant: {status()}")
        callback(service, allowed=False)


def retired():
    subprocess.run([sys.argv[1], "stop"], check=True, timeout=35)
    image = "sha256:" + "0" * 64
    for active in (False, True):
        result = start(SUPALIGHT_CACHE_IMAGES=image)
        reason = result.stderr
        if (result.returncode != 2 or result.stdout or reason.count("\n") != 1 or
                "SUPALIGHT_CACHE_IMAGES was removed" not in reason or "--device=supalight.dev/rosetta=cached" not in reason):
            raise RuntimeError(f"retired setting accepted or unexplained: {result!r}")
        if not active:
            if status() != ["Stopped or starting"]:
                raise RuntimeError("a retired setting started the VM")
            subprocess.run([sys.argv[1], "start"], check=True, timeout=35, stdout=subprocess.DEVNULL)


def swap():
    for value in ("-2", "abc", "3", "8194"):
        result = subprocess.run([sys.argv[1], "start"], capture_output=True, timeout=35,
                                env={**os.environ, "SUPALIGHT_SWAP_MIB": value})
        if result.returncode != 2 or b"SUPALIGHT_SWAP_MIB" not in result.stderr:
            raise RuntimeError(f"Invalid swap size accepted: {value}")
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-version"], text=True)
    if any(int(version.split(".")[0]) < 27 for version in (platform.mac_ver()[0], sdk)):
        return
    restart(SUPALIGHT_SWAP_MIB="512")
    service = docker("run", "--rm", "-d", IMAGE, "sleep", "120")
    try:
        boot = ("exec", service, "cat", "/proc/sys/kernel/random/boot_id")
        initial = docker(*boot)
        for _ in range(2):
            docker("run", "--rm", "--memory=64m", "--memory-swap=384m", "--shm-size=224m", IMAGE,
                   "sh", "-ec", """
                set -o pipefail
                test "$(cat /sys/fs/cgroup/memory.swap.max)" = 335544320
                dd if=/dev/urandom bs=1M count=192 2>/dev/null | tee /dev/shm/data | sha256sum >/tmp/digest
                test "$(stat -c %s /dev/shm/data)" = 201326592
                test "$(cat /sys/fs/cgroup/memory.swap.current)" -gt 100000000
                test "$(sha256sum </dev/shm/data)" = "$(cat /tmp/digest)"
            """)
            if docker(*boot) != initial:
                raise RuntimeError("VM restarted while paging")
    finally:
        docker("rm", "-f", service)
    restart()
    if "/dev/slmem" in docker("run", "--rm", IMAGE, "cat", "/proc/swaps"):
        raise RuntimeError("Swap stayed enabled after restarting without it")


def sharing():
    mount = ["--mount", "type=bind,source=/mnt/share,target=/work"]
    with tempfile.TemporaryDirectory(prefix="supalight files ") as folder:
        source = Path(folder) / "source"
        source.write_text("host")
        restart(SUPALIGHT_SHARE=folder)
        docker("run", "--rm", *mount, IMAGE, "sh", "-ec", """
            test "$(cat /work/source)" = host
            if touch /work/unexpected 2>/dev/null; then exit 1; fi
        """)
        if (Path(folder) / "unexpected").exists():
            raise RuntimeError("read-only share accepted a write")
        restart(SUPALIGHT_SHARE=folder, SUPALIGHT_SHARE_MODE="rw")
        docker("run", "--rm", *mount, IMAGE, "sh", "-ec", "echo guest > /work/destination")
        if (Path(folder) / "destination").read_text() != "guest\n":
            raise RuntimeError("guest update missing on Mac")
        restart()
        docker("run", "--rm", *mount, IMAGE, "test", "!", "-e", "/work/source")
        subprocess.run([sys.argv[1], "stop"], check=True, timeout=35)
        state = os.environ["SUPALIGHT_HOME"]
        result = subprocess.run([sys.argv[1], "start"], capture_output=True, timeout=35,
                                env={**os.environ, "SUPALIGHT_SHARE": state})
        if not result.returncode:
            raise RuntimeError("shared directory exposed the VM state")


if __name__ == "__main__":
    fresh_disk()
    retired()
    repeated_start()
    host_ports()
    sharing()
    swap()
