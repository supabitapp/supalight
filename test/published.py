import json
import os
import socket
import struct
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, suppress
from ipaddress import ip_network

from network import IMAGE, docker


def lease():
    network = docker("network", "create", "--internal", f"lease-{os.getpid()}")
    try:
        config = json.loads(docker("network", "inspect", network))[0]["IPAM"]["Config"][0]
        docker("run", "--rm", "--pull=never", "--privileged", "--pid=host", "--network", network,
               IMAGE, "sh", "-ec", """
            interface=eth0 router=$1 dns=$1 subnet=$2
            ip=$(ip -4 addr show dev eth0 | awk '/inet / {split($2, a, "/"); print a[1]}')
            set -- bound
            . /proc/1/root/sbin/lease
            set -- renew
            . /proc/1/root/sbin/lease
            ip addr add 192.0.2.97/32 dev eth0
            set -- deconfig
            . /proc/1/root/sbin/lease
            if ip -4 addr show dev eth0 | grep -Fq "inet $ip/"; then exit 1; fi
            if ip route show default | grep -Fq "via $router "; then exit 1; fi
            ip -4 addr show dev eth0 | grep -Fq 192.0.2.97/32
            set -- bound
            . /proc/1/root/sbin/lease
            ip -4 addr show dev eth0 | grep -Fq "inet $ip/"
            ip -4 addr show dev eth0 | grep -Fq 192.0.2.97/32
            ip route show default | grep -Fq "via $router "
        """, "sh", config["Gateway"], str(ip_network(config["Subnet"]).netmask))
    finally:
        docker("network", "rm", network)


def echo(port, size=8 * 1024 * 1024 + 37):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
        payload = os.urandom(size)
        with client.makefile("rb") as response, ThreadPoolExecutor(1) as pool:
            received = pool.submit(response.read)
            client.sendall(payload)
            client.shutdown(socket.SHUT_WR)
            if received.result() != payload:
                raise RuntimeError("TCP stream corrupted or truncated")


def half_close(container, host, expected):
    def port(number):
        return int(docker("port", container, str(number)).rsplit(":", 1)[1])

    address = (host, port(8080))
    with socket.create_connection((host, port(8081)), timeout=5) as gate:
        with gate.makefile("rb") as signal:
            if signal.readline() != b"armed\n":
                raise RuntimeError("listener gate failed")
        with socket.create_connection(address, timeout=5) as client:
            client.shutdown(socket.SHUT_WR)
            gate.sendall(b"start\n")
            with client.makefile("rb") as reply:
                if reply.read() != expected:
                    raise RuntimeError(f"early half-close on {host} lost the one-shot response")


def client_address():
    network = docker("network", "create", f"client-{os.getpid()}")
    try:
        gateway = docker("network", "inspect", "-f", "{{(index .IPAM.Config 0).Gateway}}", network)
        container = docker("run", "-d", "--pull=never", "--network", network, "-p", "127.0.0.1::8080", IMAGE, "nc", "-ll", "-p", "8080", "-e",
                           "sh", "-c", "netstat -tn | awk '$4 ~ /:8080$/ && $6 == \"ESTABLISHED\" { sub(/:[0-9]+$/, \"\", $5); print $5 }'")
        try:
            docker("exec", container, "sh", "-c", "until netstat -tln | grep -q ':8080 '; do sleep .05; done")
            port = int(docker("port", container, "8080").rsplit(":", 1)[1])
            with socket.create_connection(("127.0.0.1", port), timeout=5) as client, client.makefile() as reply:
                seen = reply.read().strip().removeprefix("::ffff:")
            if seen != gateway:
                raise RuntimeError(f"a container saw {seen} instead of its gateway {gateway}")
        finally:
            docker("rm", "-f", container)
    finally:
        docker("network", "rm", network)


def early_listener():
    container = docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", "-p", "127.0.0.1::8081",
                       IMAGE, "sh", "-ec", """
        nc -l -p 8081 -e sh -ec 'echo armed; read start'
        nc -l -p 8080 -e sh -ec 'cat >/dev/null; echo ready'
    """)
    try:
        half_close(container, "127.0.0.1", b"ready\n")
    finally:
        docker("rm", "-f", container)


def bridge_listener():
    network = docker("network", "create", "--ipv6", "--ipv4=false", f"bridge-{os.getpid()}")
    try:
        token = os.urandom(16).hex()
        container = docker("run", "-d", "--pull=never", "--network", network,
                           "-p", "[::1]::8080", "-p", "[::1]::8081", "-e", f"TOKEN={token}",
                           IMAGE, "sh", "-ec", """
            nc -l -p 8081 -e sh -ec 'echo armed; read start'
            sleep .02
            nc -l -p 8080 -e sh -ec 'cat >/dev/null; echo "$TOKEN"'
            nc -l -p 8080 -e true &
            sleep .25
            kill "$!"
        """)
        try:
            half_close(container, "::1", f"{token}\n".encode())
            if docker("wait", container) != "0":
                raise RuntimeError("bridge connected to the reused listener")
        finally:
            docker("rm", "-f", container)
    finally:
        docker("network", "rm", network)


@contextmanager
def server(script):
    container = docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", IMAGE, "nc", "-ll", "-p", "8080", "-e", "sh", "-c", script)
    try:
        docker("exec", container, "sh", "-c", "until netstat -tln | grep -q ':8080 '; do sleep .05; done")
        address = ("127.0.0.1", int(docker("port", container, "8080").rsplit(":", 1)[1]))
        with socket.create_connection(address, timeout=10) as client:
            yield container, client
    finally:
        docker("rm", "-f", container)


def refused_upload():
    with server("head -c 1 >/dev/null; echo refused") as (_, first):
        for _ in range(50):
            with socket.create_connection(first.getpeername(), timeout=10) as client:
                with suppress(BrokenPipeError, ConnectionResetError):
                    client.sendall(bytes(8 * 1024 * 1024))
                if client.recv(64) != b"refused\n":
                    raise RuntimeError("a refused upload lost its answer")


def slow_reader():
    size = 6 * 1024 * 1024
    with server(f"head -c {size} /dev/zero") as (_, client), client.makefile("rb") as reply:
        time.sleep(1.5)
        if len(reply.read()) != size:
            raise RuntimeError("a slow reader lost the end of its answer")


def vanished_client():
    with server("sleep 600") as (container, client):
        client.settimeout(0.5)
        with suppress(TimeoutError):
            while True:
                client.sendall(bytes(65536))
        client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        client.close()
        docker("exec", container, "timeout", "5", "sh", "-c",
               "while netstat -tn | grep ':8080 ' | grep -q ESTABLISHED; do sleep .1; done")


def main():
    if os.environ["DOCKER_HOST"] != f"unix://{os.environ['SUPALIGHT_HOME']}/docker.sock" or \
            docker("info", "--format", "{{.Name}}") != "supalight":
        raise RuntimeError("run this test in an isolated Supalight instance")
    lease()
    early_listener()
    bridge_listener()
    client_address()
    refused_upload()
    slow_reader()
    vanished_client()
    container = docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", IMAGE,
                       "nc", "-ll", "-p", "8080", "-e", "/bin/cat")
    try:
        port = int(docker("port", container, "8080").rsplit(":", 1)[1])
        echo(port)
        with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
            client.sendall(b"x")
            if client.recv(1) != b"x":
                raise RuntimeError("no echo through a published port")
            docker("network", "disconnect", "bridge", container)
            if client.recv(1):
                raise RuntimeError("a client kept its connection to a container without a network")
    finally:
        docker("rm", "-f", container)


if __name__ == "__main__":
    main()
