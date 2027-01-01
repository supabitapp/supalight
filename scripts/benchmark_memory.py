import argparse
import ctypes
import json
import statistics
import subprocess
import sys
import time
import uuid
from pathlib import Path

from benchmark import IMAGE, Docker

MIB = 1 << 20
ALLOCATE = """
import sys, time
block = bytearray(b"\\xa5") * (int(sys.argv[1]) << 20)
print("ready", flush=True)
sys.stdin.read()
"""
CACHE = """
import os, sys
block = os.urandom(1 << 20)
with open("/volume/data", "wb") as file:
    for _ in range(int(sys.argv[1])):
        file.write(block)
    os.fsync(file.fileno())
with open("/volume/data", "rb") as file:
    while file.read(1 << 20):
        pass
"""
LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib")


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in (
        "user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired", "resident", "footprint",
        "started", "exited")]


def usage(pid):
    data = Usage()
    return data if LIBPROC.proc_pid_rusage(pid, 0, ctypes.byref(data)) == 0 else None


def owners(marks):
    listing = subprocess.run(["lsof", "-nP", "-w", "-u", str(Path.home().stat().st_uid), "-F", "pn"],
                             text=True, errors="replace", capture_output=True).stdout
    found, pid = {}, 0
    for line in listing.splitlines():
        if line[0] == "p":
            pid = int(line[1:])
        elif line[0] == "n" and any(mark in line for mark in marks):
            name = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], text=True, capture_output=True).stdout.strip()
            if name and not name.endswith(("lsof", "/docker")) and "ython" not in name:
                found[pid] = name
    return found


def total(pids):
    rows = [row for row in map(usage, pids) if row]
    return {"footprint_mib": sum(row.footprint for row in rows) / MIB,
            "resident_mib": sum(row.resident for row in rows) / MIB}


def settled(pids, seconds):
    time.sleep(max(0, seconds - 2))
    rows = []
    for _ in range(5):
        rows.append(total(pids))
        time.sleep(0.4)
    return {key: statistics.median(row[key] for row in rows) for key in rows[0]}


def main():
    parser = argparse.ArgumentParser(description="Measure the Mac memory one running Docker engine holds.")
    parser.add_argument("socket")
    parser.add_argument("marks", nargs="+", help="path fragments that only this engine's processes have open")
    parser.add_argument("--allocate", type=int, default=3072, help="MiB one container allocates")
    parser.add_argument("--cache", type=int, default=2048, help="MiB one container writes to a volume and reads back")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    docker = Docker(f"unix://{args.socket}")
    try:
        docker("image", "inspect", IMAGE)
    except RuntimeError:
        docker("pull", IMAGE, timeout=300)
    name = "memory-" + uuid.uuid4().hex
    phases = {}
    try:
        docker("run", "-d", "--name", name, IMAGE, "sleep", "infinity")
        found = owners(args.marks)
        if not found:
            raise RuntimeError("No engine process found")
        pids = list(found)
        phases["idle"] = settled(pids, 5)
        holder = subprocess.Popen([*docker.command, "run", "--rm", "-i", "--name", name + "-hold", IMAGE, "python", "-c",
                                   ALLOCATE, str(args.allocate)], env=docker.env, text=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        if holder.stdout.readline() != "ready\n":
            raise RuntimeError("The allocating container failed")
        phases["held"] = settled(pids, 2)
        holder.stdin.close()
        holder.wait(timeout=60)
        phases["freed_5s"] = settled(pids, 5)
        phases["freed_20s"] = settled(pids, 15)
        docker("run", "--rm", "--name", name + "-cache", "--mount", f"type=volume,src={name},dst=/volume", IMAGE,
               "python", "-c", CACHE, str(args.cache), timeout=300)
        phases["cached_5s"] = settled(pids, 5)
        phases["cached_20s"] = settled(pids, 15)
        docker("volume", "rm", name)
        phases["deleted_10s"] = settled(pids, 10)
    finally:
        for suffix in ("-hold", "-cache", ""):
            subprocess.run([*docker.command, "rm", "-fv", name + suffix], env=docker.env, capture_output=True)
        subprocess.run([*docker.command, "volume", "rm", "-f", name], env=docker.env, capture_output=True)
    rise = phases["held"]["footprint_mib"] - phases["idle"]["footprint_mib"]
    result = {"processes": sorted(set(found.values())), "allocate_mib": args.allocate, "cache_mib": args.cache,
              "counted": rise / args.allocate, "phases": phases}
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    for phase, row in phases.items():
        print(f"{phase:<12} {row['footprint_mib']:8.0f} MiB footprint {row['resident_mib']:8.0f} MiB resident")
    print(f"allocation seen in footprint: {result['counted']:.0%}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
