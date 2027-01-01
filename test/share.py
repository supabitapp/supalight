import collections
import contextlib
import http.client
import json
import os
import queue
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from idle import check, supalight
from network import IMAGE, docker

NODE = "node:22.23.3-bookworm-slim"
WATCH = """
inotifyd - /share/saves:cynd /share/tree:cynd /share/busy:cynd | while IFS="$(printf '\\t')" read -r event directory name; do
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
MODULES = ["single-0", "single-1", "burst", "burst-0", "burst-1", "burst-2", "again-0", "again-1", "held"]
ONCE = {"boots": 1, "good": True, "steady": True}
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


@contextlib.contextmanager
def running(*args):
    container = docker("run", "-d", "--network=none", *args)
    try:
        yield container
    finally:
        docker("rm", "-f", container)


def eventually(probe, patience=BOUND + 1):
    deadline = time.monotonic() + patience
    while not (found := probe()) and time.monotonic() < deadline:
        time.sleep(0.05)
    return found


class Watcher:
    def __init__(self, share, container):
        self.share = share
        self.container = container
        self.lines = queue.Queue()
        self.events = collections.defaultdict(str)
        self.logs = subprocess.Popen(["docker", "logs", "-f", container], stdout=subprocess.PIPE, text=True)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.logs.stdout:
            event, path, *content = line.split()
            self.events[path] += event
            self.lines.put((time.monotonic(), path, content))

    def run(self, script):
        return docker("exec", self.container, "sh", "-ec", script)

    def save(self, name, content, replaced=False):
        (replace if replaced else overwrite)(self.share / "saves" / name, content)

    def seed(self, *names):
        for name in names:
            self.save(name, token(0), True)
        self.settle()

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
                at, where, content = self.lines.get(timeout=max(0, wait))
            except queue.Empty:
                return found
            if where == path:
                found.append((at, content))

    def expect(self, path, content, what, once=False, since=None, quiet=0.3):
        found = self.callbacks(path, quiet)
        reads = [read for _, read in found]
        check(reads == [[content]] if once else reads[-1:] == [[content]], f"{what} left {reads}")
        if since:
            check(found[0][0] - since <= BOUND, f"{what} took {found[0][0] - since:.1f} s")
        return reads


def check_saves(watcher):
    for replaced in (False, True):
        kind = "replacement" if replaced else "write"
        names = [f"{kind}-{index}" for index in range(10)]
        watcher.seed(*names)
        watcher.run(f"cat /share/saves/{kind}-* >/dev/null")
        for index, name in enumerate(names):
            content = token(index)
            saved = time.monotonic()
            watcher.save(name, content, replaced)
            watcher.expect(f"/share/saves/{name}", content, f"Share {kind} {index}", once=True, since=saved)


def check_unreported(watcher):
    watcher.seed("held")
    target = watcher.share / "saves" / "held"
    check(watcher.run("cat /share/saves/held") == target.read_text(), "Missing shared file before a program held it open")
    content = token(1)
    with open(target, "r+b", buffering=0) as held:
        saved = time.monotonic()
        held.write(content.encode())
        watcher.expect("/share/saves/held", content, "A save to a file held open", once=True, since=saved)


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
    reads = watcher.expect("/share/tree/a", new, "Replacing a directory")
    check(all(read in ([], [new]) for read in reads), f"Replaced directory served old content: {reads}")


def check_descriptor(watcher):
    watcher.seed("descriptor")
    target = watcher.share / "saves" / "descriptor"

    def last_line(wanted):
        return eventually(lambda: docker("logs", "--tail", "1", reader) == wanted)

    with running("--platform=linux/arm64", "-v", f"{watcher.share}:/share", NODE, "node", "-e", HELD) as reader:
        check(last_line(target.read_text()), "A container could not read a shared file")
        for index in range(1, 4):
            content, times = token(index), target.stat()
            overwrite(target, content)
            os.utime(target, ns=(times.st_atime_ns, times.st_mtime_ns))
            check(target.stat().st_mtime_ns == times.st_mtime_ns, "The Mac did not restore the modification time")
            check(last_line(content), f"An open descriptor read old bytes after save {index} kept its modification time")


def check_idle_writer(watcher):
    watcher.seed("opened")
    for index in range(1, 4):
        watcher.run(": >>/share/saves/opened")
        content = token(index)
        watcher.save("opened", content)
        watcher.expect("/share/saves/opened", content, f"Save {index} after a container opened the file for writing")
        watcher.settle()


def check_deletions(watcher):
    saves = watcher.share / "saves"
    watcher.settle()
    check("/share/saves/cold" not in watcher.events, "The watcher already knows the file it should never have opened")
    (saves / "cold").unlink()
    watcher.callbacks("/share/saves/cold")
    check("d" in watcher.events["/share/saves/cold"], "Deleting a file no container opened went unannounced")
    watcher.seed("parted")
    guest("kill $(pidof share)")
    (saves / "parted").unlink()
    watcher.callbacks("/share/saves/parted")
    check("d" in watcher.events["/share/saves/parted"], "Deleting a file during a reconnect went unannounced")
    watcher.settle()
    watcher.run("echo here >/share/saves/local; rm /share/saves/local; mkdir /share/saves/folder; rmdir /share/saves/folder")
    watcher.settle()
    for name, expected in (("local", "ncd"), ("folder", "nd")):
        found = watcher.events[f"/share/saves/{name}"]
        check(found == expected, f"A container that made and removed {name} saw {found}")


def check_links(watcher):
    saves = watcher.share / "saves"
    first, second = saves / "linked", saves / "twin"

    def follow():
        watcher.seed("linked")
        os.link(first, second)
        watcher.settle()
        return running("-v", f"{watcher.share}:/share", IMAGE, "inotifyd", "-", "/share/saves/linked:ceDM")

    def ended(follower):
        return "D" in docker("logs", follower)

    for order in ((second, first), (first, second)):
        with follow() as follower:
            check(watcher.run("cat /share/saves/twin") == first.read_text(), "Missing second name of a shared file")
            order[0].unlink()
            watcher.callbacks(f"/share/saves/{order[0].name}")
            watcher.settle()
            check(not ended(follower), "Deleting one name of a file ended the watch on its other name")
            order[1].unlink()
            check(eventually(lambda: ended(follower)), "Deleting the last name of a file left its watch open")
    with follow() as follower:
        watcher.run("cat /share/saves/twin")
        first.unlink()
        second.unlink()
        check(eventually(lambda: ended(follower)), "Deleting both names of a file at once left its watch open")


def check_stranded(watcher, above):
    deep = watcher.share / above / "deep"
    old, new = token(0), token(1)
    for folder, content in ((deep, old), (deep.with_name("deep.new"), new)):
        (folder / "child").mkdir(parents=True)
        (folder / "child" / "file").write_text(content)
    watcher.settle()
    with running("-v", f"{watcher.share}:/share", IMAGE, "inotifyd", "-", f"/share/{above}/deep/child/file:ceDM") as follower:
        check(watcher.run(f"cat /share/{above}/deep/child/file") == old, "Missing shared file before its ancestor was replaced")
        time.sleep(BOUND)
        os.rename(deep, deep.with_name("deep.old"))
        os.rename(deep.with_name("deep.new"), deep)
        eventually(lambda: "D" in docker("logs", follower))
        found = docker("logs", follower)
        check(found.startswith("e") and found.splitlines()[1].startswith("D"), f"A file watcher under a replaced directory in {above} saw {found!r}")
        check(watcher.run(f"cat /share/{above}/deep/child/file") == new, "A replaced directory served its old file")


def check_bursts(watcher):
    names = [f"burst-{index:02d}" for index in range(40)]
    watcher.seed(*names)
    watcher.run("cat /share/saves/burst-* >/dev/null")
    final = {}
    for name in names:
        final[f"/share/saves/{name}"] = token(1)
        watcher.save(name, final[f"/share/saves/{name}"])
    for index in range(2, 7):
        final["/share/saves/burst-00"] = token(index)
        watcher.save("burst-00", final["/share/saves/burst-00"])
        time.sleep(0.02)
    last = {}
    deadline = time.monotonic() + PATIENCE
    while time.monotonic() < deadline and any(last.get(path) != [content] for path, content in final.items()):
        with contextlib.suppress(queue.Empty):
            _, path, last[path] = watcher.lines.get(timeout=0.1)
    stale = sorted(path for path, content in final.items() if last.get(path) != [content])
    check(not stale, f"A burst left {len(stale)} paths without their final callback: {stale[:3]}")


def check_reconnect(watcher):
    watcher.seed("again")
    guest("kill $(pidof share)")
    content = token(1)
    watcher.save("again", content)
    watcher.expect("/share/saves/again", content, "A save during a reconnect")
    watcher.settle()
    content = token(2)
    watcher.save("again", content, True)
    watcher.expect("/share/saves/again", content, "A save after a reconnect", once=True)


def check_overflow(watcher):
    flood = watcher.share / "flood"
    content = token(1)
    try:
        with running("-v", f"{flood}:/flood", IMAGE, "inotifyd", "-", "/flood:n"):
            watcher.seed("drowned")
            guest("kill -STOP $(pidof share)")
            watcher.save("drowned", content)
            for index in range(60000):
                (flood / f"{index:05d}").touch()
    finally:
        guest("kill -CONT $(pidof share)")
    watcher.expect("/share/saves/drowned", content, "A save during an overflow", quiet=3)


def check_writer(watcher):
    busy = watcher.share / "busy"
    replace(busy / "edited", token(0))
    watcher.settle()
    with running("-v", f"{busy}:/busy", IMAGE, "sh", "-c", "i=0; while :; do echo $i >>/busy/log; i=$((i + 1)); sleep 0.005; done"):
        for index in range(12):
            content = token(index)
            saved = time.monotonic()
            (replace if index % 2 else overwrite)(busy / "edited", content)
            watcher.expect("/share/busy/edited", content, f"Save {index} beside a writing container", since=saved, quiet=0.05)
    watcher.settle()
    written = (busy / "log").read_text().split()
    check(written == [str(index) for index in range(len(written))] and len(written) > 100,
          f"The Mac holds {len(written)} container writes with a gap or a repeat")
    check(watcher.run("cat /share/busy/log").split() == written, "A container reads its own writes differently from the Mac")
    events = len(watcher.events["/share/busy/log"])
    check(0 < events <= len(written) * 1.1, f"{len(written)} container writes caused {events} events")


def check_loop(watcher):
    busy = watcher.share / "busy"
    replace(busy / "edited.cjs", MODULE % token(0))
    (busy / "loop.cjs").write_text(LOOP)
    watcher.settle()

    def boots(expected):
        eventually(lambda: (busy / "boots").exists() and (busy / "boots").read_text().count("boot") >= expected, PATIENCE)
        time.sleep(BOUND + 1)
        return (busy / "boots").read_text().count("boot")

    with running("--platform=linux/arm64", "-v", f"{watcher.share}:/share", NODE, "node", "--watch", "/share/busy/loop.cjs"):
        check(boots(1) == 1, "A service that writes a module it loads restarted itself")
        for edit in range(2, 5):
            overwrite(busy / "edited.cjs", MODULE % token(edit))
            found = boots(edit)
            check(found == edit, f"{edit - 1} Mac saves beside a service that writes its own module left {found} starts")


def check_device():
    opened = subprocess.run(["docker", "run", "--rm", "--network=none", "--device=/dev/refresh", IMAGE, "sh", "-c",
                             ": </dev/refresh"], capture_output=True, text=True, timeout=30)
    check("not permitted" in opened.stderr, f"A container without privileges opened the refresh device: {opened.stderr!r}")


class Service:
    def __init__(self, share):
        self.share = share
        (share / "reload").mkdir()
        for name in MODULES:
            (share / "reload" / f"m-{name}.cjs").write_text(MODULE % token(0))
        self.held = open(share / "reload" / "m-held.cjs", "r+b", buffering=0)
        (share / "reload" / "app.cjs").write_text(APP)
        volume = "type=volume,source=reload,target=/volume"
        docker("run", "--rm", "--network=none", "--mount", volume, IMAGE, "sh", "-ec",
               f"""mkdir /volume/reload; printf 'module.exports = "%s";\\n' {token(0)} >/volume/reload/m-again.cjs""")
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
        elif place == "share":
            for content in contents:
                (replace if replaced else overwrite)(self.share / "reload" / f"m-{name}.cjs", MODULE % content)
                time.sleep(0.02)
        else:
            target = f"/volume/reload/m-{name}.cjs"
            docker("exec", self.container, "sh", "-ec",
                   f"""printf 'module.exports = "%s";\\n' {contents[0]} >{target}.new; mv {target}.new {target}""")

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


def check_reloads(service):
    for replaced in (False, True):
        kind = "replacement" if replaced else "write"
        result = service.trial("share", {f"single-{int(replaced)}": [token(1)]}, replaced)
        check(result == ONCE, f"Single {kind}: {result}")
        burst = {f"burst-{part}": [token(1)] for part in range(3)} if replaced else {"burst": [token(part) for part in range(1, 6)]}
        result = service.trial("share", burst, replaced)
        check(result["good"] and 1 <= result["boots"] <= 5, f"Burst {kind}: {result}")
    result = service.trial("held", {"held": [token(1)]}, False)
    check(result == ONCE, f"A save to a module held open: {result}")
    served = {}
    for place, name, replaced in (("share", "again-0", False), ("share", "again-1", True), ("volume", "again", True)):
        results = [service.trial(place, {name: [token(index)]}, replaced) for index in (1, 2)]
        check(all(result["boots"] <= 1 and result["steady"] for result in results), f"Repeated saves to {place} {name}: {results}")
        served[place, replaced] = sum(result["good"] for result in results)
    check(served["share", False] == 2, "Repeated writes on the share missed a reload")
    check(served["share", True] >= served["volume", True], "Repeated replacements reloaded less often on the share than on a volume")


def check_shutdown(share):
    docker("run", "-d", "--rm", "--network=none", "-v", f"{share}:/share", IMAGE, "inotifyd", "-", "/share/saves:c")
    stopped = threading.Event()

    def save():
        while not stopped.is_set():
            replace(share / "saves" / "busy", token(0))

    writer = threading.Thread(target=save)
    writer.start()
    try:
        supalight("stop")
    finally:
        stopped.set()
        writer.join()


def main():
    with tempfile.TemporaryDirectory(dir="/tmp") as share:
        share = Path(share)
        for name in ("saves", "tree", "busy", "flood"):
            (share / name).mkdir()
        (share / "saves" / "cold").write_text("cold")
        supalight("stop")
        supalight("start")
        subprocess.run([Path(__file__).with_name("pull"), "linux/arm64", NODE], check=True)
        check_device()
        with running("-v", f"{share}:/share", IMAGE, "sh", "-c", WATCH) as container:
            watcher = Watcher(share, container)
            check_deletions(watcher)
            check_unreported(watcher)
            check_saves(watcher)
            check_ancestor(watcher)
            check_bursts(watcher)
            check_reconnect(watcher)
            check_descriptor(watcher)
            check_idle_writer(watcher)
            check_links(watcher)
            check_stranded(watcher, "tree")
            check_stranded(watcher, "flood")
            check_writer(watcher)
            check_loop(watcher)
            check_overflow(watcher)
            service = Service(share)
            try:
                check_reloads(service)
            finally:
                service.close()
        check_shutdown(share)


if __name__ == "__main__":
    main()
