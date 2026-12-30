import os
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
    moved = {"SUPALIGHT_CACHE_IMAGES": "--device=supalight.dev/rosetta=cached", "SUPALIGHT_SWAP_MIB": "SUPALIGHT_MEMORY_MIB"}
    for active in (False, True):
        for name, instead in moved.items():
            result = start(**{name: "1024"})
            reason = result.stderr
            if (result.returncode != 2 or result.stdout or reason.count("\n") != 1 or
                    f"{name} was removed" not in reason or instead not in reason):
                raise RuntimeError(f"retired setting accepted or unexplained: {result!r}")
        if not active:
            if status() != ["Stopped or starting"]:
                raise RuntimeError("a retired setting started the VM")
            subprocess.run([sys.argv[1], "start"], check=True, timeout=35, stdout=subprocess.DEVNULL)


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
