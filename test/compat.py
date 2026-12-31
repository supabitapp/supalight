import contextlib
import errno
import http.client
import os
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / ".build/docker-tools/bin"
CLI = ROOT / ".build/supalight"
ALPINE = "alpine:3.23"
PYTHON = "python:3.14-alpine"


class Compatibility(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp(prefix="compat.", dir="/tmp"))
        state = self.home / "vm"
        self.env = {
            "PATH": f"{TOOLS}:{os.environ['PATH']}",
            "HOME": str(self.home),
            "SUPALIGHT_HOME": str(state),
            "DOCKER_HOST": f"unix://{state}/docker.sock",
            "DOCKER_CONFIG": str(self.home / ".docker"),
        }
        self.addCleanup(self.shutdown)
        self.project = self.home / "project"
        self.project.mkdir(mode=0o755)
        plugins = self.home / ".docker/cli-plugins"
        plugins.mkdir(parents=True)
        for name in ("docker-compose", "docker-buildx"):
            (plugins / name).symlink_to(TOOLS / name)
        subprocess.run([CLI, "start"], env=self.env, check=True, timeout=60, stdout=subprocess.DEVNULL)

    def shutdown(self):
        try:
            subprocess.run([CLI, "stop"], env=self.env, check=True, timeout=60)
        except (OSError, subprocess.SubprocessError) as error:
            raise RuntimeError(f"Could not stop the VM. State left at {self.home}") from error
        shutil.rmtree(self.home)

    def pull(self, image):
        subprocess.run([ROOT / "test/pull", "linux/arm64", image], env=self.env, check=True, timeout=180)

    def docker(self, *args):
        result = subprocess.run(["docker", *args], cwd=self.project, env=self.env, timeout=60,
                                capture_output=True, text=True)
        if result.returncode:
            self.fail(f"docker {' '.join(args)} exited {result.returncode}\n{result.stdout}{result.stderr}")
        return result.stdout.strip()


