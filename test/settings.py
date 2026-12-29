import os
import subprocess
import sys
import tempfile
from pathlib import Path

from network import IMAGE, callback, docker, listen


def restart(**settings):
    cli = sys.argv[1]
    subprocess.run([cli, "stop"], check=True, timeout=35)
    subprocess.run([cli, "start"], check=True, timeout=35, env={**os.environ, **settings})


def host_ports():
    with listen() as permitted, listen() as blocked:
        restart(SUPALIGHT_HOST_PORTS=str(permitted.getsockname()[1]))
        callback(permitted)
        callback(blocked, allowed=False)
        callback(blocked, allowed=False, host="192.0.2.254")
        restart(SUPALIGHT_HOST_PORTS="none")
        callback(permitted, allowed=False)


def sharing():
    mount = ["--mount", "type=bind,source=/mnt/share,target=/work"]
    with tempfile.TemporaryDirectory(prefix="supalight files ") as folder:
        source = Path(folder) / "source"
        source.write_text("host")
        restart(SUPALIGHT_SHARE=folder)
        docker("run", "--rm", *mount, IMAGE, "sh", "-ec", """
            test "$(cat /work/source)" = host
            if touch /work/unexpected 2>/dev/null; then exit 1; fi
        """)
        if (Path(folder) / "unexpected").exists():
            raise RuntimeError("read-only share accepted a write")
        restart(SUPALIGHT_SHARE=folder, SUPALIGHT_SHARE_MODE="rw")
        docker("run", "--rm", *mount, IMAGE, "sh", "-ec", "echo guest > /work/destination")
        if (Path(folder) / "destination").read_text() != "guest\n":
            raise RuntimeError("guest update missing on Mac")
        restart()
        docker("run", "--rm", *mount, IMAGE, "test", "!", "-e", "/work/source")
        subprocess.run([sys.argv[1], "stop"], check=True, timeout=35)
        state = os.environ["SUPALIGHT_HOME"]
        result = subprocess.run([sys.argv[1], "start"], capture_output=True, timeout=35,
                                env={**os.environ, "SUPALIGHT_SHARE": state})
        if not result.returncode:
            raise RuntimeError("shared directory exposed the VM state")


if __name__ == "__main__":
    host_ports()
    sharing()
