import ctypes
import glob
import json
import os
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import time
import urllib.parse

from cycles import ALPINE, Engine

STORE = "/var/lib/latency-direct"
RUN = "/run/latency-direct"
TRACE = RUN + "/trace"
TASKS = "/run/docker/containerd/daemon/io.containerd.runtime.v2.task/moby/"
BRIDGE = "br-latency"
STEPS = ["layer", "mount", "crun_create", "endpoint", "crun_start", "exit", "crun_delete", "link_delete", "unlayer"]
PROBES = [
    "p:execargs __arm64_sys_execve " + " ".join(f"a{k}=+u0(+u{8 * k}(+8($arg1))):ustring" for k in range(14)),
    "p:rtmsg rtnetlink_rcv_msg type=+4($arg2):u16",
    "r:rtmsg_ret rtnetlink_rcv_msg",
    "p:netns_move __dev_change_net_namespace",
    "p:barrier rcu_barrier",
    "r:barrier_ret rcu_barrier",
    "p:netns_free cleanup_net",
    "r:netns_free_ret cleanup_net",
]
EVENTS = ["sched/sched_process_fork", "sched/sched_process_exec", "sched/sched_process_exit", "kprobes",
          "syscalls/sys_enter_setns", "syscalls/sys_enter_openat", "syscalls/sys_exit_openat",
          "syscalls/sys_enter_fsync", "syscalls/sys_exit_fsync",
          "syscalls/sys_enter_fdatasync", "syscalls/sys_exit_fdatasync"]
RTM_NEWLINK, RTM_DELLINK, RTM_SETLINK, RTM_NEWADDR, RTM_NEWROUTE = 16, 17, 19, 20, 24
CREATE = 0x600
libc = ctypes.CDLL(None, use_errno=True)


def check(result):
    if result:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def write(path, text):
    with open(path, "w") as file:
        file.write(text)


def read(path):
    with open(path, errors="replace") as file:
        return file.read()


def attr(kind, payload):
    return struct.pack("HH", 4 + len(payload), kind) + payload + bytes(-len(payload) % 4)


def link(index=0, flags=0):
    return struct.pack("BxHiII", 0, 0, index, flags, flags)


def name(text):
    return attr(3, text.encode() + b"\0")


def rtnl(sock, kind, flags, body):
    sock.send(struct.pack("IHHII", 16 + len(body), kind, flags | 5, 0, 0) + body)
    code = struct.unpack_from("i", sock.recv(4096), 16)[0]
    if code:
        raise OSError(-code, os.strerror(-code))


def netlink():
    return socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 0)


def crun(*args, log):
    command = ["crun", "--root", RUN + "/crun", "--log", log, *args]
    if subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        raise RuntimeError(f"{args[0]}: {read(log)}")


def strays():
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        return False
    return True


def inventory(engine):
    spaces = set()
    for path in glob.glob("/proc/[0-9]*/ns/net"):
        try:
            spaces.add(os.readlink(path))
        except OSError:
            pass
    raw = subprocess.check_output(["iptables", "-w", "-t", "raw", "-S"], text=True)
    return {
        "interfaces": sorted(os.listdir("/sys/class/net")),
        "network namespaces": len(spaces),
        "held namespaces": sorted(os.listdir("/run/docker/netns")),
        "mounts": sum(1 for row in read("/proc/self/mountinfo").splitlines() if STORE in row or "/docker/rootfs/" in row),
        "cgroups": sorted(glob.glob("/sys/fs/cgroup/latency-direct/*/") + glob.glob("/sys/fs/cgroup/docker/*/")),
        "layers": sorted(os.listdir(STORE + "/layers")),
        "bundles": sorted(os.listdir(RUN + "/bundles") + os.listdir(TASKS)),
        "runtime states": sorted(entry for entry in os.listdir(RUN + "/crun") + os.listdir("/run/docker/runtime-runc/moby")
                                 if not entry.startswith(".")),
        "snapshots": len(glob.glob("/var/lib/docker/containerd/daemon/io.containerd.snapshotter.v1.overlayfs/snapshots/*")),
        "container records": sorted(os.listdir("/var/lib/docker/containers")),
        "containers": sorted(item["Id"] for item in engine.api("GET", "json?all=true")),
        "firewall rules": sorted(raw.splitlines()),
        "stray processes": strays(),
    }


