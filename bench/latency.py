import argparse
import collections
import contextlib
import csv
import io
import json
import math
import os
import re
import shutil
import statistics
import subprocess
import tarfile
import tempfile
from pathlib import Path

from cycles import ALPINE, Engine, spans

PYTHON = "python:3.14-alpine"
PULL = Path(__file__).resolve().parent.parent / "test" / "pull"
PHASES = ["create", "start", "wait", "remove"]
LINE = re.compile(r"\s*(.+?)-(\d+)\s+\(\s*([\d-]+)\)\s+\[\d+\]\s+\S+\s+(\d+\.\d+): (.*)")
FAULT = re.compile(r" a\d+=\(fault\)")
ARGUMENT = re.compile(r'a\d+="(.*?)"(?= a\d+=|$)')
MESSAGES = {16: "RTM_NEWLINK", 17: "RTM_DELLINK", 18: "RTM_GETLINK", 19: "RTM_SETLINK", 20: "RTM_NEWADDR",
            21: "RTM_DELADDR", 22: "RTM_GETADDR", 24: "RTM_NEWROUTE", 25: "RTM_DELROUTE", 26: "RTM_GETROUTE",
            28: "RTM_NEWNEIGH", 29: "RTM_DELNEIGH", 30: "RTM_GETNEIGH"}
STORES = [("io.containerd.metadata", "containerd metadata"), ("io.containerd.snapshotter", "snapshot metadata"),
          ("/network/files/", "libnetwork store"), ("/docker/containers/", "container record")]
SHIM = "containerd-shim-runc-v2"
KINDS = [("fsync", "fsync of Docker and containerd records"), ("RCU barriers", "RCU barrier waits in netlink"),
         ("RTM_", "netlink excluding RCU barriers"), ("iptables", "iptables processes"),
         ("crun", "crun create, start and delete"), ("shim", "shim start and delete helpers")]
STAGES = [
    ("create request to response", "request", "created", "dockerd, containerd metadata, snapshotter"),
    ("start request to shim start exec", "created", "shim", "dockerd, containerd task service"),
    ("shim start exec to OCI create exec", "shim", "create", "containerd shim"),
    ("OCI create exec to exit", "create", "create exit", "crun, kernel"),
    ("OCI create exit to OCI start exec", "create exit", "start", "dockerd, libnetwork, kernel, shim"),
    ("OCI start exec to first instruction", "start", "first instruction", "crun, kernel"),
    ("first instruction to exit", "first instruction", "exit", "workload, kernel"),
    ("exit to shim delete exit", "exit", "shim delete exit", "containerd shim, crun, dockerd"),
    ("shim delete exit to wait response", "shim delete exit", "waited", "dockerd, libnetwork, kernel"),
    ("wait response to remove response", "waited", "removed", "dockerd, containerd metadata, snapshotter"),
    ("remove response to confirmed absence", "removed", "confirmed", "dockerd"),
]


def p95(values):
    return sorted(values)[math.ceil(0.95 * len(values)) - 1]


def table(header, rows):
    numeric = [isinstance(cell, (int, float)) for cell in rows[0]]
    cells = [header, ["---:" if number else "---" for number in numeric], *rows]
    return "\n".join("| " + " | ".join(f"{cell:.2f}" if isinstance(cell, float) else str(cell) for cell in row) + " |"
                     for row in cells) + "\n"


class Guest:
    def __init__(self, docker):
        self.docker = docker
        self.carrier = subprocess.check_output(
            [*docker, "create", "-i", "--privileged", "--pid=host", "--network=host", "--cgroupns=host",
             PYTHON, "python3", "/latency_guest.py"], text=True).strip()
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w") as bundle:
            for name in ("cycles.py", "latency_guest.py"):
                bundle.add(Path(__file__).with_name(name), name, filter=lambda item: item.replace(uid=0, gid=0))
        subprocess.run([*docker, "cp", "-", self.carrier + ":/"], input=archive.getvalue(), check=True)
        self.process = subprocess.Popen([*docker, "start", "-ai", self.carrier],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def call(self, op, **fields):
        self.process.stdin.write(json.dumps({"op": op, **fields}) + "\n")
        self.process.stdin.flush()
        reply = self.process.stdout.readline()
        if not reply:
            raise RuntimeError(f"guest driver stopped during {op}")
        return json.loads(reply)

    def trace(self, out, cycles, networks):
        traced = self.call("trace", cycles=cycles, networks=list(networks.values()))
        (out / "trace.txt").write_text(traced.pop("trace"))
        traced["networks"] = {target: label for label, target in networks.items()}
        (out / "trace.json").write_text(json.dumps(traced))

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=60)
        subprocess.run([*self.docker, "rm", "-f", self.carrier], check=True, stdout=subprocess.DEVNULL)


