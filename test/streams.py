import contextlib
import ctypes
import errno
import functools
import hashlib
import http.client
import json
import os
import socket
import subprocess
import tarfile
import threading
import time

from idle import check, connect, get
from network import IMAGE, docker

BLOCK = bytes(range(256)) * 256
LARGE = 4 * 1024 * 1024 + 17
RELAY = "ls /proc/$(pgrep -f '^/sbin/network relay ')/fd | wc -l"


def check_streams():
    with contextlib.ExitStack() as streams:
        for _ in range(96):
            streams.enter_context(get("/events"))
        subprocess.run(["docker", "version", "--format", "{{.Server.Version}}"], timeout=5, check=True)


def check_rejected_upload():
    with connect() as client:
        body = bytes(4 * 1024 * 1024)
        client.sendall("POST /build?version=invalid HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
                       f"Content-Type: application/x-tar\r\nContent-Length: {len(body)}\r\n\r\n".encode())
        try:
            client.sendall(body)
        except OSError as error:
            if error.errno not in (errno.EPIPE, errno.ECONNRESET, errno.ENOTCONN):
                raise
        with http.client.HTTPResponse(client) as reply:
            reply.begin()
            check(reply.status == 400 and json.loads(reply.read())["message"], "Missing build error during upload")


def worker_descriptors():
    pattern = f"supalight-vm {os.environ['SUPALIGHT_HOME']} "
    worker = int(subprocess.check_output(["pgrep", "-f", pattern], text=True))
    table = ctypes.create_string_buffer(8 * 65536)
    used = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidinfo(worker, 1, ctypes.c_uint64(0), table, len(table))
    check(used > 0, "Cannot list the worker's descriptors")
    return used // 8


def relay_descriptors(probe):
    return int(docker("exec", probe, "sh", "-ec", RELAY))


@contextlib.contextmanager
def released():
    probe = docker("run", "-d", "--pid=host", "--privileged", "--network=none", IMAGE, "sleep", "3600")
    try:
        before = worker_descriptors(), relay_descriptors(probe)
        yield
        deadline = time.monotonic() + 15
        while True:
            after = worker_descriptors(), relay_descriptors(probe)
            if all(now <= then for now, then in zip(after, before)):
                break
            check(time.monotonic() <= deadline, f"Worker and relay descriptors grew from {before} to {after}")
            time.sleep(0.25)
    finally:
        docker("rm", "-f", probe)


@contextlib.contextmanager
def service(*command, verb=("create", "-i")):
    container = docker(*verb, "--network=none", IMAGE, *command)
    try:
        yield container
    finally:
        docker("rm", "-f", container)


def consumer(script, **options):
    return subprocess.Popen(["docker", "run", "--rm", "-i", "--network=none", IMAGE, "sh", "-c", script],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, **options)


def saturate(write):
    with contextlib.suppress(OSError):
        while True:
            write(BLOCK)


def attach(container, options=""):
    client = connect(20)
    client.sendall(f"POST /containers/{container}/attach?stream=1&stdin=1&stdout=1&stderr=1{options} HTTP/1.1\r\n"
                   "Host: localhost\r\nUpgrade: tcp\r\nConnection: Upgrade\r\n\r\n".encode())
    head = b""
    while not head.endswith(b"\r\n\r\n"):
        byte = client.recv(1)
        check(byte, f"Attach ended inside its response: {head!r}")
        head += byte
    return client, int(head.split()[1])


def read_until(client, marker):
    data = b""
    while marker not in data:
        chunk = client.recv(65536)
        check(chunk, f"Stream ended before {marker!r}: {data[-128:]!r}")
        data += chunk


def read_all(client):
    return b"".join(iter(functools.partial(client.recv, 65536), b""))


def payload(frames):
    data = b""
    while frames:
        size = int.from_bytes(frames[4:8], "big")
        data += frames[8:8 + size]
        frames = frames[8 + size:]
    return data


def flood(client):
    client.settimeout(1)
    saturate(client.sendall)


def abandon(client, pause):
    writer = threading.Thread(target=flood, args=(client,))
    writer.start()
    time.sleep(pause)
    client.shutdown(socket.SHUT_WR)
    writer.join()


def check_backpressure():
    data = os.urandom(LARGE)
    with service("tee", "/data") as container:
        echoed = subprocess.check_output(["docker", "start", "-ai", container], input=data, timeout=20)
        check(echoed == data, "Attached stream was corrupted or truncated")
        with get(f"/containers/{container}/archive?path=/data") as reply:
            time.sleep(0.2)
            with get("/_ping") as ping:
                check(ping.read() == b"OK", "Docker ping failed with a stalled archive")
            with tarfile.open(fileobj=reply, mode="r|") as archive:
                check(archive.extractfile(archive.next()).read() == data, "Archive changed after the reader resumed")


