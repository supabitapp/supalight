# Measuring Supalight

Use Python 3.9 or later. All workloads address explicit Unix sockets and use cached images. The scripts leave the active Docker context alone.

```sh
.build/supalight start
host=$(.build/supalight socket)
docker --host "$host" pull --platform linux/arm64 alpine:3.23
docker --host "$host" pull --platform linux/amd64 node:22.23.3-bookworm-slim
python3 bench/cycles.py "Supalight=$host" --rounds 20 > cycles.csv
```

## The whole engine in one run

`make bench` builds Supalight, boots a new instance with two CPUs and 8 GiB, runs the [suite](suite.py) against it and stops the instance. It prints a report and keeps the samples in `.build/bench/TIMESTAMP`. Use it before and after a change.

```sh
make bench
make bench SUITE=--quick
make bench SUITE="--suite lifecycle,api --label after-change"
python3 bench/suite.py compare before/summary.json after/summary.json
```

The suite measures five areas through the Docker CLI and the Docker API socket.

| Area | Tests |
| --- | --- |
| `lifecycle` | `docker run --rm`, `docker exec`, 200 MiB through stdout and through stdin, an uncached three-layer build, a pull of an image already present, four starts at once |
| `api` | create, start, wait and remove without a network, and an exec, with no CLI process |
| `storage` | 1 GiB written with `fsync` and read back, on a bind mount of a Mac directory and on a named volume |
| `network` | `iperf3` through a published port with one and four streams, and 200 new HTTP connections |
| `resources` | 20 containers started, sampled with `docker stats` and removed |

A full run takes three warmups, then 30 samples of each latency test and five of each transfer test. `--quick` takes a few samples of smaller transfers. Times are medians of the samples. Rates are the median of each sample's own rate. The command exits with status 1 when any sample fails. Without `iperf3` on the Mac, the throughput tests are skipped and the report says so.

The bind mount test uses a new directory under the Mac's temporary directory and fails unless the Mac sees the file the container wrote.

To measure another engine with the same workload, give its socket a name. Run one engine at a time on a quiet Mac, with the same CPU and memory. Each report records the engine's CPU count, memory, kernel and the Mac's load average, so a comparison shows whether the two runs matched.

```sh
python3 bench/suite.py run "Other=unix:///absolute/path/docker.sock" --out /absolute/path/other
python3 bench/suite.py compare .build/bench/TIMESTAMP/summary.json /absolute/path/other/summary.json
```

The suite names every container, volume and image it creates after its run and removes only those. It pulls `alpine`, `nginx:alpine` and `networkstatic/iperf3` and leaves them in the engine. It is adapted from an [Apache-licensed suite](suite.LICENSE), with the same workloads and sample counts.

## Container cycles

Each cycle uses Docker API v1.48 to create a container, start it, wait for the expected exit code, then remove it. A failed API call or unexpected exit code fails the run. The timer includes all four requests and the process itself. It excludes downloads and Docker CLI startup. The client reuses its HTTP connection when possible.

The native control runs Alpine `/bin/true`. The two AMD64 cases use the same Node image for `/bin/true` and a Node process that verifies `process.arch === "x64"`. Bridge mode creates a network namespace. Shared mode joins the namespace of a running Alpine sidecar. The sidecar is created before the timer and removed afterward.

Add more `NAME=unix:///absolute/path` arguments to interleave engines. The order balances positions and immediate predecessors over a block of rounds. For an even number of engines, use a multiple of the engine count. For an odd number, use a multiple of twice that count. Round zero is an extra warmup. Exclude it when taking medians or nearest-rank p95 values. Compute each percentile from the full cycle column. The medians of individual phases need not add up to the median total.

Use `--native-only` to skip AMD64. On a multi-platform image store, add an ARM64 Node control or opt into the persistent Rosetta cache on one endpoint.

```sh
docker --host "$host" pull --platform linux/arm64 node:22.23.3-bookworm-slim
python3 bench/cycles.py "Supalight=$host" --arm64-node > control.csv
python3 bench/cycles.py "Supalight=$host" --cache-for Supalight > cached.csv
```

## Where one Docker cycle goes

One command boots a disposable instance in a new home under `/tmp`, measures an Alpine `/bin/true` cycle three ways and stops the instance. It needs registry access for `alpine:3.23` and `python:3.14-alpine`, the default four CPUs and 4 GiB, and about 30 seconds after the pulls.

```sh
python3 bench/latency.py /absolute/path/for/samples
```

The script copies a [driver](latency_guest.py) into a privileged container that joins the guest's own namespaces. The driver talks to `/run/docker.sock` directly and reads the guest's monotonic clock, which is also the trace clock.

