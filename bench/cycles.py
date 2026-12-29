import argparse
import contextlib
import csv
import http.client
import json
import socket
import sys
import time

ALPINE = "alpine:3.23"
NODE = "node:22.23.3-bookworm-slim"
CASES = {
    "arm64-true": ("arm64", ALPINE, ["/bin/true"]),
    "amd64-true": ("amd64", NODE, ["/bin/true"]),
    "amd64-node": ("amd64", NODE, ["node", "-e", 'process.exit(process.arch==="x64"?0:2)']),
}


class Engine(http.client.HTTPConnection):
    def __init__(self, endpoint):
        super().__init__("localhost", timeout=30)
        self.label, self.path = endpoint.split("=unix://", 1)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)

    def api(self, method, route, body=None):
        self.request(method, "/v1.48/containers/" + route,
                     json.dumps(body) if body else None, {"Content-Type": "application/json"})
        response = self.getresponse()
        payload = response.read()
        if not 200 <= response.status < 300:
            raise RuntimeError(f"{self.label} {route}: HTTP {response.status} {payload!r}")
        return json.loads(payload) if payload else None

    def create(self, arch, image, command, network):
        return self.api("POST", "create?platform=linux%2F" + arch, {
            "Image": image, "Cmd": command, "HostConfig": {"NetworkMode": network},
        })["Id"]

    def remove(self, container):
        self.api("DELETE", container + "?v=true&force=true")

    @contextlib.contextmanager
    def sidecar(self):
        container = self.create("arm64", ALPINE, ["sleep", "3600"], "bridge")
        try:
            self.api("POST", container + "/start")
            yield "container:" + container
        finally:
            self.remove(container)

    def cycle(self, case, network):
        t0 = time.perf_counter_ns()
        container = self.create(*CASES[case], network)
        try:
            t1 = time.perf_counter_ns()
            self.api("POST", container + "/start")
            t2 = time.perf_counter_ns()
            status = self.api("POST", container + "/wait?condition=not-running")
            t3 = time.perf_counter_ns()
            if status.get("StatusCode") != 0 or status.get("Error"):
                raise RuntimeError(f"{self.label} {case}: {status}")
        finally:
            self.remove(container)
        t4 = time.perf_counter_ns()
        return [round(ns / 1e6, 3) for ns in (t1-t0, t2-t1, t3-t2, t4-t3, t4-t0)]


def main():
    parser = argparse.ArgumentParser(description="Time complete container lifecycles with cached images.")
    parser.add_argument("engine", nargs="+", metavar="NAME=unix:///path/to/docker.sock")
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--native-only", action="store_true")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    engines = [Engine(endpoint) for endpoint in args.engine]
    cases = ["arm64-true"] if args.native_only else list(CASES)
    writer = csv.writer(sys.stdout)
    writer.writerow(["engine", "workload", "network", "round", "create_ms", "start_ms",
                     "wait_ms", "remove_ms", "total_ms"])
    with contextlib.ExitStack() as stack:
        shared = {}
        for engine in engines:
            stack.callback(engine.close)
            shared[engine] = stack.enter_context(engine.sidecar())
        for trial in range(args.rounds + 1):
            offset = trial % len(engines)
            for case in cases:
                for mode in ("bridge", "shared"):
                    for engine in engines[offset:] + engines[:offset]:
                        target = shared[engine] if mode == "shared" else "bridge"
                        row = engine.cycle(case, target)
                        writer.writerow([engine.label, case, mode, trial, *row])
                        sys.stdout.flush()


if __name__ == "__main__":
    main()
