import os
import subprocess
import sys
import tempfile
from pathlib import Path

from idle import check
from network import IMAGE

FILL = 'tr "\\0" "\\377" </dev/zero | dd of=/data/fill bs=1M count=700 iflag=fullblock 2>/dev/null; sync; echo later >/data/later'


def main(cli):
    with tempfile.TemporaryDirectory(prefix="supalight-full.", dir="/tmp") as folder:
        image, disk = Path(folder) / "disk.dmg", Path(folder) / "disk"
        disk.mkdir()
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "1500m", "-fs", "APFS", image], check=True)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", disk, image], check=True)
        home, filler = disk / "home", disk / "filler"
        env = {**os.environ, "SUPALIGHT_HOME": str(home), "DOCKER_HOST": f"unix://{home}/docker.sock"}

        def supalight(command):
            subprocess.run([cli, command], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)

        def run(script):
            return subprocess.run(["docker", "run", "--rm", "--pull=never", "-v", "full:/data", IMAGE, "sh", "-c", script],
                                  env=env, timeout=60, capture_output=True, text=True)

        try:
            subprocess.run(["mkfile", "800m", filler], check=True)
            supalight("start")
            subprocess.run([Path(__file__).with_name("pull"), "linux/arm64", IMAGE], env=env, check=True)
            check(run("echo kept >/data/kept; sync").returncode == 0, "Could not write before the Mac's disk was full")
            check(run(FILL).returncode != 0, "Writes kept succeeding after the Mac's disk was full")
            supalight("stop")
            filler.unlink()
            supalight("start")
            check(run("cat /data/kept; echo again >/data/again").stdout == "kept\n", "Data was lost when the Mac's disk was full")
            check(run("cat /data/again").stdout == "again\n", "The disk stayed read-only after space was freed")
        finally:
            subprocess.run([cli, "stop", "--force"], env=env, timeout=60)
            subprocess.run(["hdiutil", "detach", "-quiet", "-force", disk], check=True)


if __name__ == "__main__":
    main(sys.argv[1])
