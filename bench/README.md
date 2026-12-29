# Measuring Supalight

The benchmark uses the Docker Engine HTTP API over Unix sockets. It does not change the active Docker context. Use Python 3.9 or later. Preload both images on each engine you want to measure.

```sh
.build/supalight start
host=$(.build/supalight socket)
docker --host "$host" pull --platform linux/arm64 alpine:3.23
docker --host "$host" pull --platform linux/amd64 node:22.23.3-bookworm-slim
python3 bench/cycles.py "Supalight=$host" --rounds 20 > cycles.csv
```

Pass more `NAME=unix:///absolute/path` arguments to rotate the first engine on every round. Use `--native-only` to skip the Node image and Rosetta. The script requires preloaded images, fails on an API error or nonzero container exit, and removes its own containers.

A cycle covers create, start, wait, and remove. Each engine keeps an open HTTP connection when supported. The bridge case allocates a network namespace. The shared case joins the network namespace of a running Alpine sidecar. The AMD64 control and Node process use the same image. Node checks that its reported architecture is `x64`. Round 0 warms each case and is excluded from the summary. This is a small process and network test. It does not run an application suite.

## Memory

`bench/footprint.py` samples the macOS physical footprint of each supplied process group every 50 ms. Find the Supalight process with `pgrep -f 'supalight serve$'`. Apple runs the VM as a separate service. Identify the service that holds this instance's data disk open with the following command.

```sh
lsof -n "${SUPALIGHT_HOME:-$HOME/.supalight}/data.raw"
```

Include both PIDs, separated by a comma. Start the sampler before running the workload. Replace the example PIDs with the two you identified.

```sh
python3 bench/footprint.py Supalight=123,456 --seconds 150 > footprint.csv
```

The footprint is an OS accounting value for the selected processes. It includes guest memory still held by the VM. The CPU column is cumulative. A value in `missing_pids` means the sample covers fewer processes. Confirm whether the VM exited or restarted before interpreting that change.

## First checkpoint

Apple M5 Pro, 48 GiB, macOS 27.0. Supalight used four virtual CPUs, 4096 MiB, the sparse ext4 disk in `fsync` mode, Linux 6.18.71, and Docker Engine 29.5.2. The kernel, guest root, and images were already on disk. Four engines ran in rotation on the same Mac. The [timings for this VM](results/cycles.csv) include one warmup and 20 measured rounds per case. Times below are full cycles in milliseconds. The 95th percentile uses nearest rank.

| Workload | Network | Median | p95 | Range |
| --- | --- | ---: | ---: | ---: |
| ARM64 `/bin/true` | bridge | 92.8 | 111.7 | 81.6–121.3 |
| ARM64 `/bin/true` | shared | 58.2 | 69.4 | 50.9–78.0 |
| AMD64 `/bin/true` | bridge | 117.5 | 128.0 | 105.6–143.2 |
| AMD64 `/bin/true` | shared | 76.7 | 83.0 | 68.2–84.0 |
| AMD64 Node | bridge | 259.4 | 271.8 | 247.3–274.8 |
| AMD64 Node | shared | 225.0 | 239.9 | 209.7–241.5 |

The shared-network Node case spent a median 172.5 ms in the wait request. The same image running `/bin/true` spent 30.6 ms there. Wait includes process execution and cleanup. A faster socket alone has little room to change that gap. Across 1,000 fresh Unix connections, the median request to `/_ping` took 0.36 ms.

Across [seven measured restarts](results/boots.csv) after a warmup, the median from launching `supalight start` to a successful Docker `/_ping` was 753 ms (727–787 ms). A separate client checked readiness every 10 ms. Graceful shutdown took a median 3.18 seconds. The disk already existed.

During the 71.3-second run, the [combined physical footprint](results/footprint.csv) of Supalight and the VM went from 544 MiB to a peak of 750 MiB. CPU time across those two processes was 20.6 seconds. Sixty-five seconds after the run the footprint was still 750 MiB.

### Memory after exit

To reproduce the separate allocation test, restart the VM, run one native container to warm the image, identify the new PIDs, start the sampler, and run the following. The command should print `268435456` before holding the allocation for five seconds.

```sh
docker --host "$host" run --rm --pull=never --platform linux/arm64 --shm-size 384m \
  alpine:3.23 sh -ec 'dd if=/dev/urandom of=/dev/shm/data bs=1M count=256 2>/dev/null; wc -c </dev/shm/data; sleep 5'
```

The host and VM occupied 548 MiB before the allocation, 807 MiB at peak, and 807 MiB 65 seconds after exit. The guest can reuse freed pages while macOS continues to charge them to the VM. This version has a virtio balloon device but no controller that sets its target size.