class Filesystem(Compatibility):
    def test_nested_dependencies(self):
        self.pull(ALPINE)
        modules = self.project / "node_modules"
        modules.mkdir()
        (modules / "host").write_text("mac")
        run = ["run", "--rm", "-v", f"{self.project}:/app", "-v", "deps:/app/node_modules", "-w", "/app", ALPINE]
        self.docker(*run, "sh", "-ec", "test ! -e node_modules/host && echo linux > node_modules/guest")
        self.assertEqual(self.docker(*run, "cat", "node_modules/guest"), "linux")
        self.assertEqual(list(modules.iterdir()), [modules / "host"])
        self.assertEqual((modules / "host").read_text(), "mac")

    def test_nonroot_project(self):
        self.pull(ALPINE)
        run = ["run", "--rm", "--user", "1000:1000", "-v", f"{self.project}:/app", "-w", "/app", ALPINE]
        script = "#!/bin/sh\necho ready\n"
        self.docker(*run, "sh", "-ec", 'printf %s "$1" > task && chmod +x task', "sh", script)
        self.assertEqual(self.docker(*run, "./task"), "ready")
        task = self.project / "task"
        self.assertEqual(task.read_text(), script)
        self.assertEqual(task.stat().st_uid, os.getuid())

    def test_sqlite_writer_recovery(self):
        self.pull(PYTHON)
        bind = ["-v", f"{self.project}:/app", "-w", "/app", PYTHON, "python", "-c"]
        connect = "import sqlite3; db = sqlite3.connect('app.db', timeout=0)\n"
        writer = self.docker("run", "-d", *bind, connect + """
import time
db.execute("CREATE TABLE log(value)")
db.execute("INSERT INTO log VALUES ('committed')")
db.commit()
db.execute("BEGIN IMMEDIATE")
db.execute("INSERT INTO log VALUES ('unfinished')")
print("locked", flush=True)
time.sleep(120)
""")
        deadline = time.monotonic() + 10
        while self.docker("logs", writer) != "locked":
            if time.monotonic() >= deadline:
                self.fail(f"Writer failed to acquire lock: {self.docker('logs', writer)}")
            time.sleep(0.1)
        result = self.docker("run", "--rm", *bind, connect + """
print(db.execute("SELECT value FROM log").fetchall())
try:
    db.execute("BEGIN IMMEDIATE")
except sqlite3.OperationalError as error:
    print(error.sqlite_errorname)
""")
        self.assertEqual(result, "[('committed',)]\nSQLITE_BUSY")
        self.docker("kill", writer)
        self.docker("run", "--rm", *bind, connect + """
db.execute("BEGIN IMMEDIATE")
db.execute("INSERT INTO log VALUES ('recovered')")
db.commit()
""")
        with contextlib.closing(sqlite3.connect(self.project / "app.db")) as db:
            rows = db.execute("SELECT value FROM log ORDER BY rowid").fetchall()
            self.assertEqual(rows, [("committed",), ("recovered",)])

    def shared_reader(self):
        self.pull(ALPINE)
        source = self.project / "source"
        source.write_text("before")
        reader = self.docker("run", "-d", "--stop-timeout=1", "-v", f"{self.project}:/app", ALPINE, "sleep", "120")
        self.assertEqual(self.docker("exec", reader, "cat", "/app/source"), "before")
        return source, reader

    def test_atomic_save(self):
        source, reader = self.shared_reader()
        previous = "before"
        for value in ("a longer replacement", "new", "end"):
            saved = self.project / "saved"
            saved.write_text(value)
            saved.replace(source)
            deadline = time.monotonic() + 5
            while True:
                actual = self.docker("exec", reader, "cat", "/app/source")
                self.assertIn(actual, (previous, value))
                if actual == value or time.monotonic() >= deadline:
                    break
                time.sleep(0.1)
            self.assertEqual(actual, value)
            previous = value

    def test_recreate_after_unlink(self):
        source, reader = self.shared_reader()
        source.unlink()
        self.docker("exec", reader, "sh", "-ec", """
for i in $(seq 50); do
    test -e /app/source || break
    sleep .1
done
set -C
echo recreated > /app/source
""")
        self.assertEqual(source.read_text(), "recreated\n")


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Ports(Compatibility):
    def test_auto_publish_with_busy_mac_port(self):
        self.pull(ALPINE)
        limits = self.docker("run", "--rm", "--network=host", ALPINE, "cat", "/proc/sys/net/ipv4/ip_local_port_range")
        first = int(limits.split()[0])
        with socket.socket() as busy:
            try:
                busy.bind(("127.0.0.1", first))
                busy.listen()
            except OSError as error:
                if error.errno != errno.EADDRINUSE:
                    raise
            server = self.docker("run", "-d", "--stop-timeout=1", "-p", "127.0.0.1::8080", ALPINE, "sleep", "60")
            self.assertNotEqual(self.docker("port", server, "8080/tcp"), f"127.0.0.1:{first}")

    def test_replace_service(self):
        self.pull(ALPINE)
        stable = free_port()
        self.docker("run", "-d", "--stop-timeout=1", "-p", f"127.0.0.1:{stable}:8080",
                    ALPINE, "nc", "-l", "-p", "8080", "-e", "cat")
        port = free_port()
        with socket.create_connection(("127.0.0.1", stable), timeout=5) as client, client.makefile("rb") as stream:
            client.sendall(b"before\n")
            self.assertEqual(stream.readline(), b"before\n")
            for version in ("one", "two", "three"):
                server = self.docker("run", "-d", "-p", f"127.0.0.1:{port}:8080", ALPINE,
                                     "sh", "-ec", f"while :; do echo {version} | nc -l -p 8080; done")
                with socket.create_connection(("127.0.0.1", port), timeout=5) as probe:
                    probe.shutdown(socket.SHUT_WR)
                    self.assertEqual(probe.makefile("rb").readline(), f"{version}\n".encode())
                reply = self.docker("run", "--rm", ALPINE, "nc", "-w", "3", "host.docker.internal", str(port))
                self.assertEqual(reply, version)
                self.docker("rm", "-f", server)
                payload = f"after {version}\n".encode()
                client.sendall(payload)
                self.assertEqual(stream.readline(), payload)


