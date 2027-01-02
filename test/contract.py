import contextlib
import hashlib
import http.client
import os
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / ".build/docker-tools/bin"
CLI = ROOT / ".build/supalight"
ALPINE = "alpine:3.23"
PYTHON = "python:3.14-alpine"
DEBIAN = "debian:13-slim"
SETTLE = 0.25
STABLE = 3000
CHURN = 4
LISTING = """
import os, sys, time
stable = {f"stable-{index:05d}" for index in range(int(sys.argv[1]))}
end = time.monotonic() + float(sys.argv[2])
listings = missing = repeated = 0
while time.monotonic() < end:
    names = [name for name in os.listdir("/app") if name in stable]
    listings += 1
    missing = max(missing, len(stable - set(names)))
    repeated = max(repeated, len(names) - len(set(names)))
print(listings > 2, missing, repeated)
"""
CHURNER = """
import os, sys, tempfile, time
root, seconds = sys.argv[1], float(sys.argv[2])
end = time.monotonic() + seconds
rounds = 0
while time.monotonic() < end:
    made = tempfile.mkdtemp(prefix="made-", dir=root)
    open(f"{made}/file", "w").close()
    os.rename(f"{made}/file", f"{root}/churn-{rounds % 50}")
    os.rmdir(made)
    rounds += 1
"""
LOCK = """
import fcntl, sys, time
file = open("/app/lock", "a+b")
take = {"flock": fcntl.flock, "record": fcntl.lockf}[sys.argv[1]]
try:
    take(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit("busy")
print("held", flush=True)
time.sleep(float(sys.argv[2]))
"""
MALFORMED = {
    "a bare line": b"GET /version\r\n\r\n",
    "a negative length": b"POST /containers/create HTTP/1.1\r\nHost: d\r\nContent-Length: -5\r\n\r\n",
    "an oversized length": b"POST /containers/create HTTP/1.1\r\nHost: d\r\nContent-Length: 99999999999999999999\r\n\r\n{}",
    "a bad chunk": b"POST /containers/create HTTP/1.1\r\nHost: d\r\nTransfer-Encoding: chunked\r\n\r\nZZZZ\r\n",
    "a large header": b"GET /version HTTP/1.1\r\nHost: d\r\nX-Large: " + b"a" * 2_000_000 + b"\r\n\r\n",
    "random bytes": bytes(range(256)) * 16,
}


JUMPS = """\
import ctypes, mmap, struct, time
count, size = 16000, 16
code = mmap.mmap(-1, count * size + 16, prot=mmap.PROT_READ | mmap.PROT_WRITE | mmap.PROT_EXEC)
start = ctypes.addressof(ctypes.c_char.from_buffer(code))
for n in range(count):
    code[n * size:(n + 1) * size] = b"\\x85\\xff\\x0f\\x85" + struct.pack("<i", size - 8) + b"\\x48\\xff\\xc6\\xff\\x24\\xf2\\x90\\x90"
code[count * size] = 0xC3
table = (ctypes.c_uint64 * (count + 1))(*(start + n * size for n in range(count + 1)))
began = time.monotonic()
ctypes.CFUNCTYPE(None, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p)(start)(0, 0, ctypes.addressof(table))
print(time.monotonic() - began < 8)
"""

class Contract(unittest.TestCase):
    def setUp(self):
        self.engine = os.environ.get("CONTRACT_HOST")
        if self.engine:
            if not Path(self.engine.removeprefix("unix://")).is_socket():
                self.fail(f"CONTRACT_HOST is not a Unix socket: {self.engine}")
            folder = os.environ.get("CONTRACT_FOLDER", "/tmp")
            self.home = self.project = Path(tempfile.mkdtemp(prefix="contract.", dir=folder))
            self.addCleanup(shutil.rmtree, self.home)
            self.env = {"PATH": os.environ["PATH"], "HOME": str(self.home), "DOCKER_HOST": self.engine}
            return
        self.home = Path(tempfile.mkdtemp(prefix="contract.", dir="/tmp"))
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

    def pull(self, image, platform="linux/arm64"):
        subprocess.run([ROOT / "test/pull", platform, image], env=self.env, check=True, timeout=180)

    def docker(self, *args):
        result = subprocess.run(["docker", *args], cwd=self.project, env=self.env, timeout=60,
                                capture_output=True, text=True)
        if result.returncode:
            self.fail(f"docker {' '.join(args)} exited {result.returncode}\n{result.stdout}{result.stderr}")
        return result.stdout.strip()

    def start(self, *args):
        container = self.docker("run", "-d", *args)
        self.addCleanup(self.attempt, "rm", "-f", container)
        return container

    def attempt(self, *args):
        return subprocess.run(["docker", *args], cwd=self.project, env=self.env, timeout=60, capture_output=True, text=True)

    def eventually(self, probe, patience=5):
        deadline = time.monotonic() + patience
        while not (found := probe()) and time.monotonic() < deadline:
            time.sleep(0.05)
        return found