1. Phase trace. Twenty bridge and twenty shared cycles alternate with kernel tracing on. Process starts and exits are matched to each container ID. Netlink messages, RCU barriers, `iptables` runs and `fsync` calls are assigned to the phase in which they begin. Tracing slows the cycle, so use this stage for shares and the next two for totals.
2. Relay bound. Ninety untraced rounds alternate the Mac socket with the guest socket on the same daemon, in both orders. Each side uses its own clock. The paired difference bounds what the relay adds.
3. Direct runtime. 180 untraced rounds alternate a full Docker cycle with crun driven directly, in both orders. The direct route reuses the OCI configuration Docker generated for the same image. Every cycle gets a new overlay layer, hostname files, cgroup, network namespace and a veth on a private bridge with an address and a default route. It deletes the link, unmounts and removes the layer before the timer stops. An inventory of interfaces, namespaces, mounts, cgroups, layers, bundles, runtime states, snapshots, container records, firewall rules and child processes must match before and after.

The direct route leaves out the Engine API, the container record and its `fsync` calls, containerd metadata and snapshot records, the shim with its log, attach and exec streams, exit events, address management, the libnetwork endpoint records, the per-container `iptables` rule and published ports. It measures the kernel and runtime work alone. It is a diagnostic and no substitute for Docker.

The output directory receives `trace.txt`, `trace.json`, `relay.csv`, `direct.csv`, `leaks.json` and `summary.md`. Add `--summarize` to rebuild the summary from existing samples.

### Compare two guest builds

A change inside the guest produces a different build, so the two arms cannot share a VM. Save each build as a directory holding `supalight`, `supalight-vm` and `guest/`, then pass both.

```sh
python3 bench/teardown.py /builds/control /builds/candidate /absolute/path/for/samples
```

Each pass boots control, candidate, candidate, control in new homes with four CPUs and 4 GiB. The first boot pulls the two images and saves them to `images.tar`. Later boots load that file. Every boot runs three stages on the default bridge.

1. Twenty traced cycles issued in the guest, split into the same phases as above.
2. Ninety untraced cycles issued in the guest and timed on its clock.
3. Twelve clients on the Mac socket running 48 cycles each, reported as cycles per second.

Two passes give 180 untraced cycles per arm per pass. A cycle is paired with the cycle of the same index in the neighbouring boot of the other build. The summary gives each arm's median and p95 and the median paired difference per request and per phase, then lists the traced operations whose per-cycle time moved by 0.05 ms or more. The throughput guard fails when the candidate's median rate falls below 95% of the control's. The run takes about two minutes.

## Published TCP ports

Start one ARM64 Node server per socket. The client alternates engines over Mac loopback, times each complete HTTP response, and checks the result. The first two cases use a 32-byte response on a new or reused connection. The last two reuse the connection for an 8 MiB download and upload. The client compares every downloaded byte and checks the server's reported upload length. Server startup and cleanup fall outside the timer. The smoke test separately echoes random bytes through both forwarding paths.

```sh
docker --host "$host" pull --platform linux/arm64 node:22.23.3-bookworm-slim
python3 bench/ports.py "Supalight=$host" --rounds 120 > ports.csv
```

`bench/paths.py` compares the two TCP paths on one instance. It publishes one server on the default bridge, which the direct route serves, and one on an IPv6-only network, which always uses virtio sockets. One download first moves the port to the direct route. It moves 1 GiB each way with a SHA-256 check and opens new HTTP connections one after another. Each reply carries the peer address the container saw, so the output shows which path every connection took. Run it with `DOCKER_HOST` set to the instance socket.

On an Apple M5 Max with macOS 27.2.1, four virtual CPUs and the Mac in normal use, three rounds gave these ranges.

| | Direct route | Virtio sockets |
| --- | ---: | ---: |
| 1 GiB download, MiB/s | 4,382 to 7,426 | 514 to 528 |
| 1 GiB upload, MiB/s | 1,443 to 4,985 | 282 to 352 |
| New connection, median | about 1.0 ms | 0.39 to 0.40 ms |
| 1,000 new connections, per second | about 1,000 | 2,359 to 2,452 |

A published port starts on virtio sockets and takes the direct route after a connection has moved 16 MiB. A small HTTP request on a new connection then takes 0.36 ms instead of 1.07 ms, and the first large transfer runs at virtio speed.

The direct figures for new connections come from the first 100 connections of a run and from the 99th percentile of a mixed run, because the budget moves the rest to virtio sockets. Before the guest stopped asking the Mac to confirm each new virtio connection, that path ran at 1,768 to 2,001 connections a second.