@contextlib.contextmanager
def instance(cli):
    home = tempfile.mkdtemp(prefix="supalight-latency.", dir="/tmp")
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("SUPALIGHT_", "DOCKER_")) and key != "BUILDX_BUILDER"}
    env["SUPALIGHT_HOME"] = home
    subprocess.run([cli, "start"], env=env, check=True)
    try:
        yield subprocess.check_output([cli, "socket"], env=env, text=True).strip()
    finally:
        if subprocess.run([cli, "stop"], env=env).returncode:
            print(f"State left at {home}")
        else:
            shutil.rmtree(home)


def collect(args, out):
    with instance(args.cli) as url:
        docker = ["docker", "--host", url]
        for image in (ALPINE, PYTHON):
            subprocess.run([PULL, "--platform", "linux/arm64", image], env={**os.environ, "DOCKER_HOST": url}, check=True)
        with contextlib.ExitStack() as stack:
            mac = Engine("mac=" + url)
            stack.callback(mac.close)
            guest = Guest(docker)
            stack.callback(guest.close)
            shared = stack.enter_context(mac.sidecar())
            networks = {"bridge": "bridge", "shared": shared}

            guest.trace(out, args.trace_cycles, networks)

            with open(out / "relay.csv", "w", newline="") as file:
                writer = csv.writer(file, lineterminator="\n")
                writer.writerow(["route", "network", "round", "container", *(f"{phase}_ms" for phase in PHASES),
                                 "total_ms"])
                for number in range(args.relay_rounds + 1):
                    for label, target in networks.items():
                        routes = [("mac", lambda: mac.stamps("arm64-true", target)),
                                  ("guest", lambda: guest.call("cycle", network=target))]
                        for route, run in routes[::-1] if number % 2 else routes:
                            container, marks = run()
                            writer.writerow([route, label, number, container, *spans(marks[:5])])

            compared = guest.call("compare", rounds=args.rounds)
            with open(out / "direct.csv", "w", newline="") as file:
                writer = csv.writer(file, lineterminator="\n")
                writer.writerow(["route", "round", "container", "step", "ms"])
                for route, number, container, marks in compared.pop("rows"):
                    steps = compared["steps"]
                    if route == "docker":
                        steps, confirmed = PHASES, marks.pop()
                        writer.writerow([route, number, container, "confirm", round((confirmed - marks[-1]) / 1e6, 3)])
                    for step, value in zip([*steps, "total"], spans(marks)):
                        writer.writerow([route, number, container, step, value])
            (out / "leaks.json").write_text(json.dumps(compared, indent=1))


def events(text):
    for row in text.splitlines():
        match = LINE.match(row)
        if not match:
            continue
        _, thread, group, stamp, body = match.groups()
        if not body.startswith("sys_"):
            kind, _, rest = body.partition(": ")
        elif "(" in body:
            kind, _, rest = body.partition("(")
        else:
            kind, _, rest = body.partition(" -> ")
            kind += " exit"
        yield float(stamp) * 1e3, int(thread), group, kind, rest


