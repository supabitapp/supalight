import argparse
import contextlib
import csv
import os
from pathlib import Path
import subprocess
import sys

from boots import check_stopped
from cycles import Engine, order


def main():
    parser = argparse.ArgumentParser(description="Time the first and second job from each image after boot.")
    parser.add_argument("home", type=Path, help="stopped test instance with both ARM64 images on disk")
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
            endpoint = subprocess.check_output([cli, "jobs"], env=env, text=True, timeout=5).strip()
            subprocess.run([cli, "start"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)
            try:
                with contextlib.closing(Engine(label + "=" + endpoint)) as client:
                    for position, case in enumerate(cases, 1):
                        first = client.cycle(case, "bridge")[-1]
                        second = client.cycle(case, "bridge")[-1]
                        writer.writerow([label, trial + 1, position, case, first, second])
                        sys.stdout.flush()
            finally:
                subprocess.run([cli, "stop"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
