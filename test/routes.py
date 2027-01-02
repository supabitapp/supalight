import json
import os
import socket
import time
from concurrent.futures import ThreadPoolExecutor
from ipaddress import ip_network

from network import IMAGE, docker

SUSPENDED = 10


def nft(*args):
    return docker("run", "--rm", "--pull=never", "--privileged", "--pid=host", "--net=host",
                  IMAGE, "nsenter", "-t", "1", "-m", "-n", "--", "nft", *args)


def routes():
    table = json.loads(nft("-j", "list", "map", "ip", "supalight", "ports"))
    return {port: target["concat"] for entry in table["nftables"]
            for port, target in entry.get("map", {}).get("elem", [])}


def lease():
    network = docker("network", "create", "--internal", f"lease-{os.getpid()}")
    try:
        config = json.loads(docker("network", "inspect", network))[0]["IPAM"]["Config"][0]
        docker("run", "--rm", "--pull=never", "--privileged", "--pid=host", "--network", network,
               IMAGE, "sh", "-ec", """
            interface=eth0 router=$1 dns=$1 subnet=$2
            ip=$(ip -4 addr show dev eth0 | awk '/inet / {split($2, a, "/"); print a[1]}')
            read mac </sys/class/net/eth0/address
            nft() { nsenter -t 1 -m -- nft "$@"; }
            set -- bound
            . /proc/1/root/sbin/lease
            nsenter -t 1 -n -- cat /proc/net/arp | awk -v ip="$ip" -v mac="$mac" '
                $1 == ip && $4 == mac { found = 1 }
                END { if (!found) { print "Gateway missed the new lease" >"/dev/stderr"; exit 1 } }
            '
            nft "add element ip supalight ports { 40000 : $ip . 8080 }"
            set -- renew
            . /proc/1/root/sbin/lease
            nft "get element ip supalight ports { 40000 }"
            ip addr add 192.0.2.97/32 dev eth0
            set -- deconfig
            . /proc/1/root/sbin/lease
            if ip -4 addr show dev eth0 | grep -Fq "inet $ip/"; then exit 1; fi
            if ip route show default | grep -Fq "via $router "; then exit 1; fi
            ip -4 addr show dev eth0 | grep -Fq 192.0.2.97/32
            if nft list chain ip supalight incoming | grep -q dnat; then exit 1; fi
            nft "delete chain ip supalight incoming"
            set -- bound
            . /proc/1/root/sbin/lease
            nft "get element ip supalight ports { 40000 }"
            ip -4 addr show dev eth0 | grep -Fq "inet $ip/"
            ip -4 addr show dev eth0 | grep -Fq 192.0.2.97/32
            ip route show default | grep -Fq "via $router "
            nft list chain ip supalight incoming | grep -q dnat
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


def prompt(port, reason):
    start = time.monotonic()
    echo(port, 1)
    if time.monotonic() - start > 0.15:
        raise RuntimeError(f"a connection waited on the direct route after {reason}")


def direct():
    chain = json.loads(nft("-j", "list", "chain", "ip", "supalight", "incoming"))
    return sum(part["counter"]["packets"] for entry in chain["nftables"]
               for part in entry.get("rule", {}).get("expr", []) if "counter" in part)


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
            ip = docker("inspect", "-f", f'{{{{(index .NetworkSettings.Networks "client-{os.getpid()}").IPAddress}}}}', container)
            port = int(docker("port", container, "8080").rsplit(":", 1)[1])
            route, = [key for key, target in routes().items() if target == [ip, 8080]]

            def seen():
                with socket.create_connection(("127.0.0.1", port), timeout=5) as client, client.makefile() as reply:
                    return reply.read().strip().removeprefix("::ffff:")

            nft(f"insert rule ip supalight incoming tcp dport {route} counter")
            before = direct()
            addresses = [seen()]
            if direct() != before + 1:
                raise RuntimeError(f"the client address check did not take the direct route: {direct() - before} connections did, and the container saw {addresses}")
            nft(f"delete element ip supalight ports {{ {route} }}")
            try:
                addresses.append(seen())
            finally:
                nft(f"add element ip supalight ports {{ {route} : {ip} . 8080 }}")
            if addresses != [gateway, gateway]:
                raise RuntimeError(f"a container saw {addresses} on its two routes instead of its gateway {gateway}")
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


def main():
    if os.environ["DOCKER_HOST"] != f"unix://{os.environ['SUPALIGHT_HOME']}/docker.sock" or \
            docker("info", "--format", "{{.Name}}") != "supalight":
        raise RuntimeError("run this test in an isolated Supalight instance")
    lease()
    early_listener()
    bridge_listener()
    client_address()
    container = docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", IMAGE,
                       "nc", "-ll", "-p", "8080", "-e", "/bin/cat")
    try:
        docker("exec", container, "grep", "^flow ", "/proc/modules")
        ip = docker("inspect", "-f", "{{.NetworkSettings.Networks.bridge.IPAddress}}", container)
        port = int(docker("port", container, "8080").rsplit(":", 1)[1])
        route, = [key for key, target in routes().items() if target == [ip, 8080]]
        nft(f"insert rule ip supalight incoming tcp dport {route} counter")
        before = direct()
        echo(port)
        if direct() != before + 1:
            raise RuntimeError("the first connection did not take the direct route")
        nft(f"delete element ip supalight ports {{ {route} }}")
        try:
            echo(port)
            prompt(port, "Linux refused it")
        finally:
            nft(f"add element ip supalight ports {{ {route} : {ip} . 8080 }}")
        before = direct()
        echo(port)
        if direct() != before + 1:
            raise RuntimeError("a refused connection turned the direct route off")
        nft(f"insert rule ip supalight incoming tcp dport {route} counter drop")
        before = direct()
        echo(port)
        prompt(port, "it went unanswered")
        if direct() != before + 1:
            raise RuntimeError(f"{direct() - before} connections tried a direct route that does not answer")
        rules = json.loads(nft("-j", "-a", "list", "chain", "ip", "supalight", "incoming"))["nftables"]
        silent, = [entry["rule"]["handle"] for entry in rules if {"drop": None} in entry.get("rule", {}).get("expr", [])]
        nft(f"delete rule ip supalight incoming handle {silent}")
        time.sleep(SUSPENDED)
        before = direct()
        with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
            client.sendall(b"x")
            if client.recv(1) != b"x" or direct() != before + 1:
                raise RuntimeError("the direct route did not come back")
            docker("network", "disconnect", "bridge", container)
            if client.recv(1):
                raise RuntimeError("a client kept its connection to a container without a network")
    finally:
        docker("rm", "-f", container)
    if route in routes():
        raise RuntimeError("removed container left a TCP route in the VM")


if __name__ == "__main__":
    main()