def check_saturated_uploads():
    with released():
        for index in range(50):
            taken = 4096 * (index % 3)
            reader = consumer(f"head -c {taken} | sha256sum; exit 37", bufsize=0)
            writer = threading.Thread(target=saturate, args=(reader.stdin.write,))
            writer.start()
            try:
                output = reader.stdout.read()
                status = reader.wait(timeout=30)
            finally:
                reader.kill()
                writer.join()
            expected = hashlib.sha256((BLOCK * 2)[:taken]).hexdigest() + "  -\n"
            check(status == 37 and output == expected.encode(), f"Saturated upload {index} returned {status} with {output!r}")


def check_late_input():
    with consumer("echo ready; cat; sleep 1; echo done") as reader:
        check(reader.stdout.readline() == b"ready\n", "Missing output before any input")
        time.sleep(1)
        reader.stdin.write(b"late\n")
        reader.stdin.close()
        check(reader.stdout.read() == b"late\ndone\n", "Lost late input or output after the input closed")
        check(reader.wait(timeout=20) == 0, "Late input changed the exit status")


def check_input_after_output():
    with released(), service("echo", "finished") as container:
        client, status = attach(container)
        with client:
            check(status == 101, f"Attach returned {status}")
            docker("start", container)
            check(payload(read_all(client)) == b"finished\n", "Wrong output before the output closed")
            for _ in range(3):
                client.sendall(BLOCK)
                time.sleep(0.2)


def check_reattach():
    with released():
        with service("sh", "-c", 'while read -r line; do echo "got $line"; done', verb=("run", "-d", "-i")) as container:
            for word in ("one", "two"):
                client, _ = attach(container)
                with client:
                    client.sendall(f"{word}\n".encode())
                    read_until(client, f"got {word}\n".encode())
            client, _ = attach(container)
            with client:
                client.sendall(b"three\n")
                read_until(client, b"got three\n")
                docker("kill", "-s", "STOP", container)
                abandon(client, 0.5)
            check(docker("inspect", "-f", "{{.State.Running}}", container) == "true", "Detaching stopped the service")
        with service("cat", verb=("run", "-d", "-it")) as container:
            client, _ = attach(container, "&detachKeys=ctrl-x")
            with client:
                client.sendall(b"first\n")
                read_until(client, b"first\r\nfirst\r\n")
                client.sendall(b"\x18")
                read_all(client)
            check(docker("inspect", "-f", "{{.State.Running}}", container) == "true", "Detach keys stopped the service")
            client, _ = attach(container, "&detachKeys=ctrl-x")
            with client:
                client.sendall(b"second\n")
                read_until(client, b"second\r\nsecond\r\n")


def check_stalled_input():
    data = os.urandom(LARGE)
    with released(), consumer("sleep 2; sha256sum") as reader:
        writer = threading.Thread(target=lambda: (reader.stdin.write(data), reader.stdin.close()))
        writer.start()
        time.sleep(0.5)
        with get("/_ping") as ping:
            check(ping.read() == b"OK", "Ping failed behind a stalled upload")
        check(reader.stdout.read().decode() == hashlib.sha256(data).hexdigest() + "  -\n",
              "Stalled upload was corrupted or truncated")
        writer.join()
        check(reader.wait(timeout=20) == 0, "Stalled upload changed the exit status")


def check_rejections():
    with released():
        for _ in range(4):
            check_rejected_upload()
            client, status = attach("missing")
            with client:
                check(status == 404, f"Attaching to a missing container returned {status}")
                flood(client)


def check_simultaneous_close():
    with released():
        for step in range(8):
            with service("sh", "-c", "sleep 0.3; echo done; exit 37") as container:
                client, _ = attach(container)
                with client:
                    docker("start", container)
                    abandon(client, 0.2 + 0.03 * step)
                check(docker("wait", container) == "37", "Closing with the consumer changed its exit status")
                check(docker("logs", container) == "done", "Closing with the consumer changed its output")


def check_abandoned_upload():
    with service("sleep", "600", verb=("run", "-d", "-i")) as container:
        with released():
            client = subprocess.Popen(["docker", "attach", container], stdin=subprocess.PIPE,
                                      stdout=subprocess.DEVNULL, bufsize=0)
            writer = threading.Thread(target=saturate, args=(client.stdin.write,))
            writer.start()
            time.sleep(1)
            client.kill()
            client.wait()
            writer.join()
        check(docker("inspect", "-f", "{{.State.Running}}", container) == "true", "Abandoning an upload stopped the service")


if __name__ == "__main__":
    check_streams()
    check_backpressure()
    check_saturated_uploads()
    check_late_input()
    check_input_after_output()
    check_reattach()
    check_stalled_input()
    check_rejections()
    check_simultaneous_close()
    check_abandoned_upload()
