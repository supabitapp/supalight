import argparse
import csv
import os
from pathlib import Path
import subprocess
import sys
import time

from boots import check_stopped
from cycles import CASES, order
from tasks import task


def timed(runner, case):
    _, image, command = CASES[case]
    started = time.perf_counter()
    code = task(runner, image, "bridge", command)
    if code:
        raise RuntimeError(f"{case}: expected exit 0, got {code}")
    return round((time.perf_counter() - started) * 1000, 3)


def main():
    parser = argparse.ArgumentParser(description="Time the first and second one-shot task from each image after boot.")
    parser.add_argument("home", type=Path, help="stopped test instance with the ARM64 images on disk")
    parser.add_argument("--engine", action="append", nargs=2, required=True, metavar=("NAME", "CLI"))
    parser.add_argument("--rounds", type=int, default=12)
    args = parser.parse_args()
    home = args.home.resolve()
    if not (home / "data.raw").is_file() or args.rounds < 1:
        parser.error("provide a preloaded instance and at least one round")
    env = {**os.environ, "SUPALIGHT_HOME": str(home), "SUPALIGHT_IDLE_SECONDS": "0"}
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["engine", "round", "position", "workload", "first_ms", "second_ms"])
    for trial in range(args.rounds):
        cases = ["arm64-true", "arm64-node"]
        if trial % 2:
            cases.reverse()
        for label, cli in order(args.engine, trial // 2):
            check_stopped(str(home / "docker.sock"))
            subprocess.run([cli, "start"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)
            try:
                for position, case in enumerate(cases, 1):
                    writer.writerow([label, trial + 1, position, case, timed(home / "run.sock", case),
                                     timed(home / "run.sock", case)])
                    sys.stdout.flush()
            finally:
                subprocess.run([cli, "stop"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
