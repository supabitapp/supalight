import contextlib
import ctypes
import errno
import hashlib
import http.client
import json
import os
import socket
import subprocess
import sys
import tarfile
import threading
import time

IMAGE = "alpine:3.23"
BLOCK = bytes(range(256)) * 256
RELAY = "ls /proc/$(pgrep -f '^/sbin/network relay ')/fd | wc -l"


@contextlib.contextmanager
def get(service, path):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(os.path.join(os.environ["SUPALIGHT_HOME"], service + ".sock"))
        client.sendall(f"GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode())
        with http.client.HTTPResponse(client) as reply:
            reply.begin()
            if reply.status != 200:
                raise RuntimeError(f"{service} {path} returned {reply.status}")
            yield reply


def check_streams():
    with contextlib.ExitStack() as streams:
        for _ in range(96):
            streams.enter_context(get("docker", "/events"))
        subprocess.run(["docker", "version", "--format", "{{.Server.Version}}"],
                       timeout=5, check=True)


def check_rejected_upload():
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(os.path.join(os.environ["SUPALIGHT_HOME"], "docker.sock"))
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
            if reply.status != 400 or not json.loads(reply.read())["message"]:
                raise RuntimeError("Missing build error during upload")


def check_backpressure():
    container = subprocess.check_output(
        ["docker", "create", "-i", "--pull=never", "--network=none", "alpine:3.23", "tee", "/data"],
        text=True, timeout=15).strip()
    try:
        data = os.urandom(4 * 1024 * 1024 + 17)
        echoed = subprocess.check_output(["docker", "start", "-ai", container], input=data, timeout=20)
        if echoed != data:
            raise RuntimeError("Attached stream was corrupted or truncated")
        with get("docker", f"/containers/{container}/archive?path=/data") as reply:
            time.sleep(0.2)
            with get("docker", "/_ping") as ping:
                if ping.read() != b"OK":
                    raise RuntimeError("Docker ping failed with a stalled archive")
            with tarfile.open(fileobj=reply, mode="r|") as archive:
                if archive.extractfile(archive.next()).read() != data:
                    raise RuntimeError("Archive changed after the reader resumed")
    finally:
        subprocess.run(["docker", "rm", "-f", container], check=True, timeout=15)


def worker_descriptors():
    pattern = f"supalight-vm {os.environ['SUPALIGHT_HOME']} "
    worker = int(subprocess.check_output(["pgrep", "-f", pattern], text=True))
    table = ctypes.create_string_buffer(8 * 65536)
    used = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidinfo(worker, 1, ctypes.c_uint64(0), table, len(table))
    if used <= 0:
        raise RuntimeError("Cannot list the worker's descriptors")
    return used // 8


def relay_descriptors(probe):
    return int(subprocess.check_output(["docker", "exec", probe, "sh", "-ec", RELAY], text=True, timeout=15))


@contextlib.contextmanager
def released():
    probe = subprocess.check_output(
        ["docker", "run", "-d", "--pid=host", "--privileged", "--network=none", IMAGE, "sleep", "3600"],
        text=True, timeout=30).strip()
    try:
        before = worker_descriptors(), relay_descriptors(probe)
        yield
        deadline = time.monotonic() + 15
        while (after := (worker_descriptors(), relay_descriptors(probe))) != before:
            if time.monotonic() > deadline:
                raise RuntimeError(f"Worker and relay descriptors went from {before} to {after}")
            time.sleep(0.25)
    finally:
        subprocess.run(["docker", "rm", "-f", probe], check=True, timeout=30, stdout=subprocess.DEVNULL)


def saturate(stream):
    with contextlib.suppress(OSError):
        while True:
            stream.write(BLOCK)


def upload(index):
    taken = 4096 * (index % 3)
    consumer = subprocess.Popen(
        ["docker", "run", "--rm", "-i", "--network=none", IMAGE, "sh", "-c",
         f"head -c {taken} | sha256sum; exit 37"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    writer = threading.Thread(target=saturate, args=(consumer.stdin,))
    writer.start()
    try:
        output = consumer.stdout.read()
        status = consumer.wait(timeout=30)
    finally:
        consumer.kill()
        writer.join()
    expected = hashlib.sha256((BLOCK * 2)[:taken]).hexdigest() + "  -\n"
    if status != 37 or output != expected.encode():
        raise RuntimeError(f"Saturated upload {index} returned {status} with {output!r}")


def check_saturated_uploads(cycles):
    with released():
        for index in range(cycles):
            upload(index)


if __name__ == "__main__":
    check_streams()
    check_rejected_upload()
    check_backpressure()
    check_saturated_uploads(int(sys.argv[1]) if len(sys.argv) > 1 else 50)
