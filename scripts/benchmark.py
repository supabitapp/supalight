import argparse
import hashlib
import http.client
import json
import os
import platform
import re
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

IMAGE = "mirror.gcr.io/library/python@sha256:5c14b291bd9593973ed0710ca3b1f596fdcf3f9a1aacaf3a0a242009ef03fc83"
WORKLOAD = Path(__file__).with_name("benchmark_workload.py").read_text()
SCHEMA = 1
WORKLOAD_ID = hashlib.sha256(WORKLOAD.encode()).hexdigest()
PAYLOAD = b"x" * (8 * 1024 * 1024)


class Docker:
    def __init__(self, target):
        self.command = ["docker"]
        self.env = os.environ.copy()
        if target:
            self.env.pop("DOCKER_CONTEXT", None)
            self.env.pop("DOCKER_HOST", None)
            self.command += ["--host" if target.startswith("unix://") else "--context", target]

    def __call__(self, *args, timeout=60):
        try:
            result = subprocess.run([*self.command, *args], text=True, capture_output=True, timeout=timeout, env=self.env)
        except subprocess.TimeoutExpired as error:
            raise RuntimeError(f"docker {args[0]} timed out after {timeout}s") from error
        if result.returncode:
            raise RuntimeError(result.stderr.strip() or f"docker {args[0]} exited {result.returncode}")
        return result.stdout.strip()


def elapsed_ms(start):
    return (time.perf_counter_ns() - start) / 1_000_000


def request(port, path, expected):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        start = time.perf_counter_ns()
        connection.request("GET", path)
        response = connection.getresponse()
        data = response.read()
        duration = elapsed_ms(start)
        if response.status != 200 or data != expected:
            raise RuntimeError(f"Unexpected response from published port {port}")
        return duration
    finally:
        connection.close()


def wait_ready(docker, name, port, directory):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        try:
            request(port, "/", name.encode())
            if (directory / "ready").read_text() == name:
                return
        except (OSError, http.client.HTTPException):
            pass
        time.sleep(0.1)
    raise RuntimeError(f"Server or bind mount unavailable. {docker('logs', '--tail', '5', name)}")


def memory_mib(usage):
    value = usage.partition("/")[0].strip()
    match = re.fullmatch(r"([0-9.]+)\s*(B|KiB|MiB|GiB|TiB)", value)
    if not match:
        raise ValueError(f"Unknown docker stats memory format: {usage}")
    amount = float(match[1])
    if amount <= 0:
        raise ValueError(f"No memory usage reported: {usage}")
    return amount * 1024 ** (("B", "KiB", "MiB", "GiB", "TiB").index(match[2]) - 2)


def sample(docker, name, port):
    start = time.perf_counter_ns()
    try:
        docker("run", "--rm", "--name", name + "-run", IMAGE, "true")
    except (RuntimeError, KeyboardInterrupt):
        docker("rm", "-fv", name + "-run")
        raise
    row = {"run_ms": elapsed_ms(start)}
    start = time.perf_counter_ns()
    docker("exec", name, "true")
    row["exec_ms"] = elapsed_ms(start)
    row["http_ms"] = statistics.mean(request(port, "/", name.encode()) for _ in range(10))
    transfer_ms = sum(request(port, "/large", PAYLOAD) for _ in range(4))
    row["http_mib_s"] = 4 * len(PAYLOAD) / (1024 * 1024) / (transfer_ms / 1000)
    workload = json.loads(docker("exec", name, "python", "-c", WORKLOAD, "measure"))
    if workload.pop("digest", None) != "a6d72ac7690f53be6ae46ba88506bd97302a093f7108472bd9efc3cefda06484":
        raise RuntimeError("Incorrect SHA-256 digest")
    row.update(workload)
    return row


def memory(docker, name):
    stats = docker("stats", "--no-stream", "--format", "{{.MemUsage}}", name, timeout=15)
    info = docker("exec", name, "cat", "/proc/meminfo")
    fields = dict(re.findall(r"^(MemTotal|MemAvailable):\s+(\d+) kB", info, re.MULTILINE))
    if len(fields) != 2:
        raise RuntimeError("Linux memory totals unavailable")
    return {
        "container_mib": memory_mib(stats),
        "guest_used_mib": (int(fields["MemTotal"]) - int(fields["MemAvailable"])) / 1024,
    }


