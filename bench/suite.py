#!/usr/bin/env python3
# Derived from kiri-bench 1.1.0, https://github.com/libracoder/kiri-bench, revision a4e471c.
# Licensed under the Apache License, Version 2.0. See bench/suite.LICENSE.
# Modified for Supalight: engines are named Unix sockets, bind mounts can map a Mac directory
# to an engine path and are checked on the Mac, and the engine's CPU and memory are recorded.

import argparse
import concurrent.futures
import datetime
import http.client
import json
import math
import os
import platform
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

VERSION = "1.1.0"
SCHEMA_VERSION = 1
SUITES = ["lifecycle", "api", "storage", "network", "resources"]
IMAGE = "alpine"
IPERF_IMAGE = "networkstatic/iperf3"
HTTP_IMAGE = "nginx:alpine"
REMOVALS = {"container": ["rm", "-f"], "volume": ["volume", "rm"], "image": ["rmi", "-f"]}
WORKLOAD = ["runs", "io_runs", "parallel", "transfer_mb", "storage_mb", "net_seconds", "http_requests", "density"]
QUICK = {"warmup": 1, "runs": 3, "io_runs": 2, "transfer_mb": 16, "storage_mb": 32, "net_seconds": 2,
         "http_requests": 10, "density": 3}


def stats(values):
    values = sorted(values)
    if not values:
        return {}
    result = {"count": len(values), "median": statistics.median(values), "mean": statistics.mean(values),
              "min": values[0], "max": values[-1]}
    if len(values) > 1:
        result["p95"] = values[math.ceil(len(values) * 0.95) - 1]
        result["stdev"] = statistics.stdev(values)
    return result


def safe_name(value):
    return "".join(c if c.isalnum() or c in "-_" else "-" for c in value)