class Filesystem(Contract):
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
        self.assertTrue(self.eventually(lambda: self.docker("logs", writer) == "locked", patience=10), "Writer failed to acquire lock")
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

    def test_recreate_after_unlink(self):
        self.pull(ALPINE)
        reader, source = self.start("-v", f"{self.project}:/app", ALPINE, "sleep", "300"), self.project / "source"
        source.write_text("before")
        self.docker("exec", reader, "cat", "/app/source")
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


class Ports(Contract):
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


class Compose(Contract):
    def test_healthy_dependency(self):
        self.pull(PYTHON)
        self.env["IMAGE"] = PYTHON
        self.env["PORT"] = str(free_port())
        shutil.copy(ROOT / "test/contract/compose.yaml", self.project)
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


class BuildKit(Contract):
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


class Intel(Contract):
    def test_image_runs(self):
        self.pull(PYTHON, "linux/amd64")
        script = "import hashlib, platform; print(platform.machine(), hashlib.sha256(b'intel').hexdigest())"
        output = self.docker("run", "--rm", "--pull=never", "--platform", "linux/amd64", PYTHON, "python", "-c", script)
        self.assertEqual(output, f"x86_64 {hashlib.sha256(b'intel').hexdigest()}")

    def test_build(self):
        self.pull(ALPINE, "linux/amd64")
        (self.project / "Dockerfile").write_text(f"FROM {ALPINE}\nRUN uname -m > /machine\n")
        self.docker("build", "--platform", "linux/amd64", "-t", "intel", ".")
        self.assertEqual(self.docker("image", "inspect", "-f", "{{.Architecture}}", "intel"), "amd64")
        self.assertEqual(self.docker("run", "--rm", "--platform", "linux/amd64", "intel", "cat", "/machine"), "x86_64")

    def test_code_of_many_jumps(self):
        self.pull(PYTHON, "linux/amd64")
        output = self.docker("run", "--rm", "--pull=never", "--platform", "linux/amd64", PYTHON, "python", "-c", JUMPS)
        self.assertEqual(output, "True", "the kind of code that a browser's engine has took more than 8 seconds")


class Testcontainers(Contract):
    def setUp(self):
        super().setUp()
        self.pull(PYTHON)
        self.pull("testcontainers/ryuk:0.14.0")
        package = "testcontainers@12.0.4"
        tools = ROOT / ".build/contract" / package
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

    def test_guest_socket(self):
        self.env["TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE"] = "/var/run/docker.sock"
        script = ROOT / "test/contract/testcontainers.cjs"
        client = subprocess.run(["node", script, PYTHON], env=self.env, capture_output=True, text=True, timeout=100)
        self.assertEqual(client.returncode, 0, client.stderr)
        identifier = client.stdout.strip()
        self.assertRegex(identifier, "^[0-9a-f]{64}$")
        gone = self.eventually(lambda: identifier not in self.docker("ps", "-aq", "--no-trunc").splitlines(), patience=30)
        self.assertTrue(gone, f"Ryuk left {identifier} behind after client exit")