def benchmark(target, result, args):
    docker = Docker(target)
    info = json.loads(docker("info", "--format", "{{json .}}", timeout=20))
    keys = ("ServerVersion", "KernelVersion", "Architecture", "NCPU", "MemTotal", "ContainersRunning")
    result["engine"] = {key: info.get(key) for key in keys}
    if info.get("Architecture") not in ("aarch64", "arm64"):
        raise RuntimeError("The benchmark image requires a native ARM64 Linux engine")
    try:
        docker("image", "inspect", IMAGE)
    except RuntimeError:
        docker("pull", IMAGE, timeout=300)

    name = "bench-" + uuid.uuid4().hex
    with tempfile.TemporaryDirectory(prefix="docker-bench-", dir=Path.home()) as folder:
        directory = Path(folder)
        (directory / "token").write_text(name)
        try:
            docker("run", "-d", "--name", name, "-p", "127.0.0.1::8080",
                   "--mount", f"type=bind,src={directory},dst=/bind",
                   "--mount", "type=volume,dst=/volume", IMAGE, "python", "-c", WORKLOAD, "serve", name)
            address = docker("port", name, "8080/tcp")
            if not address.startswith("127.0.0.1:"):
                raise RuntimeError(f"Expected a loopback port, got {address!r}")
            port = int(address.removeprefix("127.0.0.1:"))
            wait_ready(docker, name, port, directory)
            for _ in range(args.warmups):
                sample(docker, name, port)
            for index in range(args.runs):
                print(f"{result['target']}  {index + 1}/{args.runs}", file=sys.stderr, flush=True)
                row = sample(docker, name, port)
                if "memory_error" not in result:
                    try:
                        row.update(memory(docker, name))
                    except (RuntimeError, ValueError) as error:
                        result["memory_error"] = str(error)
                        print(f"Memory unavailable: {error}", file=sys.stderr)
                result["samples"].append(row)
        finally:
            docker("rm", "-fv", name)


def report(results):
    columns = []
    metrics = dict.fromkeys(key for result in results for row in result["samples"] for key in row)
    for index, result in enumerate(results, 1):
        engine = result.get("engine", {})
        samples = result["samples"]
        print(f"[{index}] {result['target']}  n={len(samples)}", end="")
        if engine:
            ram = f"{engine['MemTotal'] / 2**30:.1f} GiB" if engine["MemTotal"] else "unknown RAM"
            print(f"  {engine['NCPU']} CPUs  {ram}"
                  f"  server {engine['ServerVersion']}  {engine['ContainersRunning']} other containers", end="")
        print()
        for kind in ("error", "memory_error"):
            if kind in result:
                print(f"    {kind}: {result[kind]}")
        columns.append(f"[{index}]")
    if not metrics:
        return
    print(f"\n{'median [min, max]':<18}" + "".join(f"{name:>30}" for name in columns))
    for key in metrics:
        cells = []
        for result in results:
            samples = result["samples"]
            values = [row[key] for row in samples if key in row]
            cell = "—"
            if values and len(values) == len(samples) and "error" not in result:
                cell = f"{statistics.median(values):.2f} [{min(values):.2f}, {max(values):.2f}]"
            cells.append(f"{cell:>30}")
        print(f"{key:<18}" + "".join(cells))


def main():
    parser = argparse.ArgumentParser(description="Benchmark local Docker engines without switching contexts.")
    parser.add_argument("targets", nargs="*", help="Docker contexts or unix:// sockets, optionally prefixed with label=")
    parser.add_argument("--runs", type=int, default=5, help="measured samples per engine (default 5)")
    parser.add_argument("--warmups", type=int, default=1, help="untimed rounds per engine (default 1)")
    parser.add_argument("--output", type=Path, help="JSON file (default .build/benchmarks/<timestamp>.json)")
    parser.add_argument("--compare", nargs="+", type=Path, help="show saved reports without starting containers")
    args = parser.parse_args()
    if args.compare:
        if args.targets or args.output:
            parser.error("--compare takes only saved report paths")
        results = []
        for path in args.compare:
            try:
                data = json.loads(path.read_text())
            except (OSError, ValueError) as error:
                parser.error(f"{path}: {error}")
            if (data.get("schema"), data.get("image"), data.get("workload")) != (SCHEMA, IMAGE, WORKLOAD_ID):
                parser.error(f"Incompatible benchmark: {path}")
            for result in data["results"]:
                results.append({**result, "target": f"{result['target']} ({path.name})"})
        report(results)
        return 0
    if args.runs < 1 or args.warmups < 0:
        parser.error("--runs must be positive and --warmups must be nonnegative")
    now = datetime.now(timezone.utc)
    output = args.output or Path(".build/benchmarks") / now.strftime("%Y%m%dT%H%M%S%fZ.json")
    output.parent.mkdir(parents=True, exist_ok=True)
    data = {
        "schema": SCHEMA, "image": IMAGE, "workload": WORKLOAD_ID, "timestamp": now.isoformat(),
        "host": platform.platform(), "client": Docker(None)("--version"),
        "warmups": args.warmups, "runs": args.runs, "results": [],
    }
    for spec in args.targets or [""]:
        label, _, target = spec.partition("=") if "=" in spec and not spec.startswith("unix://") else ("", "", spec)
        if spec and not target:
            parser.error("Expected a context or unix:// socket after '='")
        result = {"target": label or target or os.getenv("DOCKER_CONTEXT") or os.getenv("DOCKER_HOST")
                  or Docker(None)("context", "show"), "samples": []}
        data["results"].append(result)
        try:
            benchmark(target, result, args)
        except (OSError, RuntimeError, ValueError, http.client.HTTPException) as error:
            result["error"] = str(error)
            print(f"{result['target']}: {error}", file=sys.stderr)
        output.write_text(json.dumps(data, indent=2) + "\n")
    report(data["results"])
    print(f"\nSaved {output}")
    return int(any("error" in row or "memory_error" in row for row in data["results"]))


if __name__ == "__main__":
    sys.exit(main())