class Run:
    def __init__(self, args):
        self.args = args
        self.name, _, url = args.engine.partition("=")
        if not url.startswith("unix:///"):
            raise SystemExit("name the engine as NAME=unix:///absolute/path/docker.sock")
        self.socket = url.removeprefix("unix://")
        self.env = {key: value for key, value in os.environ.items() if key not in ("DOCKER_CONTEXT", "BUILDX_BUILDER")}
        self.env["DOCKER_HOST"] = url
        self.out = Path(args.out).resolve()
        self.id = uuid.uuid4().hex[:12]
        self.resources = []
        self.measurements = []
        self.skipped = []
        self.started = datetime.datetime.now(datetime.timezone.utc).isoformat()
        (self.out / "raw").mkdir(parents=True, exist_ok=False)

    def write(self, relative, value):
        (self.out / relative).write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    def own(self, kind, name):
        self.resources.append({"kind": kind, "name": name})
        self.write("manifest.json", {"engine": self.name, "resources": self.resources})
        return name

    def container(self, purpose):
        return self.own("container", f"bench-{self.id}-{safe_name(purpose)}")

    def cleanup(self):
        for item in reversed(self.resources):
            self.docker(*REMOVALS[item["kind"]], item["name"], check=False, timeout=30)
        self.resources.clear()
        self.write("manifest.json", {"engine": self.name, "resources": []})

    def docker(self, *args, check=True, timeout=120, input_data=None, discard=False):
        command = ["docker", *map(str, args)]
        try:
            result = subprocess.run(command, input=input_data, env=self.env, timeout=timeout,
                                    stdout=subprocess.DEVNULL if discard else subprocess.PIPE, stderr=subprocess.PIPE)
        except subprocess.TimeoutExpired as error:
            raise RuntimeError(f"timed out after {timeout}s: {' '.join(command)}") from error
        if check and result.returncode:
            raise RuntimeError(f"{' '.join(command)} exited {result.returncode}: {result.stderr.decode('utf-8', 'replace').strip()[:1000]}")
        return result

    def text(self, *args, **options):
        return self.docker(*args, **options).stdout.decode("utf-8", "replace").strip()

    def pull(self, image):
        self.docker("pull", "-q", image, timeout=300)

    def measure(self, name, function, runs, unit=None, amount=None):
        for _ in range(self.args.warmup):
            try:
                function(-1)
            except Exception:
                pass
        samples = []
        for index in range(runs):
            started = time.perf_counter()
            try:
                value = function(index)
                seconds = time.perf_counter() - started
                if amount is not None:
                    value = amount / seconds
                samples.append({"run": index + 1, "seconds": seconds, "success": True,
                                "value": value if isinstance(value, (int, float)) else None})
            except Exception as error:
                samples.append({"run": index + 1, "seconds": time.perf_counter() - started, "success": False,
                                "error": str(error)[:1000]})
        good = [sample for sample in samples if sample["success"]]
        failures = len(samples) - len(good)
        measurement = {"name": name, "status": "pass" if not failures else "partial" if good else "fail",
                       "runs": len(samples), "failures": failures,
                       "seconds": stats([sample["seconds"] for sample in good]), "samples": samples}
        if unit:
            measurement["value_unit"] = unit
            measurement["value"] = stats([sample["value"] for sample in good if sample["value"] is not None])
        self.measurements.append(measurement)
        self.write(f"raw/{safe_name(name)}.json", measurement)
        print(f"  {name}: {measurement['status']}", flush=True)

    def skip(self, name, reason):
        print(f"  {name}: skipped ({reason})", flush=True)
        self.skipped.append({"name": name, "reason": reason})

    def summary(self):
        info = json.loads(self.text("info", "--format", "{{json .}}", timeout=30))
        return {
            "schema_version": SCHEMA_VERSION, "suite_version": VERSION, "run_id": self.id, "engine": self.name,
            "started": self.started, "finished": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "environment": {
                "system": platform.system(), "release": platform.release(), "machine": platform.machine(),
                "cpu_count": os.cpu_count(), "load_average": os.getloadavg(), "label": self.args.label,
                "iperf3": bool(shutil.which("iperf3")), "engine_version": info.get("ServerVersion"),
                "engine_kernel": info.get("KernelVersion"), "engine_cpus": info.get("NCPU"),
                "engine_memory_bytes": info.get("MemTotal"), "engine_runtime": info.get("DefaultRuntime"),
            },
            "options": {key: value for key, value in vars(self.args).items() if key not in ("func", "engine", "out")},
            "measurements": self.measurements, "skipped": self.skipped,
        }


class UnixConnection(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=60)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def api(path, method, target, body=None):
    connection = UnixConnection(path)
    try:
        connection.request(method, "/v1.41" + target, body=None if body is None else json.dumps(body),
                           headers={} if body is None else {"Content-Type": "application/json"})
        response = connection.getresponse()
        data = response.read()
        if response.status >= 400:
            raise RuntimeError(f"API {method} {target}: HTTP {response.status}: {data[:500]!r}")
        return json.loads(data) if data else {}
    finally:
        connection.close()