class Compose(Compatibility):
    def test_healthy_dependency(self):
        self.pull(PYTHON)
        self.env["IMAGE"] = PYTHON
        self.env["PORT"] = str(free_port())
        shutil.copy(ROOT / "test/compat/compose.yaml", self.project)
        public = self.project / "public"
        public.mkdir()
        (public / "marker").write_text("origin response")
        self.docker("compose", "up", "--wait", "--wait-timeout", "30")
        address = self.docker("compose", "port", "web", "8080")
        self.assertEqual(address, f"127.0.0.1:{self.env['PORT']}")
        with contextlib.closing(http.client.HTTPConnection(address, timeout=5)) as client:
            client.request("GET", "/")
            response = client.getresponse()
            self.assertEqual(response.status, 200)
            self.assertEqual(response.read(), b"origin response")
        self.docker("compose", "down", "--timeout", "1")
        with self.assertRaises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", int(self.env["PORT"])), timeout=2).close()


class BuildKit(Compatibility):
    def test_local_rebuild(self):
        (self.project / "Dockerfile").write_text("FROM scratch\nCOPY . /\n")
        (self.project / ".dockerignore").write_text("private\n")
        (self.project / "private").write_bytes(b"excluded")
        for generation in (1, 2):
            content = bytes([generation, 0, 255]) * 65536
            (self.project / "payload").write_bytes(content)
            output = self.home / f"export-{generation}"
            self.docker("buildx", "build", "--builder", "default", "--network=none",
                        "--output", f"type=local,dest={output}", ".")
            self.assertFalse((output / "private").exists())
            self.assertEqual((output / "payload").read_bytes(), content)


class Testcontainers(Compatibility):
    def setUp(self):
        super().setUp()
        self.pull(PYTHON)
        self.pull("testcontainers/ryuk:0.14.0")
        package = "testcontainers@12.0.4"
        tools = ROOT / ".build/compat" / package
        node = Path(subprocess.check_output(["node", "-p", "process.execPath"], text=True).strip())
        self.env["PATH"] = f"{node.parent}:{self.env['PATH']}"
        self.env["NODE_PATH"] = str(tools / "node_modules")
        ready = tools / ".ready"
        if not ready.exists():
            tools.mkdir(parents=True, exist_ok=True)
            subprocess.run(["npm", "install", "--prefix", tools, "--no-save", "--ignore-scripts",
                            "--no-package-lock", "--no-audit", "--no-fund", "--no-update-notifier", package],
                           env=self.env, check=True, timeout=120, stdout=subprocess.DEVNULL)
            ready.touch()

    def workflow(self):
        script = ROOT / "test/compat/testcontainers.cjs"
        client = subprocess.run(["node", script, PYTHON], env=self.env, capture_output=True, text=True, timeout=100)
        self.assertEqual(client.returncode, 0, client.stderr)
        identifier = client.stdout.strip()
        self.assertRegex(identifier, "^[0-9a-f]{64}$")
        deadline = time.monotonic() + 30
        while identifier in self.docker("ps", "-aq", "--no-trunc").splitlines():
            if time.monotonic() >= deadline:
                self.fail(f"Ryuk left {identifier} behind after client exit")
            time.sleep(0.25)

    def test_default_socket(self):
        self.workflow()

    def test_guest_socket(self):
        self.env["TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE"] = "/var/run/docker.sock"
        self.workflow()


if __name__ == "__main__":
    unittest.main(verbosity=2)
