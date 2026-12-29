import json
import os
import socket
from concurrent.futures import ThreadPoolExecutor
from ipaddress import ip_network

from network import IMAGE, docker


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


def echo(port):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
        payload = os.urandom(4 * 1024 * 1024 + 37)
        with client.makefile("rb") as response, ThreadPoolExecutor(1) as pool:
            received = pool.submit(response.read)
            client.sendall(payload)
            client.shutdown(socket.SHUT_WR)
            if received.result() != payload:
                raise RuntimeError("TCP stream corrupted or truncated")


def main():
    if os.environ["DOCKER_HOST"] != f"unix://{os.environ['SUPALIGHT_HOME']}/docker.sock" or \
            docker("info", "--format", "{{.Name}}") != "supalight":
        raise RuntimeError("run this test in an isolated Supalight instance")
    lease()
    container = docker("run", "-d", "--pull=never", "-p", "127.0.0.1::8080", IMAGE,
                       "nc", "-ll", "-p", "8080", "-e", "/bin/cat")
    try:
        docker("exec", container, "grep", "^flow ", "/proc/modules")
        ip = docker("inspect", "-f", "{{.NetworkSettings.Networks.bridge.IPAddress}}", container)
        port = int(docker("port", container, "8080").rsplit(":", 1)[1])
        route, = [key for key, target in routes().items() if target == [ip, 8080]]
        echo(port)
        nft(f"delete element ip supalight ports {{ {route} }}")
        try:
            echo(port)
        finally:
            nft(f"add element ip supalight ports {{ {route} : {ip} . 8080 }}")
    finally:
        docker("rm", "-f", container)
    if route in routes():
        raise RuntimeError("removed container left a TCP route in the VM")


if __name__ == "__main__":
    main()
