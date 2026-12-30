import argparse
import contextlib
import csv
import os
from pathlib import Path
import subprocess
import sys
import time

from boots import check_stopped
from cycles import CASES, Engine, order
from tasks import lifecycle


def engine_state(client):
    client.request("GET", "/_ping")
    response = client.getresponse()
    state = response.getheader("Supalight-Engine")
    if response.read() != b"OK" or response.status != 200 or state not in (None, "dormant"):
        raise RuntimeError(f"{client.label}: invalid jobs ping")
    return state or "not-dormant"


def checked_job(client, image):
    started = time.perf_counter()
    code = lifecycle(client, image, "bridge", CASES["arm64-write-read"][2])
    if code != 37:
        raise RuntimeError(f"{client.label}: expected exit 37, got {code}")
    return round((time.perf_counter() - started) * 1000, 3)


def jobs_trial(client, cli, env, image):
    started = time.perf_counter()
    subprocess.run([cli, "start", "--jobs"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)
    start_ms = round((time.perf_counter() - started) * 1000, 3)
    before = engine_state(client)
    first = checked_job(client, image)
    elapsed = round((time.perf_counter() - started) * 1000, 3)
    after = engine_state(client)
    second = checked_job(client, image)
    return [image, start_ms, first, second, elapsed, before, after, engine_state(client)]


def main():
    parser = argparse.ArgumentParser(description="Time the first and second job from each image after boot.")
    parser.add_argument("home", type=Path, help="stopped test instance with the ARM64 images on disk")
    parser.add_argument("--engine", action="append", nargs=2, required=True, metavar=("NAME", "CLI"))
    parser.add_argument("--rounds", type=int, default=12)
    parser.add_argument("--start-jobs", metavar="IMAGE", help="time start --jobs and two checked jobs on a local image")
    args = parser.parse_args()
    if args.start_jobs == "":
        parser.error("provide a local image tag or ID")
    home = args.home.resolve()
    if not (home / "data.raw").is_file() or args.rounds < 1:
        parser.error("provide a preloaded instance and at least one round")
    env = {**os.environ, "SUPALIGHT_HOME": str(home), "SUPALIGHT_IDLE_SECONDS": "0"}
    writer = csv.writer(sys.stdout, lineterminator="\n")
    if args.start_jobs:
        writer.writerow(["engine", "round", "image", "start_ms", "first_ms", "second_ms", "start_to_first_ms",
                         "engine_before", "engine_after_first", "engine_after_second"])
    else:
        writer.writerow(["engine", "round", "position", "workload", "first_ms", "second_ms"])
    for trial in range(args.rounds):
        cases = ["arm64-true", "arm64-node"]
        if trial % 2:
            cases.reverse()
        for label, cli in order(args.engine, trial if args.start_jobs else trial // 2):
            check_stopped(str(home / "docker.sock"))
            endpoint = subprocess.check_output([cli, "jobs"], env=env, text=True, timeout=5).strip()
            if not args.start_jobs:
                subprocess.run([cli, "start"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)
            elif endpoint != f"unix://{home}/jobs.sock":
                raise RuntimeError(f"{label}: unexpected jobs socket {endpoint}")
            try:
                with contextlib.closing(Engine(label + "=" + endpoint)) as client:
                    if args.start_jobs:
                        writer.writerow([label, trial + 1, *jobs_trial(client, cli, env, args.start_jobs)])
                        sys.stdout.flush()
                        continue
                    for position, case in enumerate(cases, 1):
                        first = client.cycle(case, "bridge")[-1]
                        second = client.cycle(case, "bridge")[-1]
                        writer.writerow([label, trial + 1, position, case, first, second])
                        sys.stdout.flush()
            finally:
                subprocess.run([cli, "stop"], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
