import collections
import contextlib
import http.client
import json
import os
import queue
import secrets
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from idle import check
from network import IMAGE, docker

NODE = "node:22.23.3-bookworm-slim"
WATCH = """
mkdir -p /volume/saves
inotifyd - /share/saves:cynd /share/tree:cynd /share/busy:cynd /volume/saves:cynd | while IFS="$(printf '\\t')" read -r event directory name; do
    target="$directory/$name"
    if [ -d "$target" ]; then target="$target/file"; fi
    printf '%s %s/%s %s\\n' "$event" "$directory" "$name" "$(head -n 1 "$target" 2>/dev/null)"
done
"""
APP = """
const fs = require("fs");
const http = require("http");
const files = ["/volume/reload", "/share/reload"].flatMap(root =>
    fs.readdirSync(root).filter(name => name.startsWith("m-")).map(name => `${root}/${name}`));
const modules = Object.fromEntries(files.map(file => [file, require(file)]));
fs.appendFileSync("/volume/boots", `${process.pid}\\n`);
http.createServer((request, response) => {
    if (request.url === "/prime") files.forEach(file => fs.lstatSync(file));
    const boots = fs.readFileSync("/volume/boots", "utf8").split("\\n").length - 1;
    response.end(JSON.stringify({boots, modules}));
}).listen(3000);
"""
LOOP = """
const fs = require("fs");
fs.writeFileSync("/share/busy/generated.cjs", `module.exports = ${process.pid};\\n`);
require("/share/busy/generated.cjs");
require("/share/busy/edited.cjs");
fs.appendFileSync("/share/busy/boots", "boot\\n");
setInterval(() => {}, 1000);
"""
HELD = """
const fs = require("fs");
const file = fs.openSync("/share/saves/descriptor", "r");
setInterval(() => {
    const bytes = Buffer.alloc(64);
    console.log(bytes.toString("utf8", 0, fs.readSync(file, bytes, 0, 64, 0)));
}, 100);
"""
MODULE = 'module.exports = "%s";\n'
PATIENCE = 12
BOUND = 2


def token(index):
    return f"{index:04d}-{secrets.token_hex(12)}"


def replace(target, content):
    staged = target.with_name(f".{target.name}.new")
    staged.write_text(content)
    os.replace(staged, target)


def overwrite(target, content):
    with open(target, "r+b", buffering=0) as file:
        file.write(content.encode())


def guest(script):
    return docker("run", "--rm", "--privileged", "--pid=host", "--network=none", IMAGE, "sh", "-ec", script)


class Watcher:
    def __init__(self, share):
        self.share = share
        self.lines = queue.Queue()
        self.seen = collections.Counter()
        self.kinds = collections.defaultdict(str)
        mounts = ["-v", f"{share}:/share", "--mount", "type=volume,source=saves,target=/volume"]
        self.container = docker("run", "-d", "--network=none", *mounts, IMAGE, "sh", "-c", WATCH)
        self.logs = subprocess.Popen(["docker", "logs", "-f", self.container], stdout=subprocess.PIPE, text=True)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.logs.stdout:
            fields = line.split()
            self.seen[fields[1] if len(fields) > 1 else ""] += 1
            self.kinds[fields[1] if len(fields) > 1 else ""] += fields[0] if fields else ""
            self.lines.put((time.monotonic(), fields))

    def close(self):
        self.logs.kill()
        docker("rm", "-f", self.container)
        docker("volume", "rm", "saves")

    def run(self, script):
        return docker("exec", self.container, "sh", "-ec", script)

    def write(self, place, name, content, replaced):
        if place == "share":
            (replace if replaced else overwrite)(self.share / "saves" / name, content)
        elif replaced:
            self.run(f"printf %s {content} >/volume/saves/{name}.new; mv /volume/saves/{name}.new /volume/saves/{name}")
        else:
            self.run(f"printf %s {content} | dd of=/volume/saves/{name} conv=notrunc status=none")

    def settle(self):
        with contextlib.suppress(queue.Empty):
            while True:
                self.lines.get(timeout=BOUND)

    def callbacks(self, path, quiet=0.3):
        found = []
        deadline = time.monotonic() + PATIENCE
        while True:
            wait = (found[-1][0] + quiet if found else deadline) - time.monotonic()
            try:
                at, fields = self.lines.get(timeout=max(0, wait))
            except queue.Empty:
                return found
            if len(fields) > 1 and fields[1] == path:
                found.append((at, fields[2:]))


