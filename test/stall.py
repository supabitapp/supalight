import argparse
import concurrent.futures
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT.parent / "bench"))
from cycles import ALPINE, Engine

CLIENTS = 12
BOOT_SECONDS = 6


def stress(cli, seconds, limit):
    home = tempfile.mkdtemp(prefix="supalight-stall.", dir="/tmp")
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("SUPALIGHT_", "DOCKER_")) and key != "BUILDX_BUILDER"}
    env["SUPALIGHT_HOME"] = home
    env["DOCKER_HOST"] = url = subprocess.check_output([cli, "socket"], env=env, text=True).strip()
    deadline = time.monotonic() + seconds
    stalled = threading.Event()
    boots = 0
    totals = []

    def client(end):
        engine = Engine("stall=" + url)
        engine.timeout = limit
        while time.monotonic() < end and not stalled.is_set():
            started = time.perf_counter()
            try:
                engine.cycle("arm64-true", "bridge")
            except TimeoutError:
                stalled.set()
                break
            totals.append(time.perf_counter() - started)
        engine.close()

    while time.monotonic() < deadline and not stalled.is_set():
        subprocess.run([cli, "start"], env=env, check=True, capture_output=True)
        try:
            if not boots:
                subprocess.run([ROOT / "pull", "linux/arm64", ALPINE], env=env, check=True, capture_output=True)
            boots += 1
            end = time.monotonic() + BOOT_SECONDS
            with concurrent.futures.ThreadPoolExecutor(CLIENTS) as pool:
                list(pool.map(client, [end] * CLIENTS))
        finally:
            subprocess.run([cli, "stop"], env=env, check=True, capture_output=True)
    shutil.rmtree(home)
    print(f"{boots} boots, {len(totals)} cycles, slowest {max(totals) * 1000:.0f} ms, {'STALLED' if stalled.is_set() else 'no stall'}", flush=True)
    return stalled.is_set()


def main():
    parser = argparse.ArgumentParser(description="Start containers from 12 clients on several VMs until one start hangs.")
    parser.add_argument("cli")
    parser.add_argument("--vms", type=int, default=4)
    parser.add_argument("--seconds", type=float, default=60)
    parser.add_argument("--limit", type=float, default=6, help="seconds after which a request counts as hung")
    args = parser.parse_args()
    with concurrent.futures.ThreadPoolExecutor(args.vms) as pool:
        stalls = sum(pool.map(lambda _: stress(args.cli, args.seconds, args.limit), range(args.vms)))
    sys.exit(1 if stalls else 0)


if __name__ == "__main__":
    main()
