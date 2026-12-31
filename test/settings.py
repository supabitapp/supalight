import os
import struct
import subprocess
import sys
from pathlib import Path

from idle import check, supalight, wait_for_sleep
from network import callback, listen


def fresh_disk():
    with (Path(os.environ["SUPALIGHT_HOME"]) / "data.raw").open("rb") as disk:
        disk.seek(1024)
        superblock = disk.read(1024)
    check(struct.unpack_from("<H", superblock, 0x38)[0] == 0xef53, "Expected an ext4 data disk")
    compat, _, ro_compat = struct.unpack_from("<III", superblock, 0x5c)
    has_journal = bool(compat & 0x4)
    fast_commit = bool(compat & 0x400)
    verity = bool(ro_compat & 0x8000)
    check(has_journal and not fast_commit and verity, f"Unexpected ext4 features: {has_journal=}, {fast_commit=}, {verity=}")


def restart(**settings):
    supalight("stop")
    supalight("start", **settings)


def status():
    return supalight("status").splitlines()


def refused(active, **settings):
    result = subprocess.run([sys.argv[1], "start"], capture_output=True, timeout=35, text=True,
                            env={**os.environ, **active, **settings})
    reason = result.stderr
    named = all(f"{name}={value}" in reason for name, value in settings.items())
    check(result.returncode == 1 and not result.stdout and reason.count("\n") == 1 and named and "supalight stop" in reason,
          f"start accepted or misreported changed settings {settings}: {result!r}")


def host_ports():
    with listen() as permitted, listen() as blocked:
        restart(SUPALIGHT_HOST_PORTS=str(permitted.getsockname()[1]))
        callback(permitted)
        callback(blocked, allowed=False)
        callback(blocked, allowed=False, host="192.0.2.254")
        restart(SUPALIGHT_HOST_PORTS="none")
        callback(permitted, allowed=False)
        seen = status()
        check(seen[1:] == ["Host callback ports: none"], f"status hid the callback restriction: {seen}")


def repeated_start():
    restart()
    grants = ["Host callback ports: all"]
    with listen() as service:
        changes = [{"SUPALIGHT_HOST_PORTS": "none"}, {"SUPALIGHT_CPUS": "2"},
                   {"SUPALIGHT_CPUS": "2", "SUPALIGHT_MEMORY_MIB": "2048"}]
        for change in changes:
            refused({}, **change)
        supalight("start")
        seen = status()
        check(seen == ["Running at " + os.environ["DOCKER_HOST"], *grants], f"an unchanged start lost the grants: {seen}")
        callback(service)
        nap = {"SUPALIGHT_IDLE_SECONDS": "1"}
        restart(**nap)
        wait_for_sleep()
        for change in changes:
            refused(nap, **change)
        seen = status()
        check(seen == ["Sleeping at " + os.environ["DOCKER_HOST"], *grants], f"a refused start or status woke the VM: {seen}")
        restart(SUPALIGHT_HOST_PORTS="none")
        seen = status()
        check(seen[1] == "Host callback ports: none", f"an explicit restart did not apply the new grant: {seen}")
        callback(service, allowed=False)


if __name__ == "__main__":
    fresh_disk()
    repeated_start()
    host_ports()
