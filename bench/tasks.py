import argparse
import contextlib
import csv
import os
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

from cycles import ALPINE, NODE, Engine, order


def task(path, image, network, command):
    payload = b"\0".join(x.encode() for x in (image, network, *command)) + b"\0"
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(30)
        client.connect(str(path))
        client.sendall(struct.pack("!I", len(payload)) + payload)
        with client.makefile("rb") as stream:
            output = bytearray()
            while True:
                header = stream.read(4)
                if len(header) != 4:
                    raise RuntimeError("missing task exit code")
                size = int.from_bytes(header[1:], "big")
                if header[0] == 3:
                    if stream.read(1) or output:
                        raise RuntimeError(f"unexpected output: {output[:512]!r}")
                    return size
                if header[0] not in (1, 2) or size > 65536:
                    raise RuntimeError("invalid task frame")
                output.extend(stream.read(size))


def lifecycle(engine, image, network, command):
    identifier = engine.create("arm64", image, command, network, direct=True)
    try:
        engine.api("POST", identifier + "/start")
        status = engine.api("POST", identifier + "/wait?condition=not-running")
        if status.get("Error"):
            raise RuntimeError(status)
        return status["StatusCode"]
    finally:
        engine.remove(identifier)


def image_id(engine, image):
    return subprocess.check_output(
        ["docker", "--host", "unix://" + engine.path, "image", "inspect", "--format", "{{.Id}}", image],
        text=True,
    ).strip()


def cli_run(cli, engine, image, network, command):
    env = os.environ.copy()
    env.pop("DOCKER_CONTEXT", None)
    if cli:
        env["SUPALIGHT_HOME"] = str(Path(engine.path).parent)
        argv = [cli, "run", "--network=" + network, image, *command]
    else:
        argv = ["docker", "--host", "unix://" + engine.path, "run", "--rm", "--pull=never",
                "--platform=linux/arm64", "--network=" + network, "--entrypoint", command[0], image, *command[1:]]
    result = subprocess.run(argv, env=env, capture_output=True, timeout=30)
    if result.stdout or result.stderr:
        raise RuntimeError(f"unexpected CLI output: {result.stdout[:256]!r} {result.stderr[:256]!r}")
    return result.returncode


def main():
    parser = argparse.ArgumentParser(description="Compare one-shot tasks and complete Docker API cycles.")
    parser.add_argument("instance", help="Supalight Docker socket, unix:///absolute/path/docker.sock")
    parser.add_argument("other", nargs="*", metavar="NAME=unix:///path/to/docker.sock")
    parser.add_argument("--rounds", type=int, default=60)
    parser.add_argument("--node", action="store_true")
    parser.add_argument("--cli", metavar="SUPALIGHT_BIN", help="time complete command lines using image tags")
    args = parser.parse_args()
    engine = Engine("Docker=" + args.instance)
    engines = [engine] + [Engine(value) for value in args.other]
    labels = ["Task"] + [e.label for e in engines]
    if args.rounds < 1 or len(labels) != len(set(labels)):
        parser.error("use positive rounds and distinct labels")
    runner = Path(engine.path).with_name("run.sock")
    rows = csv.writer(sys.stdout, lineterminator="\n")
    rows.writerow(["engine", "workload", "network", "round", "position", "total_ms", "exit"])
    with contextlib.ExitStack() as stack:
        shared = {}
        ids = {}
        for e in engines:
            stack.callback(e.close)
            shared[e] = stack.enter_context(e.sidecar())
            ids[e] = {image: image_id(e, image) for image in ([ALPINE, NODE] if args.node else [ALPINE])}
        for trial in range(args.rounds + 1):
            proof = ["sh", "-ec", 'test ! -e /proof; echo "$1" >/proof; test "$(cat /proof)" = "$1"; exit 37',
                     "proof", str(trial)]
            workloads = [("true", ALPINE, ["/bin/true"], 0), ("write-read", ALPINE, proof, 37)]
            if args.node:
                workloads.append(("node", NODE, ["node", "-e", 'if (process.arch !== "arm64") process.exit(2)'], 0))
            for name, image, command, expected in workloads:
                for mode in ("bridge", "shared"):
                    for position, label in enumerate(order(labels, trial), 1):
                        e = engine if label == "Task" else next(e for e in engines if e.label == label)
                        network = shared[e] if mode == "shared" else "bridge"
                        identifier = ids[e][image]
                        start = time.perf_counter_ns()
                        if args.cli:
                            result = cli_run(args.cli if label == "Task" else None, e, image, network, command)
                        elif label == "Task":
                            result = task(runner, identifier, network, command)
                        else:
                            result = lifecycle(e, identifier, network, command)
                        elapsed = (time.perf_counter_ns() - start) / 1e6
                        if result != expected:
                            raise RuntimeError(f"{label} {name} exited with {result}, expected {expected}")
                        rows.writerow([label, name, mode, trial, position, round(elapsed, 3), result])
                    sys.stdout.flush()


if __name__ == "__main__":
    main()