def operations(text, files, daemon):
    born, opening, descriptors, pending = {}, {}, {}, {}
    found, commands, exits, workloads, setns, cleanups = [], {}, {}, [], [], []
    for stamp, thread, group, kind, rest in events(text):
        if kind == "sched_process_fork":
            born[int(rest.rsplit("child_pid=", 1)[1])] = stamp
        elif kind == "execargs":
            words = ARGUMENT.findall(FAULT.split(rest, maxsplit=1)[0])
            role = next((word for word in words[1:] if word in ("create", "start", "delete")), "")
            commands[thread] = (stamp, words[0].rsplit("/", 1)[-1] if words else "", role, words)
        elif kind == "sched_process_exec" and rest.startswith("filename=/bin/true "):
            workloads.append((stamp, thread))
        elif kind == "sched_process_exit" and rest.endswith("group_dead=true"):
            process = int(group)
            exits[process] = stamp
            started, program, role, words = commands.get(process, (stamp, "", "", []))
            if program == "iptables":
                action = next((word for word in words if word in ("-A", "-C", "-D", "-I", "-N", "-X", "-F")), "?")
                scope = f"-t {words[words.index('-t') + 1]} " if "-t" in words else ""
                found.append((born.get(process, started), stamp, f"iptables {scope}{action}"))
            elif program == "crun" and "--force" not in words:
                found.append((started, stamp, f"crun {role}"))
            elif program == SHIM and role:
                found.append((started, stamp, f"shim {role} helper"))
        elif kind == "sys_setns":
            setns.append(stamp)
        elif kind == "sys_openat":
            opening[thread] = rest.split('"')[1] if '"' in rest else "?"
        elif kind == "sys_openat exit":
            descriptors[group, int(rest, 16)] = opening.pop(thread, "?")
        elif kind in ("sys_fsync", "sys_fdatasync"):
            number = int(rest.split("fd: ")[1].rstrip(")"), 16)
            path = descriptors.get((group, number)) or (files.get(str(number), "?") if group == str(daemon) else "?")
            store = next((label for needle, label in STORES if needle in path), path.rsplit("/", 1)[-1])
            pending[thread, "sync"] = (stamp, "fsync " + store)
        elif kind in ("sys_fsync exit", "sys_fdatasync exit") and (thread, "sync") in pending:
            begun, label = pending.pop((thread, "sync"))
            found.append((begun, stamp, label))
        elif kind == "rtmsg":
            number = int(rest.rsplit("type=", 1)[1])
            pending[thread, "rtnl"] = [stamp, MESSAGES.get(number, f"RTM {number}"), 0.0]
        elif kind == "rtmsg_ret" and (thread, "rtnl") in pending:
            begun, label, waited = pending.pop((thread, "rtnl"))
            found.append((begun, stamp - waited, f"{label} excluding RCU barriers"))
            if waited:
                found.append((begun, begun + waited, f"RCU barriers inside {label}"))
        elif kind == "netns_move" and (thread, "rtnl") in pending:
            pending[thread, "rtnl"][1] += " namespace move"
        elif kind in ("barrier", "netns_free"):
            pending[thread, kind] = stamp
        elif kind == "barrier_ret" and (thread, "barrier") in pending:
            waited = stamp - pending.pop((thread, "barrier"))
            if (thread, "rtnl") in pending:
                pending[thread, "rtnl"][2] += waited
        elif kind == "netns_free_ret" and (thread, "netns_free") in pending:
            cleanups.append(stamp - pending.pop((thread, "netns_free")))
    return found, commands, exits, workloads, setns, cleanups


def measure(out):
    traced = json.loads((out / "trace.json").read_text())
    if traced["lost"]:
        raise RuntimeError(f"the trace buffer lost {traced['lost']} events")
    found, commands, exits, workloads, setns, cleanups = operations(
        (out / "trace.txt").read_text(), traced["files"], traced["daemon"])
    durations = collections.defaultdict(lambda: collections.defaultdict(list))
    switches, totals, records, partial = collections.defaultdict(list), collections.defaultdict(list), [], 0
    for target, number, container, stamps in traced["rows"]:
        network = traced["networks"][target]
        if number == 0:
            continue
        marks = dict(zip(["request", "created", "started", "waited", "removed", "confirmed"],
                         (stamp / 1e6 for stamp in stamps)))
        for process, (stamp, program, role, words) in commands.items():
            if not any(container in word for word in words):
                continue
            if program == SHIM and role == "start":
                marks["shim"] = stamp
            elif program == SHIM and role == "delete":
                marks["shim delete exit"] = exits[process]
            elif program == "crun" and "--force" not in words:
                marks[role], marks[role + " exit"] = stamp, exits[process]
        workload = [(stamp, process) for stamp, process in workloads if marks["created"] <= stamp <= marks["waited"]]
        if len(workload) == 1:
            marks["first instruction"], marks["exit"] = workload[0][0], exits[workload[0][1]]
        if any(name not in marks for stage in STAGES for name in stage[1:3]):
            partial += 1
            continue
        cycle = len(totals[network])
        totals[network].append(marks["confirmed"] - marks["request"])
        switches[network].append(sum(1 for stamp in setns if marks["request"] <= stamp < marks["confirmed"]))
        for label, begin, end, _ in STAGES:
            if marks[end] < marks[begin]:
                raise RuntimeError(f"{container}: {label} runs backward")
            durations[label][network].append(marks[end] - marks[begin])
            records.extend((network, cycle, label, operation, stop - start)
                           for start, stop, operation in found if marks[begin] <= start < marks[end])
    return durations, totals, records, switches, cleanups, partial


