import subprocess
import time

from network import IMAGE, docker


def behind():
    """How many seconds a container's clock is behind the Mac's, within the time that asking takes."""
    asked = time.time()
    seen = float(docker("exec", "clock", "sh", "-c", "adjtimex | awk '/time.tv_sec/ {s = $2} /time.tv_usec/ {u = $2} END {printf \"%d.%06d\", s, u}'"))
    return max(asked - seen, 0) + min(time.time() - seen, 0)


def main():
    docker("run", "-d", "--name", "clock", "--privileged", "--pull=never", IMAGE, "sleep", "600")
    try:
        if abs(behind()) > 0.05:
            raise RuntimeError(f"a container's clock is {behind()} seconds behind after the start")
        for change in (-8 * 3600, 3600, -2):
            docker("exec", "clock", "date", "-s", f"@{int(time.time()) + change}")
            deadline = time.monotonic() + 5
            while abs(behind()) > 0.05:
                if time.monotonic() > deadline:
                    raise RuntimeError(f"a clock that was {change} seconds off stayed {behind()} seconds behind")
                time.sleep(0.1)
    finally:
        subprocess.run(["docker", "rm", "-f", "clock"], check=True, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
