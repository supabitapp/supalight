import contextlib
import os
import queue
import secrets
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from tasks import IMAGE, check, docker

WATCH = """
mkdir -p /volume/saves
inotifyd - /share/saves:cynd /volume/saves:cynd | while IFS="$(printf '\\t')" read -r event directory name; do
    printf '%s %s/%s %s\\n' "$event" "$directory" "$name" "$(cat "$directory/$name" 2>/dev/null)"
done
"""


def token(index):
    return f"{index:04d}-{secrets.token_hex(12)}"


class Watcher:
    def __init__(self, share):
        self.share = share
        self.lines = queue.Queue()
        mounts = ["--mount", "type=bind,source=/mnt/share,target=/share,readonly", "--mount", "type=volume,source=saves,target=/volume"]
        self.container = docker("run", "-d", "--network=none", *mounts, IMAGE, "sh", "-c", WATCH)
        self.logs = subprocess.Popen(["docker", "logs", "-f", self.container], stdout=subprocess.PIPE, text=True)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.logs.stdout:
            self.lines.put((time.monotonic(), line.split()))

    def close(self):
        self.logs.kill()
        docker("rm", "-f", self.container)
        docker("volume", "rm", "saves")

    def run(self, script):
        return docker("exec", self.container, "sh", "-ec", script)

    def write(self, place, name, content, replace):
        if place == "volume":
            target = f"/volume/saves/{name}"
            if replace:
                self.run(f"printf %s {content} >{target}.new; mv {target}.new {target}")
            else:
                self.run(f"printf %s {content} | dd of={target} conv=notrunc status=none")
            return
        target = self.share / "saves" / name
        if replace:
            staged = target.with_name(f".{name}.new")
            staged.write_text(content)
            os.replace(staged, target)
        else:
            with open(target, "r+b", buffering=0) as file:
                file.write(content.encode())

    def callbacks(self, path, deadline):
        found = []
        while True:
            try:
                at, fields = self.lines.get(timeout=max(0, (deadline if not found else at + 0.3) - time.monotonic()))
            except queue.Empty:
                return found
            if len(fields) > 1 and fields[1] == path:
                found.append((at, fields))


def check_saves(watcher, count):
    delays = {}
    for place in ("volume", "share"):
        for replace in (False, True):
            names = [f"{place}-{int(replace)}-{index:03d}" for index in range(count)]
            for name in names:
                watcher.write(place, name, token(0), replace=True)
            time.sleep(1)
            while not watcher.lines.empty():
                watcher.lines.get()
            samples = []
            for index, name in enumerate(names):
                if index % 20 == 0:
                    watcher.run(f"cat /{place}/saves/{place}-{int(replace)}-* >/dev/null")
                content = token(index)
                saved = time.monotonic()
                watcher.write(place, name, content, replace)
                found = watcher.callbacks(f"/{place}/saves/{name}", saved + 3)
                kind = f"{place} {'replacement' if replace else 'write'} {index}"
                check(found, f"No callback for {kind}")
                check(len(found) == 1, f"{len(found)} callbacks for {kind}: {[fields[0] for _, fields in found]}")
                check(found[0][1][2:] == [content], f"First read after {kind} returned {found[0][1][2:]}")
                samples.append((found[0][0] - saved) * 1000)
            delays[place, replace] = statistics.median(samples)
    return delays


def main(cli, saves):
    with tempfile.TemporaryDirectory(dir="/tmp") as share:
        share = Path(share).resolve()
        (share / "saves").mkdir()
        subprocess.run([cli, "stop"], check=True, timeout=35)
        subprocess.run([cli, "start"], check=True, timeout=35, env={**os.environ, "SUPALIGHT_SHARE": str(share)})
        watcher = Watcher(share)
        try:
            delays = check_saves(watcher, saves)
            for (place, replace), delay in delays.items():
                print(f"{place} {'replacement' if replace else 'write'}: median {delay:.1f} ms from save to callback")
        finally:
            with contextlib.suppress(subprocess.SubprocessError):
                watcher.close()
            subprocess.run([cli, "stop"], check=True, timeout=35)


if __name__ == "__main__":
    main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 100)
