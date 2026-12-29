import json
import os
import socket
from concurrent.futures import ThreadPoolExecutor

from network import IMAGE, docker


def nft(*args):
    return docker("run", "--rm", "--pull=never", "--privileged", "--pid=host", "--net=host",
                  IMAGE, "nsenter", "-t", "1", "-m", "-n", "--", "nft", *args)


def routes():
    table = json.loads(nft("-j", "list", "map", "ip", "supalight", "ports"))
    return {port: target["concat"] for entry in table["nftables"]
            for port, target in entry.get("map", {}).get("elem", [])}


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
