import os
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WRITER = """
import os, socket, struct, sys
mode, size = sys.argv[1], int(sys.argv[2])
server = socket.create_server(("", 8080))
client = server.accept()[0]
client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
index = 0
while True:
    body = struct.pack("<I", index) * (size // 4)
    name = f"/shared/{index}" if mode != "replace" else "/shared/new"
    with open(name, "wb", buffering=0) as file:
        file.write(body)
        if mode == "fsync":
            os.fsync(file.fileno())
    if mode == "replace":
        os.rename("/shared/new", "/shared/kept")
    client.sendall(struct.pack("<I", index))
    index += 1
"""
FAULT = """
import os, sys, time
def attempt(label, action):
    try:
        action()
        print(f"{label}: ok", end="; ")
    except OSError as error:
        print(f"{label}: {error.strerror}", end="; ")
def write(path, size, sync=False):
    file = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        left = memoryview(b"n" * size)
        while left:
            left = left[os.write(file, left[:1 << 20]):]
        if sync:
            os.fsync(file)
    finally:
        os.close(file)
def save(path, size):
    write(path + ".new", size)
    os.rename(path + ".new", path)
"""
CASES = [("locked", "create in a folder the Mac user may not change", 'attempt("create", lambda: write("/shared/made", 5))'),
         ("locked", "the same with fsync", 'attempt("create+fsync", lambda: write("/shared/made", 5, True))'),
         ("locked", "mkdir there", 'attempt("mkdir", lambda: os.mkdir("/shared/made"))'),
         ("locked", "delete there", 'attempt("unlink", lambda: os.unlink("/shared/kept"))'),
         ("locked", "rename there", 'attempt("rename", lambda: os.rename("/shared/kept", "/shared/made"))'),
         ("drive", "write 40 MiB to a 20 MiB drive", 'attempt("write", lambda: write("/shared/made", 40 << 20))'),
         ("drive", "the same with fsync", 'attempt("write+fsync", lambda: write("/shared/made", 40 << 20, True))'),
         ("drive", "save 40 MiB over a file by rename", 'attempt("save", lambda: save("/shared/kept", 40 << 20))')]


class Engine:
    def __init__(self, home, image):
        self.home, self.image = home, image
        self.env = {**os.environ, "SUPALIGHT_HOME": str(home), "SUPALIGHT_IDLE_SECONDS": "0",
                    "DOCKER_HOST": f"unix://{home}/docker.sock", "DOCKER_CONFIG": str(home.parent / "config")}
        self.cli = Path(os.environ.get("BIN", ROOT / ".build")) / "supalight"

    def docker(self, *args):
        return subprocess.run([ROOT / ".build/docker-tools/bin/docker", *args], env=self.env, check=True, timeout=90,
                              capture_output=True, text=True).stdout.strip()

    def start(self):
        subprocess.run([self.cli, "start"], env=self.env, check=True, timeout=60, stdout=subprocess.DEVNULL)

    def stop(self):
        subprocess.run([self.cli, "stop", "--force"], env=self.env, check=True, timeout=60)

    def worker(self):
        found = subprocess.run(["pgrep", "-f", f"supalight-vm {self.home} "], capture_output=True, text=True).stdout.split()
        return int(found[0])

    def crash(self, folder, mode, size, after):
        container = self.docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", "-v", f"{folder}:/shared", self.image,
                                "python", "-c", WRITER, mode, str(size))
        port = int(self.docker("port", container, "8080").rsplit(":", 1)[1])
        worker, told = self.worker(), b""
        while True:
            try:
                client = socket.create_connection(("127.0.0.1", port), timeout=10)
                told = client.recv(4)
                if told:
                    break
            except OSError:
                time.sleep(0.05)
        end = time.monotonic() + after
        while time.monotonic() < end:
            told += client.recv(1 << 16)
        os.kill(worker, signal.SIGKILL)
        client.settimeout(1)
        try:
            while more := client.recv(1 << 16):
                told += more
        except OSError:
            pass
        while subprocess.run(["pgrep", "-f", f"supalight-vm {self.home} "], capture_output=True).returncode == 0:
            time.sleep(0.05)
        return len(told) // 4


def whole(path, size, index=None):
    try:
        body = path.read_bytes()
    except FileNotFoundError:
        return "missing"
    if not body:
        return "empty"
    first = struct.unpack_from("<I", body)[0]
    if len(body) != size or body != struct.pack("<I", first) * (size // 4):
        return f"partial ({len(body)} bytes)"
    return "whole" if index in (None, first) else "stale"


def crashes(engine, parent, rounds):
    for mode, size in (("plain", 4096), ("plain", 262144), ("fsync", 4096), ("replace", 262144)):
        lost, told, worst = [], 0, 0
        for turn in range(rounds):
            folder = Path(tempfile.mkdtemp(dir=parent))
            engine.start()
            count = engine.crash(folder, mode, size, 0.3 + 0.17 * turn)
            told += count
            if mode == "replace":
                lost.append(whole(folder / "kept", size))
                continue
            states = [whole(folder / str(index), size, index) for index in range(count)]
            bad = [state for state in states if state != "whole"]
            worst = max(worst, len(bad))
            lost += [state.split()[0] for state in bad]
        summary = ", ".join(f"{lost.count(kind)} {kind}" for kind in sorted(set(lost))) or "none lost"
        print(f"kill -9, {mode:8}{size >> 10:>4} KiB: container was told {told} writes were done; {summary}"
              + (f"; worst round {worst}" if worst else ""), flush=True)


@contextmanager
def place(kind, parent):
    folder = Path(tempfile.mkdtemp(dir=parent))
    if kind == "locked":
        (folder / "kept").write_text("old")
        folder.chmod(0o555)
        yield folder
        folder.chmod(0o755)
        return
    name, image = f"SLD{os.getpid()}", folder / "drive.dmg"
    subprocess.run(["hdiutil", "create", "-quiet", "-size", "20m", "-fs", "APFS", "-volname", name, image], check=True)
    subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", image], check=True)
    try:
        (Path("/Volumes") / name / "kept").write_text("old")
        yield Path("/Volumes") / name
    finally:
        subprocess.run(["hdiutil", "detach", "-quiet", "-force", f"/Volumes/{name}"], check=True)


def faults(engine, parent):
    engine.start()
    for kind, label, action in CASES:
        with place(kind, parent) as folder:
            script = FAULT + action + '\ntime.sleep(1)\nprint("then sees", {n: os.path.getsize("/shared/" + n) for n in sorted(os.listdir("/shared")) if n[0] != "."})'
            container = engine.docker("run", "--rm", "--pull=never", "-v", f"{folder}:/shared", engine.image, "python", "-c", script)
            there = {path.name: path.stat().st_size for path in sorted(folder.iterdir()) if path.name[0] != "." and path.suffix != ".dmg"}
            print(f"{label:48} container {container} | Mac has {there}", flush=True)
    engine.stop()


def main():
    image, rounds = sys.argv[1], int(sys.argv[2])
    with tempfile.TemporaryDirectory(prefix="slv-dur-", dir="/tmp") as state, \
            tempfile.TemporaryDirectory(prefix="durability-", dir=ROOT / ".build") as parent:
        engine = Engine(Path(state) / "vm", image)
        try:
            engine.start()
            subprocess.run([ROOT / "test/pull", "linux/arm64", image], env=engine.env, check=True)
            faults(engine, parent)
            crashes(engine, parent, rounds)
        finally:
            engine.stop()


main()
