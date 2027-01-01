import argparse
import hashlib
import json
import os
import shutil
import signal
import socket as sockets
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASE = ROOT / ".build/benchmarks"
PROFILES = ROOT / "benchmark.local.json"
CLIENT = "docker-cli@29.10.0"
LOCAL = {
    "env": {"SUPALIGHT_HOME": "{vm}/data", "SUPALIGHT_CPUS": "{cpus}", "SUPALIGHT_MEMORY_MIB": "{mib}",
            "SUPALIGHT_IDLE_SECONDS": "0"},
    "start": ["{root}/.build/supalight", "start"],
    "stop": ["{root}/.build/supalight", "stop"],
    "socket": "{vm}/data/docker.sock",
}
BOOTS = 5


def environment(home, tmp):
    return {
        "HOME": str(home), "USER": os.environ["USER"], "LOGNAME": os.environ["USER"],
        **{k: v for k, v in os.environ.items() if k == "SUPALIGHT_VMM" and v}, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": f"{tmp}/",
        "DOCKER_CONFIG": str(home / ".docker"), "XDG_CONFIG_HOME": str(home / ".config"),
        "XDG_CACHE_HOME": str(BASE / "cache"), "XDG_DATA_HOME": str(home / ".local/share"),
        "XDG_STATE_HOME": str(home / ".local/state"),
    }


