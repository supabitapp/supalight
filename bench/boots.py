import argparse
import contextlib
import csv
import http.client
import os
import socket
import subprocess
import sys
import time

from cycles import Engine


def ready(endpoint):
    try:
        with contextlib.closing(Engine(endpoint)) as engine:
            engine.request("GET", "/_ping", headers={"Connection": "close"})
            response = engine.getresponse()
            return response.status == 200 and response.read() == b"OK"
    except (OSError, http.client.HTTPException):
        return False


def check_stopped(path):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(1)
        try:
            client.connect(path)
        except (FileNotFoundError, ConnectionRefusedError):
            return
        raise RuntimeError(f"{path} is active. Choose a stopped test instance.")


def trial(name, cli, path, first_container):
    endpoint = f"{name}=unix://{path}"
    started = time.perf_counter()
    command = subprocess.Popen([cli, "start"], stdout=subprocess.DEVNULL)
    completed = None
    try:
        while True:
            if completed is None and command.poll() is not None:
                if command.returncode:
                    raise subprocess.CalledProcessError(command.returncode, command.args)
                completed = time.perf_counter()
            if ready(endpoint):
                ping = time.perf_counter()
                break
            if time.perf_counter() - started > 60:
                raise TimeoutError(f"{name} did not answer /_ping")
            time.sleep(0.01)
        if completed is None:
            if command.wait(timeout=60):
                raise subprocess.CalledProcessError(command.returncode, command.args)
            completed = time.perf_counter()
        if first_container:
            with contextlib.closing(Engine(endpoint)) as engine:
                engine.cycle("arm64-true", "bridge")
            finished = time.perf_counter()
    finally:
        if command.poll() is None:
            command.terminate()
            command.wait(timeout=10)
        stopping = time.perf_counter()
        subprocess.run([cli, "stop"], check=True, timeout=60, stdout=subprocess.DEVNULL)
        stopped = time.perf_counter()
    values = [ping - started, completed - started, stopped - stopping]
    if first_container:
        values.append(finished - started)
    return [round(value * 1000, 2) for value in values]


def main():
    parser = argparse.ArgumentParser(description="Alternate startup and shutdown on stopped test instances.")
    parser.add_argument("--engine", action="append", nargs=3, required=True,
                        metavar=("NAME", "CLI", "SOCKET"))
    parser.add_argument("--rounds", type=int, default=7)
    parser.add_argument("--first-container", action="store_true",
                        help="also time a complete native bridge cycle after startup")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    engines = [(name, cli, os.path.abspath(path.removeprefix("unix://")))
               for name, cli, path in args.engine]
    for _, _, path in engines:
        check_stopped(path)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    fields = ["engine", "round", "ready_ms", "command_ms", "stop_ms"]
    if args.first_container:
        fields.append("first_cycle_ms")
    writer.writerow(fields)
    for index in range(args.rounds + 1):
        offset = index % len(engines)
        for name, cli, path in engines[offset:] + engines[:offset]:
            writer.writerow([name, index, *trial(name, cli, path, args.first_container)])
            sys.stdout.flush()


if __name__ == "__main__":
    main()
