import os
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROUNDS = 60
PATIENCE = 5
REST = 3
GUEST = """
import os, sys
for line in sys.stdin:
    command, name, *text = line.split()
    path = "/shared/" + name
    if command == "read":
        try:
            print(open(path).read() or "empty", flush=True)
        except OSError as error:
            print(type(error).__name__, flush=True)
    elif command == "write":
        with open(path, "w") as file:
            file.write(text[0])
        print("done", flush=True)
    elif command == "make":
        with open(path, "x") as file:
            file.write(text[0])
        print("done", flush=True)
    elif command == "move":
        with open(path + ".new", "w") as file:
            file.write(text[0])
        os.replace(path + ".new", path)
        print("done", flush=True)
"""


class Guest:
    def __init__(self, folder, image):
        self.process = subprocess.Popen(["docker", "run", "-i", "--rm", "--network=none", "-v", f"{folder}:/shared", image,
                                         "python", "-uc", GUEST], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def ask(self, *words):
        self.process.stdin.write(" ".join(words) + "\n")
        self.process.stdin.flush()
        return self.process.stdout.readline().strip()


def until(probe, wanted):
    began = time.perf_counter()
    stale = 0
    while probe() != wanted:
        stale += 1
        if time.perf_counter() - began > PATIENCE:
            return stale, float("inf")
    return stale, (time.perf_counter() - began) * 1000 if stale else 0.0


def content(path):
    try:
        return path.read_text()
    except OSError as error:
        return type(error).__name__


def replace(path, text):
    staged = path.with_name("staged")
    staged.write_text(text)
    os.replace(staged, path)


def main():
    image = sys.argv[1]
    with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parents[1] / ".build") as folder:
        folder = Path(folder)
        guest = Guest(folder, image)
        (folder / "file").write_text("first")
        guest.ask("read", "file")

        def mac(change, name=lambda index: "file", ready=True):
            for index in range(ROUNDS):
                path, text = folder / name(index), f"{index:05d}"
                if ready:
                    guest.ask("read", path.name)
                change(path, text)
                yield until(lambda path=path: guest.ask("read", path.name), text)
                time.sleep(0.02)

        def linux(command, name=lambda index: "file"):
            for index in range(ROUNDS):
                path, text = folder / name(index), f"{command[0]}{index:04d}"
                guest.ask(command, path.name, text)
                yield until(lambda path=path: content(path), text)
                time.sleep(0.02)

        def rested(change):
            paths = [folder / f"rested-{index}" for index in range(ROUNDS)]
            for path in paths:
                path.write_text("old")
            time.sleep(REST)
            for path in paths:
                guest.ask("read", path.name)
            for path in paths:
                change(path, "new")
                yield until(lambda path=path: guest.ask("read", path.name), "new")
                time.sleep(0.02)

        cases = {
            "Mac writes a file at rest": rested(lambda path, text: path.write_text(text)),
            "Mac replaces a file at rest": rested(replace),
            "Mac writes in place": mac(lambda path, text: path.write_text(text)),
            "Mac replaces": mac(replace),
            "Mac creates a name the guest missed": mac(lambda path, text: path.write_text(text), lambda index: f"new-{index}"),
            "guest writes in place": linux("write"),
            "guest replaces": linux("move"),
            "guest creates": linux("make", lambda index: f"made-{index}"),
        }
        print(f"{'':38}{'stale':>9}{'median ms':>11}{'worst ms':>10}")
        for label, rounds in cases.items():
            waits = [wait for stale, wait in rounds if stale]
            print(f"{label:38}{len(waits):>5}/{ROUNDS}{statistics.median(waits or [0]):>10.1f}{max(waits or [0]):>10.1f}", flush=True)
        guest.process.stdin.close()
        guest.process.wait(timeout=10)


main()