def install(spec):
    key = hashlib.sha256(spec.encode()).hexdigest()[:16]
    dest = BASE / "tools" / key
    if (dest / ".spec").is_file() and (dest / ".spec").read_text() == spec:
        return dest
    mise = shutil.which("mise")
    if not mise:
        raise RuntimeError("mise is required")
    print(f"Downloading {spec}", flush=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as stage:
        env = environment(Path(stage), Path(stage))
        env.update(MISE_NO_CONFIG="1", MISE_DATA_DIR=str(BASE / "data"),
                   MISE_CACHE_DIR=str(BASE / "cache"), MISE_STATE_DIR=str(BASE / "state"))
        tool = Path(stage) / "tool"
        subprocess.run([mise, "install-into", spec, tool], cwd=stage, env=env, check=True, timeout=900)
        (tool / ".spec").write_text(spec)
        tool.rename(dest)
    return dest


def answers(socket):
    try:
        with sockets.socket(sockets.AF_UNIX) as client:
            client.settimeout(20)
            client.connect(str(socket))
            client.sendall(b"GET /_ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            return client.recv(64).startswith(b"HTTP/1.1 200")
    except OSError:
        return False


def wait_ready(socket, process):
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        if process and process.poll() is not None:
            raise RuntimeError(f"Daemon exited with status {process.returncode}")
        if answers(socket):
            return
        time.sleep(0.005)
    raise RuntimeError(f"Timed out waiting for {socket}")


@contextmanager
def engine(profile, env, values, log):
    if "attach" in profile:
        socket = Path(profile["attach"]).expanduser()
        if not socket.is_socket():
            raise RuntimeError(f"Existing engine socket unavailable: {socket}")
        yield socket
        return

    def command(key):
        return [word.format(**values) for word in profile[key]]

    def run(key):
        subprocess.run(command(key), check=True, timeout=600, env=env, stdout=log, stderr=subprocess.STDOUT)

    env.update({k: v.format(**values) for k, v in profile.get("env", {}).items()})
    socket = Path(profile.get("socket", "{vm}/docker.sock").format(**values))
    if "configure" in profile:
        run("configure")
    daemon = None
    began = time.perf_counter()
    if "daemon" in profile:
        daemon = subprocess.Popen(command("daemon"), env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    elif not profile.get("start") or not profile.get("stop"):
        raise ValueError("An engine needs a daemon, start and stop commands, or an existing socket")
    try:
        if not daemon:
            run("start")
        wait_ready(socket, daemon)
        log.write(f"Ready after {(time.perf_counter() - began) * 1000:.0f} ms\n")
        yield socket
    finally:
        if daemon:
            daemon.terminate()
            daemon.wait(timeout=60)
        else:
            run("stop")


def measure(name, profile, bins, args, folder):
    with tempfile.TemporaryDirectory(dir=BASE, prefix="home-") as directory, \
            tempfile.TemporaryDirectory(dir="/tmp", prefix="docker-bench-") as runtime:
        home, vm = Path(directory), Path(runtime)
        env = environment(home, vm)
        env["PATH"] = os.pathsep.join([*map(str, bins), env["PATH"]])
        for directory in (home / ".docker", home / ".config", vm / "data"):
            directory.mkdir(mode=0o700)
        values = dict(root=ROOT, home=home, vm=vm, cpus=args.cpus, gib=args.memory, mib=args.memory * 1024)
        output = folder / f"{name}.json"
        status = 0
        with (folder / f"{name}.log").open("w", buffering=1) as log:
            with engine(profile, env, values, log) as socket:
                if "speed" in args.suites:
                    status |= subprocess.run([sys.executable, ROOT / "scripts/benchmark.py", f"{name}=unix://{socket}",
                                              "--runs", str(args.runs), "--warmups", str(args.warmups),
                                              "--output", output], env=env, stdout=log).returncode
                if "memory" in args.suites:
                    marks = profile.get("processes", [str(home.resolve()), str(vm.resolve())])
                    status |= subprocess.run([sys.executable, ROOT / "scripts/benchmark_memory.py", socket, *marks,
                                              "--output", folder / f"{name}.memory"], env=env, stdout=log).returncode
            if "boot" in args.suites and "attach" not in profile:
                for _ in range(BOOTS):
                    with engine(profile, env, values, log):
                        pass
    return status


def main():
    profiles = {"supalight": LOCAL}
    if PROFILES.exists():
        profiles.update(json.loads(PROFILES.read_text()))
    parser = argparse.ArgumentParser(description="Run Docker benchmarks one engine at a time.")
    parser.add_argument("engines", nargs="*", help=f"Default: {', '.join(profiles)}")
    parser.add_argument("--prepare", action="store_true", help="Download tools without starting engines")
    parser.add_argument("--suites", nargs="+", choices=["speed", "memory", "boot"], default=["speed"])
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--warmups", type=int, default=1)
    parser.add_argument("--cpus", type=int, default=8)
    parser.add_argument("--memory", type=int, default=8, help="GiB per managed VM")
    args = parser.parse_args()
    if min(args.runs, args.cpus, args.memory) < 1 or args.warmups < 0:
        parser.error("Use positive counts and nonnegative warmups")
    names = args.engines or list(profiles)
    for name in names:
        if name not in profiles or not name.replace("-", "").replace("_", "").isalnum():
            parser.error(f"Invalid engine: {name}")
    (BASE / "tools").mkdir(parents=True, exist_ok=True)
    client = install(CLIENT) / "docker"
    paths = {}
    for name in names:
        paths[name] = [client, *(install(spec) / subdir for spec, subdir in profiles[name].get("tools", {}).items())]
    if args.prepare:
        print(f"Tools ready in {BASE / 'tools'}")
        return 0
    folder = BASE / datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    folder.mkdir()
    print(f"Reports and logs: {folder}", flush=True)
    failed = False
    for name in names:
        print(f"Benchmarking {name}", flush=True)
        try:
            if profiles[name] is LOCAL and not (ROOT / ".build/supalight").is_file():
                raise RuntimeError("Run make to build the local engine first")
            if measure(name, profiles[name], paths[name], args, folder):
                failed = True
        except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
            print(f"{name}: {error}", file=sys.stderr)
            failed = True
    reports = [folder / f"{name}.json" for name in names if (folder / f"{name}.json").exists()]
    if reports:
        subprocess.run([sys.executable, ROOT / "scripts/benchmark.py", "--compare", *reports], check=True)
    return int(failed)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("Benchmark interrupted. Completed reports are in the run directory.", file=sys.stderr)
        sys.exit(130)