def check_saves(watcher, count):
    for place in ("volume", "share"):
        for replaced in (False, True):
            kind = f"{place} {'replacement' if replaced else 'write'}"
            names = [f"{place}-{int(replaced)}-{index:03d}" for index in range(count)]
            for name in names:
                watcher.write(place, name, token(0), True)
            watcher.settle()
            delays = []
            for index, name in enumerate(names):
                if index % 20 == 0:
                    watcher.run(f"cat /{place}/saves/{place}-{int(replaced)}-* >/dev/null")
                content = token(index)
                saved = time.monotonic()
                watcher.write(place, name, content, replaced)
                found = watcher.callbacks(f"/{place}/saves/{name}")
                check(found, f"No callback for {kind} {index}")
                check(len(found) == 1, f"{len(found)} callbacks for {kind} {index}")
                check(found[0][1] == [content], f"First read after {kind} {index} returned {found[0][1]}")
                delays.append((found[0][0] - saved) * 1000)
                check(delays[-1] <= BOUND * 1000, f"Callback for {kind} {index} took {delays[-1]:.0f} ms")
            print(f"{kind}: {count} saves, median {statistics.median(delays):.1f} ms from save to callback")


def check_unreported(watcher):
    target = watcher.share / "saves" / "held"
    replace(target, token(0))
    watcher.settle()
    check(watcher.run("cat /share/saves/held") == target.read_text(), "Missing shared file before a program held it open")
    content = token(1)
    with open(target, "r+b", buffering=0) as held:
        saved = time.monotonic()
        held.write(content.encode())
        found = watcher.callbacks("/share/saves/held")
    check([read for _, read in found] == [[content]], f"A save to a file held open left {found}")
    check(found[0][0] - saved <= BOUND, f"A save to a file held open took {found[0][0] - saved:.1f} s")


def check_ancestor(watcher):
    tree = watcher.share / "tree"
    old, new = token(0), token(1)
    for name, content in (("a", old), ("a.new", new)):
        (tree / name).mkdir()
        (tree / name / "file").write_text(content)
    watcher.settle()
    check(watcher.run("cat /share/tree/a/file") == old, "Missing shared file before its directory was replaced")
    os.rename(tree / "a", tree / "a.old")
    os.rename(tree / "a.new", tree / "a")
    found = watcher.callbacks("/share/tree/a")
    check(found and found[-1][1] == [new], f"Replacing a directory left {found}")
    check(all(content in ([], [new]) for _, content in found), f"Replaced directory served old content: {found}")


def last_line(container, wanted):
    deadline = time.monotonic() + BOUND + 1
    while True:
        lines = docker("logs", "--tail", "1", container).split()
        if lines[-1:] == [wanted] or time.monotonic() > deadline:
            return lines
        time.sleep(0.05)


def check_descriptor(watcher):
    target = watcher.share / "saves" / "descriptor"
    replace(target, token(0))
    watcher.settle()
    reader = docker("run", "-d", "--platform=linux/arm64", "--network=none", "-v", f"{watcher.share}:/share", NODE,
                    "node", "-e", HELD)
    try:
        check(last_line(reader, target.read_text()), "A container could not read a shared file")
        for index in range(1, 4):
            content, times = token(index), target.stat()
            overwrite(target, content)
            os.utime(target, ns=(times.st_atime_ns, times.st_mtime_ns))
            check(target.stat().st_mtime_ns == times.st_mtime_ns, "The Mac did not restore the modification time")
            found = last_line(reader, content)
            check(found == [content], f"An open descriptor read {found} after save {index} kept its modification time")
    finally:
        docker("rm", "-f", reader)


def check_idle_writer(watcher):
    watcher.write("share", "opened", token(0), True)
    watcher.settle()
    for index in range(1, 4):
        watcher.run(": >>/share/saves/opened")
        content = token(index)
        watcher.write("share", "opened", content, False)
        found = watcher.callbacks("/share/saves/opened")
        check(found and found[-1][1] == [content], f"Save {index} after a container opened the file for writing left {found}")
        watcher.settle()


def check_deletions(watcher):
    saves = watcher.share / "saves"
    watcher.settle()
    check("/share/saves/cold" not in watcher.kinds, "The watcher already knows the file it should never have opened")
    (saves / "cold").unlink()
    watcher.callbacks("/share/saves/cold")
    check("d" in watcher.kinds["/share/saves/cold"], "Deleting a file no container opened went unannounced")
    watcher.write("share", "parted", token(0), True)
    watcher.settle()
    guest("kill $(pidof share)")
    (saves / "parted").unlink()
    watcher.callbacks("/share/saves/parted")
    check("d" in watcher.kinds["/share/saves/parted"], "Deleting a file during a reconnect went unannounced")
    watcher.settle()
    watcher.run("echo here >/share/saves/local; rm /share/saves/local; mkdir /share/saves/folder; rmdir /share/saves/folder")
    watcher.settle()
    for name, expected in (("local", "ncd"), ("folder", "nd")):
        found = watcher.kinds[f"/share/saves/{name}"]
        check(found == expected, f"A container that made and removed {name} saw {found}")