def cycle_sums(records, network, count, choose):
    sums, calls = collections.Counter(), 0
    for where, cycle, stage, operation, value in records:
        if where == network and choose(stage, operation):
            sums[cycle] += value
            calls += 1
    return [sums[cycle] for cycle in range(count)], calls / count


def phases(out):
    durations, totals, records, switches, cleanups, partial = measure(out)
    middle = statistics.median

    def summed(network, choose):
        sums, calls = cycle_sums(records, network, len(totals[network]), choose)
        return middle(sums), calls

    whole = {network: middle(totals[network]) for network in ("bridge", "shared")}
    text = "## Phases of one traced cycle, guest clock\n\n"
    text += (f"Each row is a median over {len(totals['bridge'])} bridge and {len(totals['shared'])} shared cycles issued "
             "inside the guest with tracing enabled, alternating by cycle. "
             + (f"{partial} more cycles are left out because the trace missed one of their process starts. " if partial else "")
             + "Milliseconds.\n\n")
    text += table(["Phase", "Bridge", "Shared", "Bridge minus shared", "Owner"], [
        [label, middle(durations[label]["bridge"]), middle(durations[label]["shared"]),
         middle(durations[label]["bridge"]) - middle(durations[label]["shared"]), owner]
        for label, _, _, owner in STAGES
    ] + [["Whole traced cycle", whole["bridge"], whole["shared"], whole["bridge"] - whole["shared"], ""]])
    text += (f"\nDocker switched network namespace {middle(switches['bridge']):.0f} times per bridge cycle and "
             f"{middle(switches['shared']):.0f} times per shared cycle. The kernel's deferred namespace teardown ran "
             f"for a median {middle(cleanups):.2f} ms in a worker outside the request path.\n\n")
    text += "## Named operations inside each phase\n\n"
    text += ("Per-cycle sums, then the median across cycles. A share is that median over the bridge phase median. "
             "Operations under 0.05 ms in both modes are omitted. A process row runs from its exec to its exit. "
             "The remainder of a phase is Go code in dockerd and the shim, their RPC round trips and scheduling.\n\n")
    rows = []
    for label, _, _, _ in STAGES:
        for name in sorted({operation for _, _, stage, operation, _ in records if stage == label}):
            (bridge, calls), (shared, _) = (summed(network, lambda stage, operation: (stage, operation) == (label, name))
                                            for network in ("bridge", "shared"))
            if max(bridge, shared) >= 0.05:
                rows.append([label, name, f"{calls:.1f}", bridge,
                             f"{100 * bridge / middle(durations[label]['bridge']):.0f}%", shared])
    text += table(["Phase", "Operation", "Bridge calls per cycle", "Bridge", "Share of phase", "Shared"], rows)
    text += "\n## Whole cycle by kind of work\n\n"
    text += ("Sums across all phases of one cycle, then the median across cycles. Kinds can overlap in time across "
             "processes, so the last row is approximate.\n\n")
    rows, named = [], collections.Counter()
    for prefix, label in KINDS:
        (bridge, calls), (shared, _) = (summed(network, lambda stage, operation: operation.startswith(prefix))
                                        for network in ("bridge", "shared"))
        named.update(bridge=bridge, shared=shared)
        rows.append([label, f"{calls:.1f}", bridge, f"{100 * bridge / whole['bridge']:.0f}%", shared,
                     f"{100 * shared / whole['shared']:.0f}%"])
    rows.append(["dockerd and shim daemon code, RPC, scheduling", "", whole["bridge"] - named["bridge"],
                 f"{100 - 100 * named['bridge'] / whole['bridge']:.0f}%", whole["shared"] - named["shared"],
                 f"{100 - 100 * named['shared'] / whole['shared']:.0f}%"])
    text += table(["Kind", "Bridge calls per cycle", "Bridge", "Share of cycle", "Shared", "Share of cycle"], rows)
    return text


