import http.server
import os
import subprocess
import sys
import tempfile
import threading
import time
from email.utils import formatdate
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = {f"/file{index}": f"remote {index}\n".encode() for index in range(64)}
SECONDS = 8
GUEST = """
import os, sys, threading, time
seconds = float(sys.argv[1])
def cpu(number, gaps):
    os.sched_setaffinity(0, {number})
    last = time.monotonic()
    while time.monotonic() < end:
        time.sleep(0.001)
        now = time.monotonic()
        gaps[number] = max(gaps[number], now - last)
        last = now
def remote(number):
    os.sched_setaffinity(0, {number})
    began = time.monotonic()
    try:
        open(f"/shared/drive/file{number}").read()
    except OSError as error:
        print(type(error).__name__, error.errno, file=sys.stderr)
    waits.append(time.monotonic() - began)
def local(path):
    count, slowest, counts = 0, [0], []
    while time.monotonic() < end:
        began = time.monotonic()
        with open(path, "w") as file:
            file.write("x")
        with open(path) as file:
            file.read()
        slowest[0] = max(slowest[0], time.monotonic() - began)
        count += 1
        time.sleep(0.002)
    os.write(1, f"local {path} {slowest[0] * 1000:.1f} {count}\\n".encode())
os.stat("/shared/drive")
count = os.cpu_count()
end = time.monotonic() + seconds
gaps, waits = {number: 0 for number in range(count)}, []
print("ready", flush=True)
sys.stdin.readline()
end = time.monotonic() + seconds
workers = []
for number in range(count):
    pid = os.fork()
    if not pid:
        cpu(number, gaps)
        os.write(1, f"gap {number} {gaps[number] * 1000:.1f}\\n".encode())
        os._exit(0)
    workers.append(pid)
for path in ("/shared/near/file", "/shared/file"):
    pid = os.fork()
    if not pid:
        local(path)
        os._exit(0)
    workers.append(pid)
time.sleep(0.5)
for number in range(count):
    pid = os.fork()
    if not pid:
        remote(number)
        os.write(1, f"remote {number} {waits[0] * 1000:.1f}\\n".encode())
        os._exit(0)
    workers.append(pid)
for pid in workers:
    os.waitpid(pid, 0)
"""


class Drive(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    awake = threading.Event()

    def log_message(self, *_):
        pass

    def reply(self, status, body=b"", **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_OPTIONS(self):
        self.reply(200, DAV="1", Allow="OPTIONS, GET, HEAD, PROPFIND")

    def entry(self, path):
        kind = f"<D:getcontentlength>{len(FILES[path])}</D:getcontentlength><D:resourcetype/>" if path in FILES else \
            "<D:resourcetype><D:collection/></D:resourcetype>"
        return f"<D:response><D:href>{path}</D:href><D:propstat><D:prop>{kind}<D:getlastmodified>{formatdate(0, usegmt=True)}" \
            "</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.awake.wait()
        if self.path != "/" and self.path not in FILES:
            return self.reply(404)
        paths = [self.path, *(FILES if self.path == "/" and self.headers.get("Depth") == "1" else ())]
        body = '<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">' + "".join(map(self.entry, paths)) + "</D:multistatus>"
        self.reply(207, body.encode(), Content_Type="application/xml")

    def do_GET(self):
        self.awake.wait()
        if self.path in FILES:
            return self.reply(200, FILES[self.path], Last_Modified=formatdate(0, usegmt=True))
        self.reply(404)

    do_HEAD = do_GET


def main():
    image = sys.argv[1]
    Drive.awake.set()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Drive)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(dir=ROOT / ".build", prefix="hung-") as folder:
        drive = Path(folder) / "drive"
        drive.mkdir()
        (drive.parent / "near").mkdir()
        subprocess.run(["/sbin/mount_webdav", "-S", f"http://127.0.0.1:{server.server_port}/", drive], check=True, timeout=30)
        try:
            guest = subprocess.Popen(["docker", "run", "-i", "--rm", "--pull=never", "--network=none", "-v", f"{folder}:/shared", image,
                                      "python", "-uc", GUEST, str(SECONDS)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            if guest.stdout.readline().strip() != "ready":
                raise RuntimeError("the container did not reach the drive")
            Drive.awake.clear()
            guest.stdin.write("\n")
            guest.stdin.flush()
            if "stop" in sys.argv[2:]:
                time.sleep(2)
                began = time.monotonic()
                done = subprocess.run([Path(os.environ.get("BIN", ROOT / ".build")) / "supalight", "stop"], timeout=90, capture_output=True, text=True)
                took = time.monotonic() - began
                return print(f"stop with readers stuck on the drive: exit {done.returncode} after {took:.1f} s {done.stderr.strip()}")
            threading.Timer(SECONDS - 2, Drive.awake.set).start()
            rows = [line.split() for line in guest.communicate(timeout=60)[0].splitlines()]
        finally:
            Drive.awake.set()
            subprocess.run(["/sbin/umount", "-f", drive], check=True, timeout=30)
    pick = {kind: [float(row[2]) for row in rows if row[0] == kind] for kind in ("gap", "remote")}
    print(f"{len(pick['remote'])} reads waited {min(pick['remote']):.0f} to {max(pick['remote']):.0f} ms for the hung drive")
    print(f"longest time any of {len(pick['gap'])} CPUs stood still: {max(pick['gap']):.1f} ms")
    for _, path, slowest, count in sorted(row for row in rows if row[0] == "local"):
        print(f"{path.replace('/shared', '<folder with the drive>'):32} {count} rounds of write and read, slowest {slowest} ms")


main()