class Files(Contract):
    def reader(self, image=ALPINE):
        self.pull(image)
        return self.start("-v", f"{self.project}:/app", image, "sleep", "300")

    def test_read_after_file_grows(self):
        reader = self.reader()
        for index, looked in enumerate(("stat /app/{}", "ls -l /app", "cat /app/{}")):
            with self.subTest(looked=looked):
                name = f"grown-{index}"
                (self.project / name).write_text("short")
                self.docker("exec", reader, "sh", "-c", looked.format(name))
                (self.project / name).write_text("a longer file")
                self.assertEqual(self.docker("exec", reader, "cat", f"/app/{name}"), "a longer file")

    def test_renamed_folder(self):
        reader = self.reader()
        (self.project / "old").mkdir()
        (self.project / "old/file").write_text("kept")
        self.docker("exec", reader, "cat", "/app/old/file")
        (self.project / "old").rename(self.project / "new")
        time.sleep(SETTLE)
        self.assertNotEqual(self.attempt("exec", reader, "cat", "/app/old/file").returncode, 0)
        self.assertEqual(self.docker("exec", reader, "cat", "/app/new/file"), "kept")

    def test_replaced_folder(self):
        reader = self.reader()
        folder = self.project / "dist"
        folder.mkdir()
        (folder / "before").touch()
        self.assertEqual(self.docker("exec", reader, "ls", "/app/dist"), "before")
        shutil.rmtree(folder)
        folder.mkdir()
        (folder / "after").touch()
        time.sleep(SETTLE)
        self.assertEqual(self.docker("exec", reader, "ls", "/app/dist"), "after")

    def test_append_after_replacement(self):
        reader = self.reader()
        target = self.project / "log"
        target.write_text("one\n")
        self.docker("exec", reader, "cat", "/app/log")
        staged = self.project / "staged"
        staged.write_text("two\n")
        staged.replace(target)
        self.docker("exec", reader, "sh", "-c", "echo three >>/app/log")
        self.assertEqual(target.read_text(), "two\nthree\n")

    def churned(self, root, churner):
        reader = self.reader(PYTHON)
        for index in range(STABLE):
            (self.project / f"stable-{index:05d}").touch()
        with subprocess.Popen([*churner(reader), "-c", CHURNER, root, str(CHURN + 2)], env=self.env) as churn:
            result = self.docker("exec", reader, "python", "-c", LISTING, str(STABLE), str(CHURN))
            self.assertIsNone(churn.poll(), "Nothing changed the folder during the listings")
            churn.terminate()
        enough, missing, repeated = result.split()
        self.assertEqual(enough, "True")
        self.assertEqual((int(missing), int(repeated)), (0, 0), "Files that never changed were missing or repeated")

    def test_listing_while_mac_writes(self):
        self.churned(self.project, lambda reader: [sys.executable])

    def test_listing_while_container_writes(self):
        self.churned("/app", lambda reader: ["docker", "exec", reader, "python"])

    def test_locks_between_containers(self):
        self.pull(PYTHON)
        command = ["-v", f"{self.project}:/app", PYTHON, "python", "-c", LOCK]
        for kind in ("flock", "record"):
            with self.subTest(kind=kind):
                holder = self.start(*command, kind, "300")
                self.assertTrue(self.eventually(lambda holder=holder: self.docker("logs", holder) == "held"))
                self.assertEqual(self.attempt("run", "--rm", *command, kind, "0").stderr.strip(), "busy")
                self.docker("kill", holder)
                self.assertEqual(self.docker("run", "--rm", *command, kind, "0"), "held")

    def test_create_unreadable_file(self):
        self.pull(PYTHON)
        script = """
import os
os.close(os.open("/app/lock", os.O_CREAT | os.O_EXCL | os.O_RDONLY, 0))
print(oct(os.stat("/app/lock").st_mode & 0o777))
os.unlink("/app/lock")
"""
        for user in ("0", "1000"):
            with self.subTest(user=user):
                mode = self.docker("run", "--rm", "--user", user, "-v", f"{self.project}:/app", PYTHON, "python", "-c", script)
                self.assertEqual(mode, "0o0")
                self.assertFalse((self.project / "lock").exists())

    def test_memory_map_reaches_mac(self):
        self.pull(PYTHON)
        self.docker("run", "--rm", "-v", f"{self.project}:/app", PYTHON, "python", "-c", """
import mmap
with open("/app/mapped", "w+b") as file:
    file.truncate(4096)
    with mmap.mmap(file.fileno(), 4096) as memory:
        memory[:6] = b"mapped"
""")
        self.assertEqual((self.project / "mapped").read_bytes()[:6], b"mapped")

    def test_modes_survive_editing(self):
        reader = self.reader(DEBIAN)
        for mode in (0o644, 0o755):
            with self.subTest(mode=oct(mode)):
                script = self.project / f"script-{mode:o}"
                script.write_text("before\n")
                script.chmod(mode)
                self.docker("exec", "-w", "/app", reader, "sh", "-ec", "sed -i s/before/after/ $0; cp -p $0 $0.copy", script.name)
                self.assertEqual(script.read_text(), "after\n")
                self.assertEqual(oct(script.stat().st_mode & 0o777), oct(mode))
                self.assertEqual(oct(Path(f"{script}.copy").stat().st_mode & 0o777), oct(mode))

    def test_file_names(self):
        reader = self.reader(PYTHON)
        names = ["hello world", "snow\u2603man", "caf\u00e9", "nai\u0308ve", "-dash", 'quo"te']
        for name in names:
            (self.project / name).write_text(name)
        script = "import os; print(sorted((name, open(f'/app/{name}').read()) for name in os.listdir('/app')))"
        self.assertEqual(self.docker("exec", reader, "python", "-c", script), str(sorted((name, name) for name in names)))


