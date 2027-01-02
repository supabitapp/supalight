import os
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from network import IMAGE, docker

CHECK = "local/gpu-check"


def compute(megabytes, rounds, threads, *flags):
    output = docker("run", "--rm", "--gpus=all", *flags, CHECK, "check", "/mix.spv", str(megabytes), str(rounds), str(threads))
    expected = f"right: {megabytes} MB, {rounds} rounds, {threads} threads"
    if output.splitlines()[-1] != expected:
        raise RuntimeError(f"the GPU computed {output!r} instead of {expected!r}")


def children(pid):
    found = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    return [int(child) for child in found]


def renderers():
    worker = subprocess.check_output(["pgrep", "-f", f"supalight-vm {os.environ['SUPALIGHT_HOME']} "], text=True)
    starters = children(int(worker))
    return starters, [child for starter in starters for child in children(starter)]


def wait_for(what, condition, seconds=15):
    deadline = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > deadline:
            raise RuntimeError(f"timed out waiting for {what}")
        time.sleep(0.05)


def devices():
    everything = "card0\nrenderD128"
    for flags in (["--device=/dev/dri"], ["--gpus=all"], ["--gpus=1"]):
        if docker("run", "--rm", *flags, IMAGE, "ls", "/dev/dri") != everything:
            raise RuntimeError(f"no GPU with {flags}")
    if docker("run", "--rm", IMAGE, "sh", "-c", "ls -d /dev/dri 2>/dev/null || echo none") != "none":
        raise RuntimeError("a container got the GPU without asking for it")


def survives_losing_a_process():
    container = docker("run", "-d", "--init", "--gpus=all", CHECK, "check", "/mix.spv", "16", "100000", "1")
    try:
        wait_for("a renderer", lambda: len(renderers()[1]) == 1)
        os.kill(renderers()[1][0], 9)
        if docker("wait", container) == "0":
            raise RuntimeError("a program went on without its renderer")
        compute(4, 3, 1)
        docker("start", container)
        wait_for("a renderer", lambda: len(renderers()[1]) == 1)
        os.kill(renderers()[0][0], 9)
        compute(4, 3, 1)
        if docker("inspect", "-f", "{{.State.Running}}", container) != "true":
            raise RuntimeError("a program lost its renderer with the process that started it")
    finally:
        docker("rm", "-f", container)


def main():
    docker("build", "-q", "-t", CHECK, str(Path(__file__).parent / "gpu"))
    devices()
    compute(64, 5, 2)
    compute(1, 2, 1, "--user=1000")
    with ThreadPoolExecutor(6) as pool:
        list(pool.map(lambda _: compute(8, 10, 2), range(6)))
    survives_losing_a_process()
    wait_for("the renderers to end", lambda: not renderers()[0], 20)


if __name__ == "__main__":
    main()
