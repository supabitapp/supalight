import os
import shutil
import subprocess
import sys
import tempfile
import time

from idle import check
from network import IMAGE


def survives(docker, images, earlier):
    listed = docker("image", "ls", "--format", "{{.Repository}}:{{.Tag}}").split()
    for image in images:
        check(image in listed, f"{image} is missing from {listed}")
        docker("rm", docker("create", "--pull=never", image, "true"))
    ctr = "ctr -a /run/docker/containerd/containerd.sock -n moby"
    left = docker("run", "--rm", "--pull=never", "--privileged", "--pid=host", IMAGE, "nsenter", "-t", "1", "-m", "--",
                  "sh", "-ec", f"snapshots=$({ctr} snapshots ls); leases=$({ctr} leases ls -q); "
                  "ls -d /var/lib/supalight 2>/dev/null || :; echo \"$snapshots\" | grep ^/run/tasks/ || :; "
                  "echo \"$leases\" | grep -e ^/run/tasks/ -e ^supalight- || :")
    check(not left, f"the removed run command left {left!r}")
    known = docker("run", "--rm", "--pull=never", "-v", "fixture:/data:ro", IMAGE, "cat", "/data/known")
    check(known == "fixture-volume-v1", f"the volume holds {known!r}")
    check(docker("inspect", "-f", "{{.State.Status}}", "stopped") == "exited", "the stopped container is not stopped")
    check("A /marker" in docker("diff", "stopped").splitlines(), "the stopped container lost its files")
    check(docker("start", "-a", "stopped") == "stopped-ran", "the stopped container did not print its output")
    for _ in range(100):
        state = docker("inspect", "-f", "{{.State.Running}} {{.HostConfig.RestartPolicy.Name}}", "restarts")
        if state == "true always":
            break
        time.sleep(0.1)
    check(state == "true always", f"the restart policy left its container at {state!r}")
    boots = int(docker("exec", "restarts", "sh", "-c", "wc -l </data/boots"))
    check(boots > earlier, f"the restarted container ran {boots} times, expected more than {earlier}")
    return boots


def main(cli, saved, *images):
    home = tempfile.mkdtemp(prefix="supalight-upgrade.", dir="/tmp")
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("SUPALIGHT_", "DOCKER_")) and key != "BUILDX_BUILDER"}
    env["SUPALIGHT_HOME"] = home

    def supalight(command):
        return subprocess.run([cli, command], env=env, check=True, timeout=60, capture_output=True, text=True).stdout.strip()

    def docker(*args):
        return subprocess.check_output(["docker", *args], env=env, text=True, timeout=60).strip()

    try:
        for name in ("data.raw", "mac-address"):
            subprocess.run(["cp", "-c", os.path.join(saved, name), home], check=True, timeout=60)
        env["DOCKER_HOST"] = supalight("socket")
        boots = 0
        for _ in range(2):
            supalight("start")
            boots = survives(docker, [IMAGE, *images], boots)
            supalight("stop")
    except BaseException:
        subprocess.run([cli, "stop"], env=env, timeout=60)
        print(f"State left at {home}", file=sys.stderr)
        raise
    shutil.rmtree(home)
    print(f"{saved} survives two boots")


if __name__ == "__main__":
    main(*sys.argv[1:])