def check_stranded(watcher, above):
    deep = watcher.share / above / "deep"
    old, new = token(0), token(1)
    for folder, content in ((deep, old), (deep.with_name("deep.new"), new)):
        (folder / "child").mkdir(parents=True)
        (folder / "child" / "file").write_text(content)
    watcher.settle()
    follower = docker("run", "-d", "--network=none", "-v", f"{watcher.share}:/share", IMAGE,
                      "inotifyd", "-", f"/share/{above}/deep/child/file:ceDM")
    try:
        check(watcher.run(f"cat /share/{above}/deep/child/file") == old, "Missing shared file before its ancestor was replaced")
        time.sleep(BOUND)
        os.rename(deep, deep.with_name("deep.old"))
        os.rename(deep.with_name("deep.new"), deep)
        deadline = time.monotonic() + BOUND + 1
        while not (found := docker("logs", follower)) and time.monotonic() < deadline:
            time.sleep(0.05)
        check(found.startswith("D"), f"A file watcher under a replaced directory in {above} saw {found!r}")
        check(watcher.run(f"cat /share/{above}/deep/child/file") == new, "A replaced directory served its old file")
    finally:
        docker("rm", "-f", follower)


def check_bursts(watcher):
    names = [f"burst-{index:02d}" for index in range(40)]
    for name in names:
        watcher.write("share", name, token(0), True)
    watcher.settle()
    watcher.run("cat /share/saves/burst-* >/dev/null")
    final = {}
    for name in names:
        final[f"/share/saves/{name}"] = token(1)
        watcher.write("share", name, final[f"/share/saves/{name}"], False)
    for index in range(2, 7):
        final["/share/saves/burst-00"] = token(index)
        watcher.write("share", "burst-00", final["/share/saves/burst-00"], False)
        time.sleep(0.02)
    last = {}
    deadline = time.monotonic() + PATIENCE
    while time.monotonic() < deadline and any(last.get(path) != [content] for path, content in final.items()):
        with contextlib.suppress(queue.Empty):
            _, fields = watcher.lines.get(timeout=0.1)
            last[fields[1]] = fields[2:]
    stale = sorted(path for path, content in final.items() if last.get(path) != [content])
    check(not stale, f"A burst left {len(stale)} paths without their final callback: {stale[:3]}")


def check_reconnect(watcher):
    watcher.write("share", "again", token(0), True)
    watcher.settle()
    guest("kill $(pidof share)")
    content = token(1)
    watcher.write("share", "again", content, False)
    found = watcher.callbacks("/share/saves/again")
    check(found and found[-1][1] == [content], f"A save during a reconnect left {found}")
    watcher.settle()
    content = token(2)
    watcher.write("share", "again", content, True)
    found = watcher.callbacks("/share/saves/again")
    check([read for _, read in found] == [[content]], f"A save after a reconnect left {found}")


def check_overflow(watcher):
    flood = watcher.share / "flood"
    flooded = docker("run", "-d", "--network=none", "-v", f"{flood}:/flood", IMAGE, "inotifyd", "-", "/flood:n")
    watcher.write("share", "drowned", token(0), True)
    watcher.settle()
    guest("kill -STOP $(pidof share)")
    try:
        content = token(1)
        watcher.write("share", "drowned", content, False)
        for index in range(60000):
            (flood / f"{index:05d}").touch()
    finally:
        docker("rm", "-f", flooded)
        guest("kill -CONT $(pidof share)")
    found = watcher.callbacks("/share/saves/drowned", quiet=3)
    check(found and found[-1][1] == [content], f"A save during an overflow left {found}")