class Direct:
    def __init__(self, engine):
        for path in (STORE + "/lower", STORE + "/layers", RUN + "/bundles", RUN + "/crun"):
            os.makedirs(path)
        sleeper = engine.create("arm64", ALPINE, ["sleep", "600"], "bridge")
        try:
            engine.api("POST", sleeper + "/start")
            self.spec = read(TASKS + sleeper + "/config.json")
            self.resolver = read(f"/var/lib/docker/containers/{sleeper}/resolv.conf")
            engine.request("GET", f"/v1.48/containers/{sleeper}/export")
            subprocess.run(["tar", "-x", "-C", STORE + "/lower"], input=engine.getresponse().read(), check=True)
        finally:
            engine.remove(sleeper)
        self.host = netlink()
        self.space = os.open("/proc/self/ns/net", os.O_RDONLY)
        rtnl(self.host, RTM_NEWLINK, CREATE, link(flags=1) + name(BRIDGE) + attr(18, attr(1, b"bridge\0")))
        self.bridge = socket.if_nametoindex(BRIDGE)
        rtnl(self.host, RTM_NEWADDR, CREATE, struct.pack("BBBBI", 2, 24, 0, 0, self.bridge)
             + attr(2, socket.inet_aton("198.18.0.1")))
        check(libc.prctl(36, 1, 0, 0, 0))

    def close(self):
        rtnl(self.host, RTM_DELLINK, 0, link(self.bridge))
        self.host.close()
        os.close(self.space)
        os.rmdir("/sys/fs/cgroup/latency-direct")
        shutil.rmtree(STORE)
        shutil.rmtree(RUN + "/bundles")
        shutil.rmtree(RUN + "/crun")

    def endpoint(self, space, device, address):
        peer = link() + name("eth0") + attr(28, struct.pack("I", space))
        rtnl(self.host, RTM_NEWLINK, CREATE, link(flags=1) + name(device) + attr(10, struct.pack("I", self.bridge))
             + attr(18, attr(1, b"veth\0") + attr(2, attr(1, peer))))
        os.setns(space, os.CLONE_NEWNET)
        try:
            inside = netlink()
            index = socket.if_nametoindex("eth0")
        finally:
            os.setns(self.space, os.CLONE_NEWNET)
        with inside:
            local = socket.inet_aton(address)
            rtnl(inside, RTM_SETLINK, 0, link(1, 1))
            rtnl(inside, RTM_NEWADDR, CREATE, struct.pack("BBBBI", 2, 24, 0, 0, index) + attr(2, local) + attr(1, local))
            rtnl(inside, RTM_SETLINK, 0, link(index, 1))
            rtnl(inside, RTM_NEWROUTE, CREATE, struct.pack("BBBBBBBBI", 2, 0, 0, 0, 254, 3, 0, 1, 0)
                 + attr(5, socket.inet_aton("198.18.0.1")) + attr(4, struct.pack("I", index)))

    def cycle(self, number):
        marks = [time.perf_counter_ns()]
        ident = secrets.token_hex(32)
        layer, bundle, device = f"{STORE}/layers/{ident}", f"{RUN}/bundles/{ident}", f"lat{number}"
        for path in (layer + "/upper", layer + "/work", layer + "/merged", bundle):
            os.makedirs(path)
        address = f"198.18.0.{2 + number % 250}"
        spec = json.loads(self.spec)
        spec["process"]["args"] = ["/bin/true"]
        spec["process"]["env"] = [*(item for item in spec["process"]["env"] if not item.startswith("HOSTNAME=")),
                                  "HOSTNAME=" + ident[:12]]
        spec["hostname"] = ident[:12]
        spec["root"]["path"] = layer + "/merged"
        spec["linux"]["cgroupsPath"] = "/latency-direct/" + ident
        for mount in spec["mounts"]:
            if mount["type"] == "bind":
                mount["source"] = layer + "/" + mount["source"].rsplit("/", 1)[1]
        write(layer + "/hostname", ident[:12] + "\n")
        write(layer + "/hosts", f"127.0.0.1\tlocalhost\n{address}\t{ident[:12]}\n")
        write(layer + "/resolv.conf", self.resolver)
        write(bundle + "/config.json", json.dumps(spec))
        marks.append(time.perf_counter_ns())
        options = f"index=off,lowerdir={STORE}/lower,upperdir={layer}/upper,workdir={layer}/work"
        check(libc.mount(b"overlay", (layer + "/merged").encode(), b"overlay", 0, options.encode()))
        marks.append(time.perf_counter_ns())
        crun("create", "--bundle", bundle, "--pid-file", bundle + "/pid", ident, log=bundle + "/log")
        pid = int(read(bundle + "/pid"))
        marks.append(time.perf_counter_ns())
        space = os.open(f"/proc/{pid}/ns/net", os.O_RDONLY)
        try:
            self.endpoint(space, device, address)
            marks.append(time.perf_counter_ns())
            crun("start", ident, log=bundle + "/log")
            marks.append(time.perf_counter_ns())
            status = os.waitpid(pid, 0)[1]
            marks.append(time.perf_counter_ns())
            crun("delete", ident, log=bundle + "/log")
            marks.append(time.perf_counter_ns())
            rtnl(self.host, RTM_DELLINK, 0, link() + name(device))
        finally:
            os.close(space)
        marks.append(time.perf_counter_ns())
        check(libc.umount2((layer + "/merged").encode(), 0))
        shutil.rmtree(layer)
        shutil.rmtree(bundle)
        marks.append(time.perf_counter_ns())
        if status:
            raise RuntimeError(f"direct cycle {number} exited with status {status}")
        return ident, marks


