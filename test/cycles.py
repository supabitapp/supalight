import os
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATIENCE = 40


def main():
    image, rounds = sys.argv[1], int(sys.argv[2])
    with tempfile.TemporaryDirectory(prefix="slv-cyc-", dir="/tmp") as home, tempfile.TemporaryDirectory(dir=ROOT / ".build") as folder:
        env = {**os.environ, "SUPALIGHT_HOME": home, "SUPALIGHT_IDLE_SECONDS": "0", "DOCKER_HOST": f"unix://{home}/docker.sock"}
        env.pop("DOCKER_CONTEXT", None)

        def timed(*command):
            began = time.perf_counter()
            try:
                subprocess.run(command, env=env, check=True, timeout=PATIENCE, capture_output=True)
            except subprocess.SubprocessError as error:
                failures.append(f"round {index}: {command[-1]}: {error} {(error.stderr or b'').decode()[-200:]}")
                subprocess.run(["tail", "-5", f"{home}/machine.log"])
            return (time.perf_counter() - began) * 1000

        engine, docker = ROOT / ".build/supalight", ROOT / ".build/docker-tools/bin/docker"
        starts, stops, failures, index = [], [], [], 0
        timed(engine, "start")
        timed(docker, "load", "-i", image)
        timed(engine, "stop")
        for index in range(1, rounds + 1):
            starts.append(timed(engine, "start"))
            timed(docker, "run", "--rm", "-v", f"{folder}:/shared", "alpine:3.23", "sh", "-c", f"echo {index} >/shared/round")
            if (Path(folder) / "round").read_text().strip() != str(index):
                failures.append(f"round {index}: the Mac did not get the file")
            stops.append(timed(engine, "stop"))
            if subprocess.run(["pgrep", "-f", f"supalight-vm {home} "], capture_output=True).returncode == 0:
                failures.append(f"round {index}: the worker outlived stop")
        for label, times in (("start", starts), ("stop", stops)):
            print(f"{label}: median {statistics.median(times):.0f} ms, slowest {', '.join(f'{value:.0f}' for value in sorted(times)[-4:])}")
        print(f"{rounds} cycles, {len(failures)} failures", *failures, sep="\n")


main()
