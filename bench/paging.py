import argparse
import csv
import ctypes
import os
from pathlib import Path
import subprocess
import sys
import time

from footprint import Usage


IMAGE = "alpine:3.23"
WORK = """
set -o pipefail
cd /dev/shm
dd if=/dev/urandom bs=1M count="$1" 2>/dev/null | tee data | sha256sum >/tmp/original
test "$(stat -c %s data)" = "$(($1 * 1048576))"
test "$(sha256sum <data)" = "$(cat /tmp/original)"
cat /sys/fs/cgroup/memory.swap.peak
"""


def sampler(home):
    pids = subprocess.check_output(["lsof", "-t", home / "machine.lock", home / "data.raw"], text=True)
    processes = set(map(int, pids.split()))
    if len(processes) != 3:
        raise RuntimeError("Expected the listener, VM worker and Virtualization service")
    usage = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pid_rusage
    starts = {}

    def sample():
        total = 0
        for pid in processes:
            record = Usage()
            if usage(pid, 2, ctypes.byref(record)) or starts.setdefault(pid, record.started) != record.started:
                raise RuntimeError(f"Lost VM process {pid}")
            total += record.footprint
        return round(total / 2**20, 2)

    return sample


def main():
    parser = argparse.ArgumentParser(description="Measure memory after a checked allocation with another service running.")
    parser.add_argument("home", type=Path)
    parser.add_argument("--resident-mib", type=int, required=True)
    parser.add_argument("--allocate-mib", type=int, default=768)
    parser.add_argument("--limit-mib", type=int, default=1024)
    parser.add_argument("--rounds", type=int, default=3)
    args = parser.parse_args()
    if not 0 < args.resident_mib <= args.limit_mib or not 0 < args.allocate_mib < args.limit_mib or args.rounds < 1:
        parser.error("Use positive sizes, leave headroom below the total limit and run at least one round")
    home = args.home.resolve()
    docker = ["docker", "--host", "unix://" + str(home / "docker.sock")]

    def run(*command):
        return subprocess.check_output([*docker, *command], text=True, timeout=30).strip()

    service = run("run", "--rm", "--pull=never", "-d", IMAGE, "sleep", "infinity")
    name = "paging-" + os.urandom(12).hex()
    try:
        identity = ("exec", service, "cat", "/proc/sys/kernel/random/boot_id")
        boot = run(*identity)
        sample = sampler(home)
        writer = csv.writer(sys.stdout, lineterminator="\n")
        writer.writerow(["resident_limit_mib", "total_limit_mib", "allocated_mib", "round", "seconds",
                         "swap_peak_mib", "before_mib", "peak_mib", "after_3s_mib"])
        for trial in range(1, args.rounds + 1):
            before = peak = sample()
            started = time.monotonic()
            with subprocess.Popen([*docker, "run", "--name", name, "--rm", "--pull=never", f"--memory={args.resident_mib}m",
                                   f"--memory-swap={args.limit_mib}m", f"--shm-size={args.allocate_mib + 16}m",
                                   IMAGE, "sh", "-ec", WORK, "verify", str(args.allocate_mib)],
                                  stdout=subprocess.PIPE, text=True) as process:
                try:
                    while process.poll() is None:
                        peak = max(peak, sample())
                        if time.monotonic() - started > 180:
                            raise TimeoutError("Allocation still running after three minutes")
                        time.sleep(0.05)
                except BaseException:
                    process.kill()
                    subprocess.run([*docker, "rm", "-f", name], timeout=30)
                    raise
                elapsed = time.monotonic() - started
                if process.returncode:
                    raise RuntimeError(f"Allocation or checksum failed with status {process.returncode}")
                swapped = int(process.stdout.read()) / 2**20
            if swapped < args.allocate_mib - args.resident_mib:
                raise RuntimeError("The workload did not page out the expected data")
            time.sleep(3)
            after = sample()
            if run(*identity) != boot:
                raise RuntimeError("VM restarted during the workload")
            writer.writerow([args.resident_mib, args.limit_mib, args.allocate_mib, trial, round(elapsed, 3),
                             round(swapped, 2), before, peak, after])
            sys.stdout.flush()
    finally:
        run("rm", "-f", service)


if __name__ == "__main__":
    main()