def lifecycle(run):
    args = run.args
    run.pull(IMAGE)
    holder = run.container("exec")
    run.docker("run", "-d", "--name", holder, IMAGE, "sleep", "3600")
    run.measure("cli.run", lambda _: run.docker("run", "--rm", IMAGE, "true", discard=True), args.runs)
    run.measure("cli.exec", lambda _: run.docker("exec", holder, "true", discard=True), args.runs)
    size = args.transfer_mb * 1024 * 1024
    run.measure("cli.stdout",
                lambda _: run.docker("run", "--rm", IMAGE, "head", "-c", size, "/dev/zero", discard=True, timeout=300),
                args.io_runs, "MB/s", args.transfer_mb)

    def stdin(_):
        seen = int(run.text("run", "--rm", "-i", IMAGE, "wc", "-c", input_data=b"\0" * size, timeout=300))
        if seen != size:
            raise RuntimeError(f"container received {seen} of {size} bytes")

    run.measure("cli.stdin", stdin, args.io_runs, "MB/s", args.transfer_mb)
    if run.docker("buildx", "version", check=False, timeout=20).returncode:
        run.skip("cli.build", "buildx is not installed")
    else:
        with tempfile.TemporaryDirectory(prefix="bench-build-") as context:
            Path(context, "Dockerfile").write_text(
                "FROM alpine\nRUN echo one > /one\nRUN echo two > /two\nRUN echo three > /three\n", encoding="utf-8")
            image = run.own("image", f"bench-{run.id}:latest")
            run.measure("cli.build",
                        lambda _: run.docker("buildx", "build", "--load", "--no-cache", "-q", "-t", image, context, timeout=300),
                        args.io_runs)
    run.measure("cli.pull.warm", lambda _: run.pull(IMAGE), args.io_runs)

    def parallel(_):
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.parallel) as pool:
            starts = [pool.submit(run.docker, "run", "--rm", IMAGE, "true", discard=True) for _ in range(args.parallel)]
            for start in starts:
                start.result()

    run.measure("cli.parallel", parallel, args.io_runs, "containers/s", args.parallel)


def direct(run):
    run.pull(IMAGE)
    holder = run.container("api-exec")
    run.docker("run", "-d", "--name", holder, IMAGE, "sleep", "3600")

    def cycle(index):
        name = run.container(f"api-life-{index}")
        identifier = api(run.socket, "POST", f"/containers/create?name={name}",
                         {"Image": IMAGE, "Cmd": ["true"], "HostConfig": {"NetworkMode": "none"}})["Id"]
        api(run.socket, "POST", f"/containers/{identifier}/start")
        api(run.socket, "POST", f"/containers/{identifier}/wait")
        api(run.socket, "DELETE", f"/containers/{identifier}?force=true")

    run.measure("api.lifecycle", cycle, run.args.runs)

    def execute(_):
        created = api(run.socket, "POST", f"/containers/{holder}/exec",
                      {"AttachStdout": True, "AttachStderr": True, "Cmd": ["true"]})
        api(run.socket, "POST", f"/exec/{created['Id']}/start", {"Detach": False, "Tty": False})

    run.measure("api.exec", execute, run.args.runs)


def storage(run):
    size = run.args.storage_mb
    run.pull(IMAGE)

    def write(mount):
        run.docker("run", "--rm", "-v", f"{mount}:/d", IMAGE, "dd", "if=/dev/zero", "of=/d/f", "bs=1M", f"count={size}",
                   "conv=fsync", timeout=300)

    def read(mount):
        run.docker("run", "--rm", "-v", f"{mount}:/d", IMAGE, "dd", "if=/d/f", "of=/dev/null", "bs=1M", timeout=300)

    mac, _, engine = (run.args.bind or "").partition("=")
    with tempfile.TemporaryDirectory(prefix="bench-bind-", dir=mac or None) as directory:
        os.chmod(directory, 0o777)
        mount = f"{engine}/{Path(directory).name}" if engine else directory

        def shared(_):
            written = Path(directory, "f")
            before = written.stat().st_mtime_ns if written.exists() else None
            write(mount)
            if not written.exists() or written.stat().st_size != size << 20 or written.stat().st_mtime_ns == before:
                raise RuntimeError(f"the Mac does not see a new {size} MiB file at {written}")

        run.measure("storage.bind.write", shared, run.args.io_runs, "MB/s", size)
        run.measure("storage.bind.read", lambda _: read(mount), run.args.io_runs, "MB/s", size)
    volume = run.own("volume", f"bench-{run.id}-volume")
    run.docker("volume", "create", volume)
    run.measure("storage.volume.write", lambda _: write(volume), run.args.io_runs, "MB/s", size)
    run.measure("storage.volume.read", lambda _: read(volume), run.args.io_runs, "MB/s", size)


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def fetch(port, timeout):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        connection.request("GET", "/")
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()