class Watching(Contract):
    def watch(self, name):
        container = self.start("-v", f"{self.project}:/app", ALPINE, "inotifyd", "-", f"/app/{name}:cweD")
        self.assertTrue(self.eventually(lambda: "inotifyd" in self.docker("top", container)))
        return container

    def events(self, container):
        return "".join(line.split("\t")[0] for line in self.docker("logs", container).splitlines())

    def setUp(self):
        super().setUp()
        self.pull(ALPINE)
        self.target = self.project / "file"
        self.target.write_text("before")

    def replace(self):
        staged = self.project / "staged"
        staged.write_text("after")
        staged.replace(self.target)

    def test_save_soon_after_start(self):
        for kind, save, wanted in (("write", lambda: self.target.write_text("after"), "c"), ("replace", self.replace, "D")):
            with self.subTest(kind=kind):
                self.target.write_text("before")
                watcher = self.watch("file")
                time.sleep(0.3)
                save()
                reported = self.eventually(lambda watcher=watcher, wanted=wanted: wanted in self.events(watcher))
                self.assertTrue(reported, "The save was never reported")

    def test_save_before_start(self):
        watcher = self.watch("file")
        time.sleep(2.5)
        self.assertEqual(self.events(watcher), "", "A save from before the watch was reported")

    def test_replacement_changes_attributes(self):
        watcher = self.watch("file")
        time.sleep(2.5)
        self.replace()
        self.assertTrue(self.eventually(lambda: "D" in self.events(watcher)))
        self.assertIn("eD", self.events(watcher))


class Engine(Contract):
    def setUp(self):
        super().setUp()
        self.pull(ALPINE)

    def test_process_list(self):
        container = self.start("--init", ALPINE, "sleep", "300")
        for options, titles in (
            ((), ["UID", "PID", "PPID", "C", "STIME", "TTY", "TIME", "CMD"]),
            (("aux",), ["USER", "PID", "%CPU", "%MEM", "VSZ", "RSS", "TTY", "STAT", "START", "TIME", "COMMAND"]),
            (("-o", "pid,cmd"), ["PID", "CMD"]),
        ):
            with self.subTest(options=options):
                self.assertEqual(self.docker("top", container, *options).splitlines()[0].split(), titles)

    def test_exit_codes(self):
        for command, code in (
            (("sh", "-c", "exit 7"), 7),
            (("sh", "-c", "sh -c 'kill -9 $$'; exit $?"), 137),
            (("/etc/passwd",), 126),
            (("/etc",), 126),
            (("absent",), 127),
            (("/absent",), 127),
        ):
            with self.subTest(command=command):
                self.assertEqual(self.attempt("run", "--rm", ALPINE, *command).returncode, code)

    def test_swarm(self):
        self.addCleanup(self.attempt, "swarm", "leave", "--force")
        self.docker("swarm", "init")
        self.docker("service", "create", "--name", "web", "--replicas", "2", ALPINE, "sleep", "300")
        self.assertEqual(self.docker("service", "ls", "--format", "{{.Name}} {{.Replicas}}"), "web 2/2")

    def test_mount_propagation(self):
        (self.project / "nested").mkdir()
        bind = f"type=bind,src={self.project},dst=/app,bind-propagation="
        receiver = self.start("--mount", bind + "rslave", ALPINE, "sleep", "300")
        self.start("--privileged", "--mount", bind + "rshared", ALPINE, "sh", "-ec",
                   "mount -t tmpfs none /app/nested; echo mounted >/app/nested/file; exec sleep 300")
        self.assertTrue(self.eventually(lambda: self.attempt("exec", receiver, "cat", "/app/nested/file").stdout == "mounted\n"))

    def test_memory_map_limit(self):
        limit = int(self.docker("run", "--rm", ALPINE, "cat", "/proc/sys/vm/max_map_count"))
        self.assertGreaterEqual(limit, 262144, "Elasticsearch refuses to start below this documented minimum")

    def test_published_port_from_host_network(self):
        server = self.start("-p", "127.0.0.1::8080", ALPINE, "sh", "-c", "while :; do echo ready | nc -l -p 8080; done")
        port = self.docker("port", server, "8080/tcp").rpartition(":")[2]
        for host in ("127.0.0.1", "localhost"):
            with self.subTest(host=host):
                reply = self.attempt("run", "--rm", "--network=host", ALPINE, "nc", "-w", "3", host, port)
                self.assertEqual(reply.stdout, "ready\n", reply.stderr)

    def test_first_loop_device(self):
        mounted = self.docker("run", "--rm", "--privileged", ALPINE, "sh", "-ec", """
            truncate -s 8M /image
            losetup $(losetup -f) /image
            losetup -a""")
        self.assertIn("/image", mounted)

    def exchange(self, request):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(10)
            client.connect(self.env["DOCKER_HOST"].removeprefix("unix://"))
            try:
                client.sendall(request)
                return b"".join(iter(lambda: client.recv(65536), b""))
            except (BrokenPipeError, ConnectionResetError):
                return b""

    def test_requests_on_one_connection(self):
        ping = b"GET /_ping HTTP/1.1\r\nHost: d\r\n"
        reply = self.exchange(ping + b"\r\n" + ping + b"Connection: close\r\n\r\n")
        self.assertEqual(reply.count(b"HTTP/1.1 200 OK"), 2)

    def test_malformed_requests(self):
        for name, request in MALFORMED.items():
            with self.subTest(name=name):
                self.assertNotIn(b" 200 OK", self.exchange(request))
                self.docker("version")

    def test_host_closes_first(self):
        self.pull(PYTHON)
        with socket.create_server(("127.0.0.1", 0)) as server:
            def answer():
                peer, _ = server.accept()
                with peer:
                    peer.sendall(b"complete")
            threading.Thread(target=answer, daemon=True).start()
            address = ("host.docker.internal", server.getsockname()[1])
            reply = self.docker("run", "--rm", PYTHON, "python", "-c",
                                f"import socket; print(socket.create_connection({address}, 5).makefile().read())")
        self.assertEqual(reply, "complete")

    def test_ping_host(self):
        self.docker("run", "--rm", ALPINE, "ping", "-c", "1", "-W", "5", "host.docker.internal")


