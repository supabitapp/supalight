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
    "arm64-write-read": ("arm64", ALPINE, [
        "sh", "-ec", 'test ! -e /proof; echo "$$" >/proof; read back </proof; test "$back" = "$$"; exit 37',
    ]),
    "arm64-node": ("arm64", NODE, ["node", "-e", 'process.exit(process.arch==="arm64"?0:2)']),
    "amd64-true": ("amd64", NODE, ["/bin/true"]),
    "amd64-node": ("amd64", NODE, ["node", "-e", 'process.exit(process.arch==="x64"?0:2)']),
}


class Engine(http.client.HTTPConnection):
    def __init__(self, endpoint, cache=False):
        super().__init__("localhost", timeout=30)
        self.label, self.path = endpoint.split("=unix://", 1)
        self.cache = cache

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)

    def api(self, method, route, body=None):
        try:
            self.request(method, "/v1.48/containers/" + route,
                         json.dumps(body) if body else None, {"Content-Type": "application/json"})
            response = self.getresponse()
            payload = response.read()
        except (OSError, http.client.HTTPException):
            self.close()
            raise
        if not 200 <= response.status < 300:
            raise RuntimeError(f"{self.label} {route}: HTTP {response.status} {payload!r}")
        return json.loads(payload) if payload else None

    def create(self, arch, image, command, network, *, direct=False):
        config = {"NetworkMode": network}
        if self.cache and arch == "amd64":
            config["DeviceRequests"] = [{"Driver": "cdi", "DeviceIDs": ["supalight.dev/rosetta=cached"]}]
        body = {"Image": image, "Cmd": command, "HostConfig": config}
        if direct:
            body["Entrypoint"] = [""]
        return self.api("POST", "create?platform=linux%2F" + arch, body)["Id"]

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

    def stamps(self, case, network):
        marks = [time.perf_counter_ns()]
        container = self.create(*CASES[case], network)
        try:
            marks.append(time.perf_counter_ns())
            self.api("POST", container + "/start")
            marks.append(time.perf_counter_ns())
            status = self.api("POST", container + "/wait?condition=not-running")
            marks.append(time.perf_counter_ns())
            expected = 37 if case == "arm64-write-read" else 0
            if status.get("StatusCode") != expected or status.get("Error"):
                raise RuntimeError(f"{self.label} {case}: {status}")
        finally:
            self.remove(container)
        marks.append(time.perf_counter_ns())
        return container, marks

    def cycle(self, case, network):
        return spans(self.stamps(case, network)[1])


def spans(marks):
    return [round(ns / 1e6, 3) for ns in (*(b - a for a, b in zip(marks, marks[1:])), marks[-1] - marks[0])]


def order(engines, trial):
    count = len(engines)
    indices = [0]
    for i in range(1, count):
        indices.append((i + 1) // 2 if i % 2 else -(i // 2))
    if count % 2 and (trial // count) % 2:
        indices.reverse()
    return [engines[(i + trial) % count] for i in indices]


def main():
    parser = argparse.ArgumentParser(description="Time complete container lifecycles with cached images.")
    parser.add_argument("engine", nargs="+", metavar="NAME=unix:///path/to/docker.sock")
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--native-only", action="store_true")
    parser.add_argument("--write-read", action="store_true",
                        help="also verify a fresh writable root and exit 37 on ARM64")
    parser.add_argument("--cache-for", action="append", default=[], metavar="NAME",
                        help="request the Rosetta cache device on AMD64 runs for this engine")
    parser.add_argument("--arm64-node", action="store_true",
                        help="also measure the ARM64 build of the Node image")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    engines = [Engine(endpoint, endpoint.split("=", 1)[0] in args.cache_for) for endpoint in args.engine]
    labels = {engine.label for engine in engines}
    if len(labels) != len(engines):
        parser.error("engine names must be unique")
    if set(args.cache_for) - labels:
        parser.error("--cache-for requires an engine name from this run")
    cases = ["arm64-true"]
    if args.write_read:
        cases.append("arm64-write-read")
    if not args.native_only:
        cases.extend(["amd64-true", "amd64-node"])
    if args.arm64_node:
        cases.append("arm64-node")
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["engine", "workload", "network", "round", "create_ms", "start_ms",
                     "wait_ms", "remove_ms", "total_ms"])
    with contextlib.ExitStack() as stack:
        shared = {}
        for engine in engines:
            stack.callback(engine.close)
            shared[engine] = stack.enter_context(engine.sidecar())
        for trial in range(args.rounds + 1):
            sequence = order(engines, trial)
            for case in cases:
                for mode in ("bridge", "shared"):
                    for engine in sequence:
                        target = shared[engine] if mode == "shared" else "bridge"
                        row = engine.cycle(case, target)
                        writer.writerow([engine.label, case, mode, trial, *row])
                        sys.stdout.flush()


if __name__ == "__main__":
    main()
