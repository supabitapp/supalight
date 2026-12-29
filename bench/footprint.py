import argparse
import csv
import ctypes
import sys
import time


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_byte * 16)] + [
        (field, ctypes.c_uint64) for field in (
            "user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired",
            "resident", "footprint", "started", "exited", "child_user", "child_system",
            "child_idle", "child_interrupts", "child_pageins", "child_elapsed", "read", "written"
        )
    ]


def main():
    parser = argparse.ArgumentParser(description="Sample macOS physical footprint every 50 ms.")
    parser.add_argument("engine", nargs="+", metavar="NAME=PID[,PID...]")
    parser.add_argument("--seconds", type=float, default=90)
    args = parser.parse_args()
    if args.seconds <= 0:
        parser.error("seconds must be positive")
    groups = {}
    for entry in args.engine:
        label, pids = entry.split("=", 1)
        if label in groups:
            parser.error("engine names must be unique")
        groups[label] = [int(pid) for pid in pids.split(",")]
        if len(set(groups[label])) != len(groups[label]):
            parser.error("duplicate PID in " + label)
    usage = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True).proc_pid_rusage
    timebase = (ctypes.c_uint32 * 2)()
    if ctypes.CDLL(None).mach_timebase_info(ctypes.byref(timebase)):
        raise RuntimeError("mach_timebase_info failed")
    seconds_per_tick = timebase[0] / timebase[1] / 1e9
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["seconds", "engine", "footprint_mib", "cpu_seconds", "missing_pids"])
    identities = {}
    cpu_ticks = {}
    started = time.monotonic()
    while True:
        elapsed = time.monotonic() - started
        for name, pids in groups.items():
            memory = cpu = 0
            missing = []
            for pid in pids:
                record = Usage()
                valid = usage(pid, 2, ctypes.byref(record)) == 0
                if pid not in identities:
                    if not valid:
                        raise RuntimeError(f"Cannot sample PID {pid} for {name}")
                    identities[pid] = record.started
                if valid and identities[pid] == record.started:
                    memory += record.footprint
                    cpu_ticks[pid] = record.user + record.system
                else:
                    missing.append(str(pid))
                cpu += cpu_ticks[pid]
            writer.writerow([round(elapsed, 3), name, round(memory / 2**20, 2),
                             round(cpu * seconds_per_tick, 4), ",".join(missing)])
        sys.stdout.flush()
        if elapsed >= args.seconds:
            break
        time.sleep(0.05)


if __name__ == "__main__":
    main()
