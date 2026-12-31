import hashlib
import json
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


def milliseconds(start):
    return (time.perf_counter_ns() - start) / 1_000_000


def files(root):
    with tempfile.TemporaryDirectory(dir=root) as directory:
        paths = [Path(directory) / str(i) for i in range(256)]
        blocks = [i.to_bytes(4, "little") * 1024 for i in range(len(paths))]
        start = time.perf_counter_ns()
        for path, block in zip(paths, blocks):
            path.write_bytes(block)
        write = milliseconds(start)
        start = time.perf_counter_ns()
        data = [path.read_bytes() for path in paths]
        read = milliseconds(start)
        if data != blocks:
            raise RuntimeError(f"Data mismatch in {root}")
        return write, read


def measure():
    results = {}
    block = bytes(1024 * 1024)
    digest = hashlib.sha256()
    start = time.perf_counter_ns()
    for _ in range(256):
        digest.update(block)
    results["sha256_ms"] = milliseconds(start)
    results["digest"] = digest.hexdigest()
    for name in ("volume", "bind"):
        results[f"{name}_write_ms"], results[f"{name}_read_ms"] = files("/" + name)
    print(json.dumps(results))


class Handler(BaseHTTPRequestHandler):
    payload = b"x" * (8 * 1024 * 1024)

    def do_GET(self):
        body = self.payload if self.path == "/large" else sys.argv[2].encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def serve():
    token = sys.argv[2]
    if Path("/bind/token").read_text() != token:
        raise RuntimeError("Host bind mount unavailable")
    Path("/bind/ready").write_text(token)
    HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()


if __name__ == "__main__":
    if sys.argv[1] == "serve":
        serve()
    else:
        measure()