The budget of 256 direct connections and 48 more a second stays, for two reasons. A storm of new connections opens about 2.4 times faster on virtio sockets, so the budget sends it down the faster path. The second reason is unverified. The commit that added the budget gives none. A limit of the same kind elsewhere is explained by the Mac's packet filter table of 10,000 entries, which every program on the Mac shares. We could not read that table without root. We saw no Mac sockets left behind by 100 closed direct connections. The budget keeps direct connections below about 4,600 in any 90 seconds.

## Startup

Use an existing test disk with the native image preloaded. Stop the instance before measuring it. Each trial starts the engine, checks for a successful Docker `/_ping`, waits for the start command to finish, then stops the engine. With `--first-container` it also completes a native bridge cycle before stopping. Both readiness and first-cycle times start at CLI launch. Repeat `--engine` with separate test instances to rotate the order. The script will start and stop each named instance repeatedly.

```sh
.build/supalight stop
python3 bench/boots.py --rounds 16 --first-container \\
  --engine Supalight "$PWD/.build/supalight" "$host" > boots.csv
```

## Physical memory and CPU

Restart the VM, run one native container and sample its three processes. The Blood listener and VM worker hold the instance lock. The Virtualization service holds the disk. Check the list on a running instance before timing.

```sh
.build/supalight start
docker --host "$host" run --rm --pull=never alpine:3.23 true
home=${SUPALIGHT_HOME:-$HOME/.supalight}
pids=$(lsof -t "$home/machine.lock" "$home/data.raw" | sort -nu | paste -sd, -)
python3 bench/footprint.py "Supalight=$pids" --seconds 150 > footprint.csv
```

Start the workload from another shell while the sampler runs. It reads macOS `phys_footprint` for the supplied processes every 50 ms and sums their cumulative user and system CPU times. An exited process drops out of the footprint and keeps its last observed CPU count. `missing_pids` marks exits. A new VM has new PIDs, so start a new sample after waking it. Measurements exclude separate client processes and any system cache outside the selected processes.

For the allocation test, use a fresh boot and a new sampler. This command should print `268435456` and hold the allocation for five seconds. Keep sampling for at least 65 seconds after exit.

```sh
docker --host "$host" run --rm --pull=never --platform linux/arm64 --shm-size 384m \\
  alpine:3.23 sh -ec 'dd if=/dev/urandom of=/dev/shm/data bs=1M count=256 2>/dev/null; wc -c </dev/shm/data; sleep 5'
```

## M5 Max results

These tests ran on an 18-core M5 Max with 128 GiB and macOS 27.2.1 (26B131). The guest ran Alpine's packaged Linux 7.3.11 kernel, Docker Engine 29.10.2 with embedded containerd, and crun 1.32. These results predate the [kernel Supalight builds from source](../README.md#kernel-maintenance) and have not been repeated on it.

### Managed ARM64 containers