def relay(out):
    samples = collections.defaultdict(dict)
    with open(out / "relay.csv") as file:
        for row in csv.DictReader(file):
            if row["round"] != "0":
                samples[row["network"], row["round"]][row["route"]] = row
    text = "## Mac route against a request issued in the guest\n\n"
    rows = []
    for network in ("bridge", "shared"):
        pairs = [pair for (label, _), pair in samples.items() if label == network]
        for phase in [*PHASES, "total"]:
            guest = [float(pair["guest"][phase + "_ms"]) for pair in pairs]
            mac = [float(pair["mac"][phase + "_ms"]) for pair in pairs]
            delta = [a - b for a, b in zip(mac, guest)]
            rows.append([network, phase, len(pairs), statistics.median(guest), p95(guest), statistics.median(mac),
                         p95(mac), statistics.median(delta), statistics.median(mac) / statistics.median(guest)])
    text += ("Untraced cycles, alternating route by cycle inside one VM, both orders. Each route uses its own clock. "
             "The paired difference bounds what the relay adds to one request.\n\n")
    text += table(["Network", "Request", "Pairs", "Guest median", "Guest p95", "Mac median", "Mac p95",
                   "Median paired difference", "Mac over guest"], rows)
    return text


def direct(out):
    samples = collections.defaultdict(lambda: collections.defaultdict(list))
    with open(out / "direct.csv") as file:
        for row in csv.DictReader(file):
            if row["round"] != "0":
                samples[row["route"]][row["step"]].append(float(row["ms"]))
    leaks = json.loads((out / "leaks.json").read_text())
    full, narrow = samples["docker"]["total"], samples["direct"]["total"]
    without = [total - wait for total, wait in zip(narrow, samples["direct"]["link_delete"])]
    median = statistics.median(narrow)
    text = "## Full Docker against direct crun\n\n"
    text += (f"{len(full)} Docker and {len(narrow)} direct cycles in one VM, alternating by cycle with the order "
             "reversed every round, timed in the guest. Milliseconds.\n\n")
    text += table(["Route", "Cycles", "Median", "p95"], [
        ["Full Docker, bridge", len(full), statistics.median(full), p95(full)],
        ["Direct crun, bridge endpoint", len(narrow), median, p95(narrow)],
        ["Direct crun minus its synchronous link deletion", len(without), statistics.median(without), p95(without)],
    ])
    text += f"\nDocker over direct, ratio of medians: {statistics.median(full) / median:.2f}.\n\n"
    text += table(["Direct step", "Median", "p95"], [[step, statistics.median(samples["direct"][step]),
                                                      p95(samples["direct"][step])] for step in leaks["steps"]])
    text += "\n" + table(["Docker request", "Median", "p95"], [
        [step, statistics.median(samples["docker"][step]), p95(samples["docker"][step])] for step in [*PHASES, "confirm"]])
    text += "\nLeaked resources after both routes: " + (json.dumps(leaks["leaks"]) if leaks["leaks"] else "none") + ".\n"
    text += "Inventory compared before and after: " + ", ".join(leaks["inventory"]) + ".\n\n"
    verdict = "proceed" if median < 10 else "stop"
    text += f"Direct runtime verdict on a quiet Mac: {verdict}. The direct median is {median:.2f} ms against a 10 ms cutoff.\n"
    if 7 <= median < 13:
        text += "On a shared Mac a median from 7 to 13 ms is inconclusive.\n"
    return text


def main():
    parser = argparse.ArgumentParser(description="Locate the cost of one Docker container cycle in a disposable VM.")
    parser.add_argument("out", type=Path, help="directory for raw samples and summary.md")
    parser.add_argument("--cli", default=".build/supalight")
    parser.add_argument("--rounds", type=int, default=180, help="matched Docker and direct cycles")
    parser.add_argument("--relay-rounds", type=int, default=90)
    parser.add_argument("--trace-cycles", type=int, default=20)
    parser.add_argument("--summarize", action="store_true", help="rebuild summary.md from samples already in OUT")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if not args.summarize:
        collect(args, args.out)
    summary = "\n".join([phases(args.out), relay(args.out), direct(args.out)])
    (args.out / "summary.md").write_text(summary)
    print(summary)


if __name__ == "__main__":
    main()
