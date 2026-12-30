import argparse
import collections
import concurrent.futures
import contextlib
import csv
import statistics
import subprocess
import time
from pathlib import Path

from cycles import ALPINE, Engine, spans
from latency import PHASES, PYTHON, STAGES, Guest, cycle_sums, instance, measure, p95, table

ORDER = ["control", "candidate", "candidate", "control"]
COLUMNS = ["Control", "Control p95", "Candidate", "Candidate p95", "Paired difference"]


def provision(docker, archive):
    if archive.exists():
        subprocess.run([*docker, "load", "--quiet", "--input", str(archive)], check=True)
        return
    for image in (ALPINE, PYTHON):
        subprocess.run([*docker, "pull", "--quiet", "--platform", "linux/arm64", image], check=True)
    subprocess.run([*docker, "save", "--output", str(archive), ALPINE, PYTHON], check=True)


def boot(cli, out, args):
    out.mkdir()
    with instance(cli) as url, contextlib.ExitStack() as stack:
        docker = ["docker", "--host", url]
        provision(docker, args.out / "images.tar")
        guest = Guest(docker)
        stack.callback(guest.close)
        guest.trace(out, args.trace_cycles, {"bridge": "bridge"})
        rows = [spans(guest.call("cycle", network="bridge")[1][:5]) for _ in range(args.cycles + 1)][1:]
        clients = [Engine("mac=" + url) for _ in range(args.clients)]
        for client in clients:
            stack.callback(client.close)
        started = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(args.clients) as pool:
            list(pool.map(lambda client: [client.cycle("arm64-true", "bridge") for _ in range(args.client_cycles)],
                          clients))
        return rows, args.clients * args.client_cycles / (time.perf_counter() - started)


def collect(args):
    with open(args.out / "cycles.csv", "w", newline="") as cycles, \
            open(args.out / "throughput.csv", "w", newline="") as throughput:
        cycles, throughput = (csv.writer(file, lineterminator="\n") for file in (cycles, throughput))
        cycles.writerow(["arm", "boot", "round", *(f"{phase}_ms" for phase in PHASES), "total_ms"])
        throughput.writerow(["arm", "boot", "cycles_per_second"])
        for number in range(args.passes * len(ORDER)):
            arm = ORDER[number % len(ORDER)]
            rows, rate = boot(vars(args)[arm] / "supalight", args.out / f"boot-{number}", args)
            cycles.writerows([arm, number, index, *row] for index, row in enumerate(rows))
            throughput.writerow([arm, number, round(rate, 2)])


def compared(samples):
    control, candidate = (sum(samples[arm], []) for arm in ORDER[:2])
    delta = [after - before for pair in zip(samples["control"], samples["candidate"]) for before, after in zip(*pair)]
    return [statistics.median(control), p95(control), statistics.median(candidate), p95(candidate),
            statistics.median(delta)]


def summarize(out):
    requests = collections.defaultdict(lambda: collections.defaultdict(list))
    rates = collections.defaultdict(list)
    boots = {}
    with open(out / "cycles.csv") as file:
        for row in csv.DictReader(file):
            boots[int(row["boot"])] = row["arm"]
            for phase in [*PHASES, "total"]:
                requests[phase][row["arm"], int(row["boot"])].append(float(row[phase + "_ms"]))
    with open(out / "throughput.csv") as file:
        for row in csv.DictReader(file):
            rates[row["arm"]].append(float(row["cycles_per_second"]))

    def by_arm(lists):
        ordered = collections.defaultdict(list)
        for number in sorted(boots):
            ordered[boots[number]].append(lists[number])
        return ordered

    request_rows = {phase: compared(by_arm({number: lists[arm, number] for number, arm in boots.items()}))
                    for phase, lists in requests.items()}
    traces = {number: measure(out / f"boot-{number}") for number in boots}
    phase_rows = [[label, *compared(by_arm({number: traces[number][0][label]["bridge"] for number in boots}))]
                  for label, _, _, _ in STAGES]
    operations = []
    for label, _, _, _ in STAGES:
        names = sorted({operation for trace in traces.values() for _, _, stage, operation, _ in trace[2] if stage == label})
        for name in names:
            sums = by_arm({number: cycle_sums(trace[2], "bridge", len(trace[1]["bridge"]),
                                              lambda stage, operation: (stage, operation) == (label, name))[0]
                           for number, trace in traces.items()})
            control, candidate = (statistics.median(sum(sums[arm], [])) for arm in ORDER[:2])
            if abs(candidate - control) >= 0.05:
                operations.append([label, name, control, candidate, candidate - control])

    total = request_rows["total"]
    count = sum(len(rows) for (arm, _), rows in requests["total"].items() if arm == "control")
    text = "## Requests, untraced, guest clock\n\n"
    text += (f"{count} bridge cycles per arm over {len(boots)} boots in the order control, candidate, candidate, "
             "control. Each cycle is paired with the cycle of the same index in the neighbouring boot of the other "
             "build. Milliseconds.\n\n")
    text += table(["Request", *COLUMNS], [[phase, *row] for phase, row in request_rows.items()])
    text += f"\nSpeed: the candidate changes the bridge cycle by {total[4]:+.2f} ms, {100 * total[4] / total[0]:+.1f}% of "
    text += f"the control median of {total[0]:.2f} ms.\n\n"
    text += "## Phases, traced, guest clock\n\n"
    text += table(["Phase", *COLUMNS], phase_rows)
    text += "\n## Operations that changed by 0.05 ms or more per cycle\n\n"
    text += table(["Phase", "Operation", "Control", "Candidate", "Difference"], operations)
    ratio = statistics.median(after / before for before, after in zip(rates["control"], rates["candidate"]))
    text += "\n## Throughput under concurrent clients\n\n"
    text += table(["Arm", "Cycles per second by boot", "Median"],
                  [[arm, ", ".join(f"{rate:.1f}" for rate in rates[arm]), statistics.median(rates[arm])]
                   for arm in ORDER[:2]])
    text += (f"\nThroughput guard: {'pass' if ratio >= 0.95 else 'fail'}. Across neighbouring boots the candidate "
             f"runs at a median {100 * ratio:.1f}% of the control and the floor is 95%.\n")
    return text


def main():
    parser = argparse.ArgumentParser(description="Compare bridge cycles on two builds booted alternately.")
    parser.add_argument("control", type=Path, help="build directory holding supalight, supalight-vm and guest/")
    parser.add_argument("candidate", type=Path)
    parser.add_argument("out", type=Path, help="new directory for raw samples and summary.md")
    parser.add_argument("--passes", type=int, default=2)
    parser.add_argument("--cycles", type=int, default=90, help="untraced cycles per boot, two boots per arm per pass")
    parser.add_argument("--trace-cycles", type=int, default=20)
    parser.add_argument("--clients", type=int, default=12)
    parser.add_argument("--client-cycles", type=int, default=48)
    parser.add_argument("--summarize", action="store_true", help="rebuild summary.md from samples already in OUT")
    args = parser.parse_args()
    if not args.summarize:
        args.out.mkdir(parents=True)
        collect(args)
    summary = summarize(args.out)
    (args.out / "summary.md").write_text(summary)
    print(summary)


if __name__ == "__main__":
    main()