def network(run):
    args = run.args
    if not shutil.which("iperf3"):
        run.skip("network.iperf", "iperf3 is not installed on the Mac")
    else:
        run.pull(IPERF_IMAGE)
        port = free_port()
        run.docker("run", "-d", "--rm", "--name", run.container("iperf"), "-p", f"127.0.0.1:{port}:5201", IPERF_IMAGE, "-s")
        time.sleep(2)

        def throughput(streams):
            def once(_):
                result = subprocess.run(
                    ["iperf3", "-c", "127.0.0.1", "-p", str(port), "-t", str(args.net_seconds), "-J",
                     *(["-P", str(streams)] if streams > 1 else [])],
                    capture_output=True, timeout=args.net_seconds + 30)
                if result.returncode:
                    raise RuntimeError(result.stderr.decode("utf-8", "replace")[:1000] or result.stdout.decode("utf-8", "replace")[:1000])
                return json.loads(result.stdout)["end"]["sum_received"]["bits_per_second"] / 1e9
            return once

        run.measure("network.iperf.single", throughput(1), args.io_runs, "Gbit/s")
        run.measure("network.iperf.parallel", throughput(args.parallel), args.io_runs, "Gbit/s")
    run.pull(HTTP_IMAGE)
    port = free_port()
    run.docker("run", "-d", "--rm", "--name", run.container("http"), "-p", f"127.0.0.1:{port}:80", HTTP_IMAGE)
    deadline = time.monotonic() + 15
    while True:
        try:
            fetch(port, 1)
            break
        except Exception:
            if time.monotonic() > deadline:
                raise RuntimeError(f"HTTP server on port {port} did not become ready")
            time.sleep(0.1)

    def requests(_):
        for _ in range(args.http_requests):
            status = fetch(port, 10)
            if status != 200:
                raise RuntimeError(f"HTTP {status}")

    run.measure("network.http.connections", requests, args.io_runs, "requests/s", args.http_requests)


def resources(run):
    run.pull(IMAGE)

    def density(index):
        names = [run.container(f"density-{index}-{number}") for number in range(run.args.density)]
        for name in names:
            run.docker("run", "-d", "--name", name, IMAGE, "sleep", "3600")
        sample = run.text("stats", "--no-stream", "--format", "{{json .}}", *names, timeout=60)
        run.write(f"raw/density-stats-{index + 1}.json", [json.loads(line) for line in sample.splitlines() if line.strip()])
        run.docker("rm", "-f", *names, timeout=60)

    run.measure("resources.density", density, run.args.io_runs, "containers/s", run.args.density)


RUNNERS = {"lifecycle": lifecycle, "api": direct, "storage": storage, "network": network, "resources": resources}


def cell(measurement):
    value = measurement.get("value")
    if value:
        return value["median"], f"{value['median']:.1f} {measurement['value_unit']}"
    seconds = measurement["seconds"]
    return (seconds["median"], f"{seconds['median'] * 1000:.1f} ms") if seconds else (None, "failed")


def report(summary):
    environment = summary["environment"]
    lines = [
        f"# {summary['engine']}", "",
        f"- Engine: Docker {environment['engine_version']}, kernel {environment['engine_kernel']}, "
        f"{environment['engine_cpus']} CPUs, {environment['engine_memory_bytes'] / 2 ** 30:.1f} GiB, {environment['engine_runtime']}",
        f"- Mac: {environment['system']} {environment['release']} ({environment['machine']}), {environment['cpu_count']} cores, "
        f"load average {environment['load_average'][0]:.1f} at the end",
        f"- Started: {summary['started']}", f"- Label: {environment['label']}", "",
        "| Test | Status | Runs | Median | p95 seconds |", "|---|---|---:|---:|---:|",
    ]
    for item in summary["measurements"]:
        seconds = item["seconds"]
        lines.append(f"| {item['name']} | {item['status']} | {item['runs']} | {cell(item)[1]} | "
                     f"{seconds.get('p95', seconds.get('median', 0)):.4f} |")
    if summary["skipped"]:
        lines += ["", "Skipped:", "", *(f"- {item['name']}: {item['reason']}" for item in summary["skipped"])]
    return "\n".join(lines) + "\n"


