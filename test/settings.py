import os
import subprocess
import sys

from network import callback, listen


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


if __name__ == "__main__":
    host_ports()