def docker(engine, network):
    container, marks = engine.stamps("arm64-true", network)
    listed = engine.api("GET", "json?all=true&filters=" + urllib.parse.quote(json.dumps({"id": [container]})))
    marks.append(time.perf_counter_ns())
    if listed:
        raise RuntimeError(f"{container} is still listed after removal")
    return container, marks


def compare(engine, rounds):
    direct = Direct(engine)
    try:
        before = inventory(engine)
        rows = []
        for number in range(rounds + 1):
            routes = [("docker", lambda: docker(engine, "bridge")), ("direct", lambda: direct.cycle(number))]
            for route, run in routes[::-1] if number % 2 else routes:
                rows.append([route, number, *run()])
        deadline = time.monotonic() + 5
        while (after := inventory(engine)) != before and time.monotonic() < deadline:
            time.sleep(0.05)
        changed = {key: [before[key], after[key]] for key in before if before[key] != after[key]}
    finally:
        direct.close()
    return {"rows": rows, "steps": STEPS, "inventory": before, "leaks": changed}


def trace(engine, cycles, networks):
    os.makedirs(TRACE)
    subprocess.run(["mount", "-t", "tracefs", "tracefs", TRACE], check=True)
    try:
        write(TRACE + "/tracing_on", "0")
        write(TRACE + "/trace_clock", "mono")
        write(TRACE + "/buffer_size_kb", "16384")
        write(TRACE + "/options/record-tgid", "1")
        write(TRACE + "/kprobe_events", "\n".join(PROBES) + "\n")
        try:
            for event in EVENTS:
                write(f"{TRACE}/events/{event}/enable", "1")
            write(TRACE + "/trace", "")
            write(TRACE + "/tracing_on", "1")
            rows = [[network, number, *docker(engine, network)]
                    for number in range(cycles + 1) for network in networks]
            write(TRACE + "/tracing_on", "0")
            text = read(TRACE + "/trace")
            lost = sum(int(row.rsplit(": ", 1)[1]) for path in glob.glob(TRACE + "/per_cpu/cpu*/stats")
                       for row in read(path).splitlines() if row.startswith(("overrun:", "dropped events:")))
        finally:
            write(TRACE + "/events/enable", "0")
            write(TRACE + "/kprobe_events", "")
    finally:
        subprocess.run(["umount", TRACE], check=True)
        os.rmdir(TRACE)
    daemon = int(read("/run/engine.pid"))
    files = {}
    for entry in os.listdir(f"/proc/{daemon}/fd"):
        try:
            files[entry] = os.readlink(f"/proc/{daemon}/fd/{entry}")
        except OSError:
            pass
    return {"rows": rows, "trace": text, "lost": lost, "daemon": daemon, "files": files}


def main():
    for kind in ("mnt", "uts", "ipc"):
        space = os.open(f"/proc/1/ns/{kind}", os.O_RDONLY)
        os.setns(space)
        os.close(space)
    os.makedirs(RUN)
    engine = Engine("guest=unix:///run/docker.sock")
    operations = {
        "cycle": lambda request: docker(engine, request["network"]),
        "compare": lambda request: compare(engine, request["rounds"]),
        "trace": lambda request: trace(engine, request["cycles"], request["networks"]),
    }
    try:
        for row in sys.stdin:
            request = json.loads(row)
            print(json.dumps(operations[request["op"]](request)), flush=True)
    finally:
        engine.close()
        shutil.rmtree(RUN)


if __name__ == "__main__":
    main()