def measure(args):
    run = Run(args)
    try:
        for suite in args.suite:
            print(f"[{suite}]", flush=True)
            RUNNERS[suite](run)
    finally:
        if not args.keep:
            run.cleanup()
        summary = run.summary()
        run.write("summary.json", summary)
        (run.out / "report.md").write_text(report(summary), encoding="utf-8")
    print(f"Results: {run.out}")
    return 1 if any(item["failures"] for item in run.measurements) else 0


def compare(args):
    summaries = [json.loads(Path(path).read_text(encoding="utf-8")) for path in args.summaries]
    names = [summary["engine"] for summary in summaries]
    tables = [{item["name"]: item for item in summary["measurements"]} for summary in summaries]
    lines = [f"| Test | {' | '.join(names)} | {names[0]} / {names[-1]} |", "|---|" + "---:|" * (len(names) + 1)]
    for name in tables[0]:
        cells = [cell(table[name]) if name in table else (None, "missing") for table in tables]
        first, last = cells[0][0], cells[-1][0]
        ratio = f"{first / last:.2f}x" if first and last else ""
        lines.append(f"| {name} | {' | '.join(text for _, text in cells)} | {ratio} |")
    output = "\n".join(lines) + "\n"
    if args.out:
        Path(args.out).write_text(output, encoding="utf-8")
    print(output, end="")
    return 0


def main():
    parser = argparse.ArgumentParser(description="Measure a Docker engine's lifecycle, API, storage, network and density.")
    commands = parser.add_subparsers(dest="action", required=True)
    run = commands.add_parser("run")
    run.add_argument("engine", metavar="NAME=unix:///path/to/docker.sock")
    run.add_argument("--out", required=True, help="new directory for summary.json, report.md and raw samples")
    run.add_argument("--label", default="unlabeled")
    run.add_argument("--suite", default=",".join(SUITES), help=f"comma-separated: {','.join(SUITES)}")
    run.add_argument("--bind", metavar="MAC_DIR=ENGINE_DIR", help="where the engine sees a shared Mac directory")
    run.add_argument("--quick", action="store_true")
    run.add_argument("--warmup", type=int, default=3)
    run.add_argument("--runs", type=int, default=30)
    run.add_argument("--io-runs", type=int, default=5)
    run.add_argument("--parallel", type=int, default=4)
    run.add_argument("--transfer-mb", type=int, default=200)
    run.add_argument("--storage-mb", type=int, default=1024)
    run.add_argument("--net-seconds", type=int, default=5)
    run.add_argument("--http-requests", type=int, default=200)
    run.add_argument("--density", type=int, default=20)
    run.add_argument("--keep", action="store_true", help="keep test resources for debugging")
    run.set_defaults(func=measure)
    comparison = commands.add_parser("compare")
    comparison.add_argument("summaries", nargs="+", metavar="summary.json")
    comparison.add_argument("--out")
    comparison.set_defaults(func=compare)
    args = parser.parse_args()
    if args.action == "run":
        args.suite = [suite.strip() for suite in args.suite.split(",") if suite.strip()]
        unknown = set(args.suite) - set(SUITES)
        if unknown:
            raise SystemExit(f"unknown suites: {', '.join(sorted(unknown))}")
        if args.quick:
            for name, limit in QUICK.items():
                setattr(args, name, min(getattr(args, name), limit))
        for name in WORKLOAD:
            if getattr(args, name) < 1:
                raise SystemExit(f"--{name.replace('_', '-')} must be at least 1")
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