class Service:
    def __init__(self, share, names):
        self.share = share
        (share / "reload").mkdir()
        for name in names:
            (share / "reload" / f"m-{name}.cjs").write_text(MODULE % token(0))
        self.held = open(share / "reload" / "m-held.cjs", "r+b", buffering=0)
        (share / "reload" / "app.cjs").write_text(APP)
        seed = "mkdir /volume/reload; " + "; ".join(
            f"""printf 'module.exports = "%s";\\n' {token(0)} >/volume/reload/m-{name}.cjs""" for name in names)
        volume = "type=volume,source=reload,target=/volume"
        docker("run", "--rm", "--network=none", "--mount", volume, IMAGE, "sh", "-ec", seed)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        self.container = docker("run", "-d", "--platform=linux/arm64", "-p", f"127.0.0.1:{self.port}:3000",
                                "-v", f"{share}:/share", "--mount", volume, NODE, "node", "--watch", "/share/reload/app.cjs")

    def close(self):
        self.held.close()
        docker("rm", "-f", self.container)
        docker("volume", "rm", "reload")

    def get(self, path="/"):
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=0.5)
        try:
            client.request("GET", path)
            return json.loads(client.getresponse().read())
        except (OSError, http.client.HTTPException, ValueError):
            return None
        finally:
            client.close()

    def settle(self):
        deadline = time.monotonic() + 30
        steady, boots = time.monotonic(), None
        while time.monotonic() - steady < 1.5:
            check(time.monotonic() < deadline, "The service did not settle")
            reply = self.get()
            if not reply or reply["boots"] != boots:
                steady, boots = time.monotonic(), reply and reply["boots"]
            time.sleep(0.1)
        return self.get("/prime")

    def write(self, place, name, contents, replaced):
        if place == "held":
            os.pwrite(self.held.fileno(), (MODULE % contents[0]).encode(), 0)
            return
        if place == "share":
            for content in contents:
                (replace if replaced else overwrite)(self.share / "reload" / f"m-{name}.cjs", MODULE % content)
                time.sleep(0.02)
            return
        target = f"/volume/reload/m-{name}.cjs"
        save = f"mv {target}.new {target}" if replaced else f"dd if={target}.new of={target} conv=notrunc status=none"
        script = "".join(f"""printf 'module.exports = "%s";\\n' {content} >{target}.new; {save}; sleep 0.02; """
                         for content in contents)
        docker("exec", self.container, "sh", "-ec", script)

    def trial(self, place, saves, replaced):
        before = self.settle()
        for name, contents in saves.items():
            self.write(place, name, contents, replaced)
        saved = time.monotonic()
        root = "volume" if place == "volume" else "share"
        final = {f"/{root}/reload/m-{name}.cjs": contents[-1] for name, contents in saves.items()}
        good, boots, steady = None, before["boots"], True
        while time.monotonic() < (good + 1 if good else saved + PATIENCE):
            reply = self.get()
            if reply:
                current = all(reply["modules"][path] == content for path, content in final.items())
                if good and (not current or reply["boots"] != boots):
                    steady = False
                if current and not good:
                    good = time.monotonic()
                boots = reply["boots"]
            time.sleep(0.02)
        return {"boots": boots - before["boots"], "good": bool(good), "steady": steady}


def check_reloads(service, singles, bursts, repeats):
    served = {}
    for place in ("volume", "share"):
        for replaced in (False, True):
            kind = f"{place} {'replacement' if replaced else 'write'}"
            for index in range(singles):
                result = service.trial(place, {f"single-{int(replaced)}-{index}": [token(1)]}, replaced)
                check(result == {"boots": 1, "good": True, "steady": True}, f"Single {kind} {index}: {result}")
            for index in range(bursts):
                saves = ({f"burst-{index}-{part}": [token(1)] for part in range(3)} if replaced
                         else {f"burst-{index}": [token(part) for part in range(1, 6)]})
                result = service.trial(place, saves, replaced)
                check(result["good"] and 1 <= result["boots"] <= 5, f"Burst {kind} {index}: {result}")
            results = [service.trial(place, {f"again-{int(replaced)}": [token(index)]}, replaced)
                       for index in range(1, repeats + 1)]
            check(all(result["boots"] <= 1 and result["steady"] for result in results), f"Repeated {kind}: {results}")
            served[place, replaced] = sum(result["good"] for result in results)
            print(f"{kind}: {singles} single saves restarted once each, {served[place, replaced]}/{repeats} repeated saves reloaded")
    result = service.trial("held", {"held": [token(1)]}, False)
    check(result == {"boots": 1, "good": True, "steady": True}, f"A save to a module held open: {result}")
    check(served["share", False] == repeats, "Repeated writes on the share missed a reload")
    check(served["share", True] >= served["volume", True], "Repeated replacements reloaded less often on the share than on a volume")


def reload_names(singles, bursts):
    names = [f"single-{kind}-{index}" for kind in (0, 1) for index in range(singles)]
    names += [f"burst-{index}" for index in range(bursts)]
    names += [f"burst-{index}-{part}" for index in range(bursts) for part in range(3)]
    return names + ["again-0", "again-1", "held"]