class Crash(Contract):
    def setUp(self):
        if os.environ.get("CONTRACT_HOST"):
            self.skipTest("Needs an engine this suite may kill")
        super().setUp()

    def start_engine(self):
        return subprocess.run([CLI, "start"], env=self.env, timeout=60, capture_output=True).returncode == 0

    def crash(self):
        for process in subprocess.check_output(["lsof", "-t", self.home / "vm/data.raw"], text=True).split():
            os.kill(int(process), signal.SIGKILL)
        self.assertTrue(self.eventually(self.start_engine, patience=30), "The engine did not start after a crash")

    def python(self):
        result = self.attempt("run", "--rm", "--pull=never", PYTHON, "python", "-c", "print('intact')")
        self.assertEqual(result.stdout, "intact\n", result.stderr)

    def test_image_survives(self):
        self.pull(PYTHON)
        self.crash()
        self.python()

    def test_image_can_be_fetched_again(self):
        self.pull(PYTHON)
        self.crash()
        self.pull(PYTHON)
        self.python()

    def test_build_survives(self):
        self.pull(ALPINE)
        (self.project / "Dockerfile").write_text(
            f"FROM {ALPINE}\nRUN head -c 8000000 /dev/urandom >/file && sha256sum /file >/sum\n")
        self.docker("build", "-t", "built", ".")
        self.crash()
        for stage in ("after the crash", "after building again"):
            with self.subTest(stage=stage):
                result = self.attempt("run", "--rm", "--pull=never", "built", "sha256sum", "-c", "/sum")
                self.assertEqual(result.returncode, 0, result.stderr)
            self.docker("build", "-t", "built", ".")

    def test_synced_volume(self):
        self.pull(ALPINE)
        script = "head -c 8000000 /dev/urandom >/data/file; sha256sum /data/file >/data/sum; sync"
        self.docker("run", "--rm", "-v", "kept:/data", ALPINE, "sh", "-ec", script)
        self.crash()
        self.attempt("rmi", "-f", ALPINE)
        self.pull(ALPINE)
        self.docker("run", "--rm", "-v", "kept:/data", ALPINE, "sha256sum", "-c", "/data/sum")


if __name__ == "__main__":
    unittest.main(verbosity=2)