The [updated guest](https://github.com/supabitapp/supalight/commit/db5ca32f9df60fd1d6ab38a124b1474cb2bdc074) completed a native bridge cycle in 36.8 ms at the default four CPUs and 4 GiB. The guest lets crun reuse its verified device filter. On fewer than four CPUs it also gives Docker four Go execution slots so opening container pipes can proceed concurrently. The [smoke test](../test/smoke) checks that an explicit device grant stays local to one container.

Each run alternated the [baseline](https://github.com/supabitapp/supalight/commit/eee46735849afa79a7369e6e4ecba030bee3b296) and updated builds on this Mac with separate copies of the same guest disk. Each row covers 90 measured cycles per build after one warmup. The timer includes create, start, wait and removal through the Docker API. All times are milliseconds.

| Guest | Network | Baseline median | Updated median | Baseline p95 | Updated p95 |
| --- | --- | ---: | ---: | ---: | ---: |
| [4 CPUs, 4 GiB](results/managed-4cpu.csv) | Bridge | 41.79 | 36.84 | 49.06 | 41.84 |
| 4 CPUs, 4 GiB | Shared | 28.04 | 22.81 | 32.33 | 28.86 |
| [2 CPUs, 8 GiB](results/managed-2cpu.csv) | Bridge | 47.19 | 35.45 | 56.10 | 40.50 |
| 2 CPUs, 8 GiB | Shared | 35.38 | 22.07 | 46.83 | 26.72 |

Run both builds with different `SUPALIGHT_HOME` directories and the same CPU and memory settings. Pass their socket URLs to the [cycle benchmark](cycles.py).

```sh
python3 bench/cycles.py "baseline=$baseline" "updated=$updated" --native-only --rounds 90
```

### Guest choices measured alone

Four choices in the guest never show through Docker's interface. Each one was removed alone from [build dcbabb3](https://github.com/supabitapp/supalight/commit/dcbabb3) and compared with the unchanged build. The [paired comparison](#compare-two-guest-builds) ran 360 bridge cycles per arm over eight boots, with four CPUs and 4 GiB. The Go setting applies below four CPUs, so its comparison ran with two. One [suite](#the-whole-engine-in-one-run) run per build, with two CPUs and 8 GiB, gave the last three columns from 30 samples of each command and five of the parallel start. Cycle times are medians in milliseconds.

| Choice | Cycle with | Cycle without | Paired difference | `docker run --rm` | `docker exec` | Four starts at once |
| --- | ---: | ---: | ---: | --- | --- | --- |
| [crun as the default runtime](results/choice-crun.csv) | 34.79 | 49.45 | +14.36, +41% | 52.4 to 67.0 ms | 14.6 to 24.6 ms | 34.8 to 26.1 per second |
| [Embedded containerd](results/choice-embedded-containerd.csv) | 34.96 | 37.42 | +2.44, +7% | 52.4 to 56.4 ms | 14.6 to 15.2 ms | 34.8 to 33.3 per second |
| [Four Go execution slots on two CPUs](results/choice-go-slots.csv) | 35.20 | 55.57 | +19.96, +57% | 52.4 to 52.3 ms | 14.6 to 14.6 ms | 34.8 to 31.8 per second |
| [Expedited RCU grace periods](results/choice-expedited-rcu.csv) | 36.97 | 59.85 | +21.98, +59% | 52.4 to 66.3 ms | 14.6 to 14.8 ms | 34.8 to 29.9 per second |

Comparing the unchanged build with itself gave a paired difference of -0.27 ms, 0.8% of the cycle. Supalight keeps all four choices. The phase trace follows crun, so the comparison without crun reports request times only. Other work ran on the Mac during these runs.

### Boot by stage

Marks in the worker, the kernel log and the boot script split one `supalight start` on an existing disk into stages. Each column is the median of 12 boots in milliseconds, with Rosetta installed. The first is [build dcbabb3](https://github.com/supabitapp/supalight/commit/dcbabb3). The second is [build 788ff6b](https://github.com/supabitapp/supalight/commit/788ff6b), which boots without an initrd and polls for the Rosetta cache socket every millisecond.

| Stage | Before | After |
| --- | ---: | ---: |
| `supalight start` to the VM start call | 29.9 | 30.0 |
| VM start call to its completion | 79.1 | 78.6 |
| Completion to the kernel's first timestamp | 61.7 | 60.3 |
| Kernel to its first program | 46.9 | 54.9 |
| initrd script, then init to the boot script | 14.0 | 1.5 |
| Mounts, network device and data disk | 9.2 | 10.0 |
| Rosetta mounts and cache daemon | 13.6 | 4.6 |
| Firewall rules, DNS and the host gateway | 4.2 | 4.4 |
| dockerd start to its first answer | 203.5 | 215.5 |
| Answer to `supalight start` returning | 0.8 | 0.8 |

The kernel takes 8 ms longer to reach its first program because it now mounts the system disk itself. Docker's own start varied from 160 to 265 ms between boots, so the two columns' totals do not compare. The [alternating comparison](results/boots-initrd-rosetta.csv) of 48 rounds with the [startup benchmark](#startup) gave a median 459 ms before, 448 ms without the initrd and 440 ms with both changes. The paired difference of both changes was -19.4 ms.

### HTTP over Mac loopback

The HTTP and memory results use the [split CLI and worker](https://github.com/supabitapp/supalight/commit/faffd857d63f0acf9725180a129d0f5b9c077324) with two virtual CPUs and 8 GiB. The HTTP test rotated with another engine on this Mac. Its CSV contains only this instance's rows. The table shows warm times in milliseconds.

The [HTTP samples](results/ports.csv) include two 200-round passes with the initial engine order reversed. The table pools both passes after excluding each warmup. Upload timing varied across passes. The medians were 2.16 ms and 1.82 ms.

| Request | Median | p95 |
| --- | ---: | ---: |
| 32 bytes, new connection | 0.434 | 0.545 |
| 32 bytes, reused connection | 0.180 | 0.220 |
| 8 MiB download | 1.267 | 2.080 |
| 8 MiB upload | 1.954 | 3.231 |

### Memory and wake

In [one allocation test](results/footprint-m5-max.csv), macOS charged the three Supalight processes a combined 494 MiB after running Alpine. Writing 256 MiB into a container's shared memory raised the footprint to 759 MiB. It stayed near 760 MiB after the container exited. With the default 60-second idle setting, the VM worker and virtualization service exited and the remaining listener used 1.47 MiB.

## M5 Pro results

Measured on an Apple M5 Pro with 18 cores and 48 GiB, macOS 27.0 (26A425). [Supalight dc80a4d](https://github.com/supabitapp/supalight/commit/dc80a4d5809254b0c972a4d767b0937de36af82a) used 4 virtual CPUs, 4 GiB, Alpine's packaged Linux 7.3.11 kernel, Docker Engine 29.10.2 with embedded containerd, crun 1.32 and a persistent ext4 disk with fast commits and `fsync`. The Mac stayed in normal use. Treat small differences as approximate. These results also predate the kernel Supalight builds from source.

The allocation test and cold cache sequence ran just before the cache socket was made accessible to non-root containers. They used a native workload and a root process, respectively. Except for the repeat startup test, all times here precede the [fix for slow shutdowns](https://github.com/supabitapp/supalight/commit/581f3bdb1946475978213b9b03e102619a1b0d59). Shutdown timings use an engine with no running containers.

Four engines ran in rotation on the same Mac. The table shows Supalight's [20 measured rounds](results/cycles.csv) per case in milliseconds, with the [first checkpoint](https://github.com/supabitapp/supalight/blob/aa4161449df0969431394f05d99044bb8ed1cc9e/bench/README.md) for context. Both used the same image versions. The kernel, engine, runtime, disk format and ordering changed between checkpoints, so this comparison measures their combined effect.

| Command | Network | First median | Current median | Current p95 |
| --- | --- | ---: | ---: | ---: |
| ARM64 `/bin/true` | bridge | 92.8 | 52.0 | 65.0 |
| ARM64 `/bin/true` | shared | 58.2 | 37.6 | 43.8 |
| AMD64 `/bin/true` | bridge | 117.5 | 79.3 | 87.9 |
| AMD64 `/bin/true` | shared | 76.7 | 59.3 | 66.6 |
| AMD64 Node | bridge | 259.4 | 221.4 | 243.3 |
| AMD64 Node | shared | 225.0 | 209.7 | 226.1 |

### Translation

The [paired cache run](results/cache.csv) included the same VM twice, once with the device and once without it. Each configuration had its own sidecar. The [first cached Node cycle](results/cache-first.csv) took 2.49 s and added 61.2 MiB on the guest disk. The next took 145 ms, and the first cached cycle after restarting the VM took 161 ms. The cache is opt-in because a one-off command can be much slower to finish.

| AMD64 Node | Without cache | With warm cache | Warm p95 |
| --- | ---: | ---: | ---: |
| Bridge | 219.5 ms | 159.6 ms | 175.7 ms |
| Shared | 209.2 ms | 135.9 ms | 154.7 ms |

In a [separate single-engine run](results/control.csv) with both platforms of the same Node release, the native shared-network cycle took 40.6 ms versus 194.1 ms for AMD64 without the cache. This measures the complete lifecycle, including the different binaries and translation.

### Boot, shutdown and memory

Over [16 measured restarts](results/boots.csv) the median time to a successful engine ping was 551 ms. The first native bridge cycle finished 623 ms after launch. Graceful stop took 88 ms. In a [separate wake test](results/wake.csv) with a one-second idle threshold, batches of 24 simultaneous ping requests finished in a median 490 ms over 12 measured wakes.

A [repeat of the 16-start test](results/boots-after.csv) on the fixed guest under heavier host load took 626 ms to ping, 717 ms through the first container, and 147 ms to stop at the median. All trials shut down cleanly. Host activity varied across the two runs, so the difference between them does not isolate the effect of the fix.

The [physical footprint summary](results/footprint.csv) includes the socket listener, VM worker and Virtualization service. The 70.3-second mixed run used 15.9 CPU-seconds across those processes. The listener remained available after the VM exited. Times in the last two columns start at workload completion.

| Workload | Before | Peak | 30 s later | 65 s later |
| --- | ---: | ---: | ---: | ---: |
| Mixed cycles | 429 MiB | 611 MiB | 611 MiB | 2.2 MiB |
| 256 MiB allocation | 426 MiB | 693 MiB | 694 MiB | 2.2 MiB |

The peak covers only the active interval. Memory can rise slightly afterward. The allocation test ran concurrently on all four engines. It shows that the VM can hold freed pages until it sleeps. A VM kept awake by a service or an open API connection can retain those pages indefinitely.
