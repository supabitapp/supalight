import contextlib
import os
import subprocess
import tempfile
import time
from pathlib import Path

from idle import check
from network import IMAGE, docker

COMPOSE = f"""
services:
  app:
    image: {IMAGE}
    pull_policy: never
    network_mode: none
    volumes:
      - ./data:/data
      - cache:/cache
    command: sh -ec 'cat /data/input > /cache/copy; cp /cache/copy /data/output'
volumes:
  cache:
"""


def run(*args, cwd=None):
    return subprocess.check_output(["docker", "run", "--rm", "--pull=never", "--network=none", *args],
                                   text=True, timeout=30, cwd=cwd).strip()


def owned(path):
    check(path.lstat().st_uid == os.getuid(), f"{path} does not belong to the Mac user")


def working_directory(project):
    (project / "from-mac").write_text("mac")
    listing = run("-v", f"{project}:/app", "-w", "/app", IMAGE, "sh", "-ec",
                  "cat from-mac; echo guest >from-guest; mkdir made; ln -s from-mac link; cat link")
    check(listing == "macmac", f"A container read {listing!r} from the working directory")
    check((project / "from-guest").read_text() == "guest\n", "The Mac missed a file the container wrote")
    check(os.readlink(project / "link") == "from-mac", "The Mac missed a symlink the container made")
    for name in ("from-guest", "made", "link"):
        owned(project / name)


def compose(project):
    (project / "compose.yaml").write_text(COMPOSE)
    (project / "data").mkdir()
    (project / "data" / "input").write_text("composed")
    command = ["docker", "compose", "--project-name", f"binds-{os.getpid()}"]
    try:
        subprocess.run([*command, "run", "--rm", "app"], check=True, cwd=project, timeout=60, capture_output=True)
        check((project / "data" / "output").read_text() == "composed", "Compose lost a file between a bind and a volume")
    finally:
        subprocess.run([*command, "down", "--volumes"], check=True, cwd=project, timeout=60, capture_output=True)


def temporary(folder, name):
    (folder / "input").write_text(name)
    reply = run("-v", f"{folder}:/shared", IMAGE, "sh", "-ec", "cat /shared/input; echo back >/shared/output")
    check(reply == name, f"A container read {reply!r} under {name}")
    check((folder / "output").read_text() == "back\n", f"The Mac missed a write under {name}")


def clock():
    zone = run("-v", "/etc/localtime:/etc/localtime:ro", IMAGE, "date", "+%z")
    check(zone == time.strftime("%z"), f"A container with the Mac's /etc/localtime is in time zone {zone}")


def missing(folder):
    source = folder / "absent" / "deeper"
    run("-v", f"{source}:/made", IMAGE, "sh", "-ec", "echo filled >/made/file")
    check(source.is_dir() and (source / "file").read_text() == "filled\n", "Docker did not create the bind source on the Mac")
    owned(source)


def single_file(folder):
    target = folder / "single"
    target.write_text("one\n")
    reply = run("-v", f"{target}:/etc/single", IMAGE, "sh", "-ec", "cat /etc/single; echo two >>/etc/single")
    check(reply == "one" and target.read_text() == "one\ntwo\n", "A file bind mount lost a read or a write")
    reply = run("-v", f"{target}:/etc/single:ro", IMAGE, "sh", "-c", "(echo three >>/etc/single) 2>/dev/null || cat /etc/single")
    check(reply == "one\ntwo" and target.read_text() == "one\ntwo\n", "A read-only file bind mount accepted a write")


def beside_volume(folder):
    volume = f"binds-{os.getpid()}"
    (folder / "seed").write_text("kept")
    try:
        run("-v", f"{volume}:/volume", "-v", f"{folder}:/bind", IMAGE, "cp", "/bind/seed", "/volume/seed")
        run("-v", f"{volume}:/volume", "-v", f"{folder}:/bind", IMAGE, "cp", "/volume/seed", "/bind/returned")
        check((folder / "returned").read_text() == "kept", "A named volume beside a bind lost its file")
        check(not (folder / "volume").exists(), "A named volume appeared on the Mac")
    finally:
        docker("volume", "rm", volume)