def check_writer(watcher):
    busy = watcher.share / "busy"
    (busy / "log").unlink(missing_ok=True)
    replace(busy / "edited", token(0))
    watcher.settle()
    watcher.seen.clear()
    writer = docker("run", "-d", "--network=none", "-v", f"{busy}:/busy", IMAGE, "sh", "-c",
                    "i=0; while :; do echo $i >>/busy/log; i=$((i + 1)); sleep 0.005; done")
    try:
        for index in range(12):
            content = token(index)
            saved = time.monotonic()
            (replace if index % 2 else overwrite)(busy / "edited", content)
            found = watcher.callbacks("/share/busy/edited", quiet=0.05)
            check(found and found[-1][1] == [content], f"Save {index} beside a writing container left {found}")
            check(found[0][0] - saved <= BOUND, f"Save {index} beside a writing container took {found[0][0] - saved:.1f} s")
    finally:
        docker("rm", "-f", writer)
    watcher.settle()
    written = (busy / "log").read_text().split()
    check(written == [str(index) for index in range(len(written))] and len(written) > 100,
          f"The Mac holds {len(written)} container writes with a gap or a repeat")
    check(watcher.run("cat /share/busy/log").split() == written, "A container reads its own writes differently from the Mac")
    events = watcher.seen["/share/busy/log"]
    check(0 < events <= len(written) * 1.1, f"{len(written)} container writes caused {events} events")
    return len(written), events


def check_loop(watcher):
    busy = watcher.share / "busy"
    replace(busy / "edited.cjs", MODULE % token(0))
    (busy / "loop.cjs").write_text(LOOP)
    (busy / "boots").unlink(missing_ok=True)
    watcher.settle()
    service = docker("run", "-d", "--platform=linux/arm64", "--network=none", "-v", f"{watcher.share}:/share", NODE,
                     "node", "--watch", "/share/busy/loop.cjs")

    def boots(expected):
        deadline = time.monotonic() + PATIENCE
        while time.monotonic() < deadline and (not (busy / "boots").exists() or
                                                (busy / "boots").read_text().count("boot") < expected):
            time.sleep(0.05)
        time.sleep(BOUND + 1)
        return (busy / "boots").read_text().count("boot")

    try:
        check(boots(1) == 1, "A service that writes a module it loads restarted itself")
        for edit in range(2, 5):
            overwrite(busy / "edited.cjs", MODULE % token(edit))
            found = boots(edit)
            check(found == edit, f"{edit - 1} Mac saves beside a service that writes its own module left {found} starts")
    finally:
        docker("rm", "-f", service)


def check_shutdown(cli, share):
    docker("run", "-d", "--rm", "--network=none", "-v", f"{share}:/share", IMAGE, "inotifyd", "-", "/share/saves:c")
    stopped = threading.Event()

    def save():
        while not stopped.is_set():
            replace(share / "saves" / "busy", token(0))

    writer = threading.Thread(target=save)
    writer.start()
    try:
        subprocess.run([cli, "stop"], check=True, timeout=35)
    finally:
        stopped.set()
        writer.join()


def main(cli, saves, singles, rounds):
    bursts, repeats = (3, 5) if singles >= 10 else (1, 2)
    with tempfile.TemporaryDirectory(dir="/tmp") as share:
        share = Path(share)
        for name in ("saves", "tree", "busy", "flood"):
            (share / name).mkdir()
        (share / "saves" / "cold").write_text("cold")
        subprocess.run([cli, "stop"], check=True, timeout=35)
        subprocess.run([cli, "start"], check=True, timeout=35)
        subprocess.run([Path(__file__).with_name("pull"), "linux/arm64", NODE], check=True)
        with contextlib.ExitStack() as cleanup:
            watcher = Watcher(share)
            cleanup.callback(watcher.close)
            check_deletions(watcher)
            check_unreported(watcher)
            check_saves(watcher, saves)
            check_ancestor(watcher)
            check_bursts(watcher)
            check_reconnect(watcher)
            check_descriptor(watcher)
            check_idle_writer(watcher)
            check_stranded(watcher, "tree")
            check_stranded(watcher, "flood")
            for _ in range(rounds):
                writes, events = check_writer(watcher)
                check_loop(watcher)
                print(f"writing container: {writes} writes, {events} events, no restart loop")
            check_overflow(watcher)
            service = Service(share, reload_names(singles, bursts))
            cleanup.callback(service.close)
            check_reloads(service, singles, bursts, repeats)
        check_shutdown(cli, share)


if __name__ == "__main__":
    numbers = [int(value) for value in sys.argv[2:]]
    main(sys.argv[1], *(numbers + [10, 2, 1][len(numbers):]))