def fresh(folder):
    target = folder / "fresh"
    target.write_text("first")
    stamp = target.stat()
    reader = subprocess.Popen(["docker", "run", "-i", "--rm", "--pull=never", "--network=none", "-v", f"{folder}:/shared", IMAGE,
                               "sh", "-c", "while read -r _; do cat /shared/fresh; echo; done"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    with reader:
        for index in range(100):
            for replaced in (False, True):
                content = f"{index:04d}{'r' if replaced else 'w'}"
                staged = folder / "staged" if replaced else target
                staged.write_text(content)
                os.utime(staged, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                if replaced:
                    os.replace(staged, target)
                for _ in range(2):
                    reader.stdin.write("\n")
                    reader.stdin.flush()
                    reply = reader.stdout.readline().strip()
                    check(reply == content, f"A container opened {target} and read {reply!r} instead of {content!r}")


def reused(folder):
    (folder / "reused").write_text("kept")
    reads = docker("run", "--rm", "--pull=never", "--network=none", "--privileged", "-v", f"{folder}:/shared", IMAGE, "sh", "-ec", """
        cd /sys/kernel/tracing 2>/dev/null
        mount -t tracefs tracefs .
        cd "$PWD"
        echo 1 >events/fuse/fuse_request_send/enable
        for _ in first second; do
            echo >trace
            cat /shared/reused >/dev/null
            grep -c 'FUSE_READ[^A-Z]' trace || :
        done
        echo 0 >events/fuse/fuse_request_send/enable""").split()
    check(reads == ["1", "0"], f"Reading an unchanged file twice sent {reads} reads to the Mac")


def rewritten(folder):
    target = folder / "rewritten"
    target.write_text("mac")
    reply = run("-v", f"{folder}:/shared", IMAGE, "sh", "-ec", """
        cd /shared
        echo one >rewritten; cat rewritten
        echo two >rewritten; echo three >>rewritten; cat rewritten
        : >rewritten; echo four >>rewritten; cat rewritten
        echo five >staged; mv staged rewritten; echo six >>rewritten; cat rewritten""")
    check(reply.split() == ["one", "two", "three", "four", "five", "six"], f"A container rewrote {target} and read {reply!r}")
    check(target.read_text() == "five\nsix\n", f"The Mac read {target.read_text()!r} after a container rewrote {target}")


@contextlib.contextmanager
def volume(folder, kind):
    name = f"SL{os.getpid()}{kind[0]}"
    image = folder / f"{kind.split()[-1]}.dmg"
    subprocess.run(["hdiutil", "create", "-quiet", "-ov", "-size", "64m", "-fs", kind, "-volname", name, image], check=True)
    subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", image], check=True)
    try:
        yield Path("/Volumes") / name
    finally:
        subprocess.run(["hdiutil", "detach", "-quiet", "-force", f"/Volumes/{name}"], check=True)


def swapped(folder):
    for content in ("first", "second", "third"):
        with volume(folder, "APFS") as drive:
            (drive / "file").write_text(content)
            reply = run("-v", f"{drive}:/shared", IMAGE, "cat", "/shared/file")
            check(reply == content, f"A container read {reply!r} from a drive that replaced another and holds {content!r}")


def reconnected(folder):
    image = folder / "APFS.dmg"
    with volume(folder, "APFS") as drive:
        (drive / "file").write_text("before")
        container = docker("run", "-d", "--pull=never", "--network=none", "-v", f"{drive}:/shared", IMAGE, "inotifyd", "-", "/shared:c")
        try:
            time.sleep(2)
            subprocess.run(["hdiutil", "detach", "-quiet", "-force", drive], check=True)
            subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", image], check=True)
            (drive / "file").write_text("after")
            docker("restart", "-t", "0", container)
            reply = docker("exec", container, "cat", "/shared/file")
            check(reply == "after", f"A restarted container read {reply!r} from a reconnected drive")
        finally:
            docker("rm", "-f", container)


def instance_directory():
    home = Path(os.environ["SUPALIGHT_HOME"]).resolve()
    check((home / "data.raw").exists(), "This test needs the instance directory on the Mac")
    probe = 'test -z "$(ls -A "$1")"; if touch "$1/probe" 2>/dev/null; then exit 1; fi'
    run("-v", f"{home}:/state", IMAGE, "sh", "-ec", probe, "sh", "/state")
    run("-v", f"{home.parent}:/parent:ro", IMAGE, "sh", "-ec", probe, "sh", f"/parent/{home.name}")
    check(not (home / "probe").exists(), "A container wrote into the instance directory")


def main():
    build = Path(__file__).resolve().parent.parent / ".build"
    with tempfile.TemporaryDirectory(prefix="supalight binds ", dir=build) as project, \
            tempfile.TemporaryDirectory(prefix="supalight binds ", dir="/tmp") as fixed, \
            tempfile.TemporaryDirectory(prefix="supalight binds ") as scratch:
        check(str(build).startswith("/Users/") and fixed.startswith("/tmp/") and scratch.startswith("/var/folders/"),
              "This test needs a checkout under /Users and the usual Mac temporary directories")
        working_directory(Path(project))
        compose(Path(project))
        temporary(Path(fixed), "/tmp")
        temporary(Path(scratch), "$TMPDIR")
        missing(Path(fixed))
        single_file(Path(fixed))
        clock()
        beside_volume(Path(fixed))
        fresh(Path(project))
        reused(Path(project))
        with contextlib.ExitStack() as drives:
            for kind in ("HFS+", "ExFAT", "MS-DOS FAT32"):
                drive = drives.enter_context(volume(Path(fixed), kind))
                fresh(drive)
                rewritten(drive)
        swapped(Path(fixed))
        reconnected(Path(fixed))
    instance_directory()


if __name__ == "__main__":
    main()
