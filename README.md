# Supalight

Run Docker Engine in a small Linux VM on Apple silicon. Supalight serves a private Docker socket, keeps images and volumes on disk, and releases the VM's memory when idle. It leaves your Docker context alone.

## Try it

Use an Apple silicon Mac with the Command Line Tools, [Blood](https://github.com/anomalyco/blood) 0.0.26, and the Docker CLI with Buildx. The first build needs a working ARM64 Linux builder to compile the kernel and assemble the guest. Once built, Supalight runs independently. The [benchmarks](bench/README.md) cover macOS 27.0 and 27.2.1.

```sh
make
.build/supalight start
docker --host "$(.build/supalight socket)" run --rm alpine:3.23 uname -m
.build/supalight status
.build/supalight stop
```

The container should print `aarch64`. For multiple Docker commands in one shell, start Supalight, unset `DOCKER_CONTEXT`, then run `export DOCKER_HOST=$(.build/supalight socket)`. Use `unset DOCKER_HOST` when finished.

`.build/supalight start` waits for Docker to answer. `.build/supalight start --jobs` waits for the [jobs API](#manage-short-lived-jobs) and can leave Docker dormant. The `socket` and `jobs` commands print socket addresses without starting the VM.

If `stop` times out, see [Stop the VM](#stop-the-vm).

If Rosetta is already installed, try a translated Linux AMD64 image.

```sh
.build/supalight start
docker --host "$(.build/supalight socket)" run --rm --platform linux/amd64 \
  node:22.23.3-bookworm-slim node -p process.arch
```

For a trusted AMD64 workload that runs repeatedly, opt into the persistent translation cache. On macOS 14 or later with the Rosetta cache daemon installed, add the device to each container that needs it.

```sh
docker --host "$(.build/supalight socket)" run --rm --platform linux/amd64 \
  --device=supalight.dev/rosetta=cached node:22.23.3-bookworm-slim node -p process.arch
```

The first translation can take seconds. Later containers can reuse the compiled code, even after a VM restart. The device grants access to a shared Rosetta daemon socket. Use it only with trusted images. The cache lives on the data disk under `/var/lib/rosettad` in the guest.

For a client that cannot request devices, pin a trusted image by its full local ID. Pull or build the image first, then restart the instance with the selection.

```sh
host=$(.build/supalight socket)
id=$(docker --host "$host" image inspect node:22.23.3-bookworm-slim --format '{{.Id}}')
.build/supalight stop
SUPALIGHT_CACHE_IMAGES="$id" .build/supalight start
docker --host "$host" run --rm --platform linux/amd64 --user node node:22.23.3-bookworm-slim test -S /run/rosettad/rosetta.sock
```

The [runtime](guest/cache-runtime) checks Docker's local metadata at container creation. Every AMD64 container using a selected ID with crun gets the socket, including commands with different arguments or input. Trust all code you run in those containers. A new image under the same tag needs its own ID. Restart without the setting to clear the selection. The per-container device remains available independently.

## Build from a Git branch

With Supalight running, you can export build artifacts from a public Git repository without a local checkout. In this example, a Git server on [Mac loopback](#networking) port 8080 serves `app.git` and its submodule over HTTP. Both allow anonymous reads.

```sh
docker --host "$(.build/supalight socket)" buildx build --builder default \
  --output type=local,dest=./out 'http://192.0.2.254:8080/app.git#release'
```

BuildKit reads the Dockerfile from the `release` branch and checks out the submodule at the commit that branch records. The files from the final build stage appear in `./out`.

## Run a one-shot command

Use `supalight run` for short, non-interactive commands in an existing Linux ARM64 image. Pull or build the image in the same instance first.

```sh
.build/supalight start
host=$(.build/supalight socket)
docker --host "$host" pull --platform linux/arm64 alpine:3.23
.build/supalight run alpine:3.23 sh -ec 'echo "$$"; uname -m'
id=$(docker --host "$host" image inspect alpine:3.23 --format '{{.Id}}')
.build/supalight run --network=none "$id" echo offline
```

The command runs as PID 1 with the image's environment and working directory. It replaces the image entrypoint and command. Standard input is closed. The CLI streams stdout and stderr and returns the exit code. Disconnecting cancels the task and its descendants.

Each task gets a fresh writable overlay, PID, user, mount, IPC, UTS and cgroup namespaces, a 512-process limit, no capabilities, and a seccomp allowlist. The default bridge gives the task its own network namespace. Use `--network=none` for loopback only or `--network=container:ID` with the full ID of a running Docker container to share its network. Sharing the VM's host network is disabled.

Preparing a new image starts Docker, even with a full image ID. Supalight mounts a read-only view from containerd and keeps it on the data disk. On a later boot or wake that leaves Docker dormant, a tag or full image ID runs from that view without starting Docker. [Reuse has conditions](#reuse-an-image-without-docker). Supalight resolves a tag again on every invocation, so a moved tag applies to the next run. Within one boot, a full image ID can keep working even after Docker removes the tag.

One-shot tasks use a private `run.sock` and never appear in `docker ps`. Use the [jobs socket](#manage-short-lived-jobs) if a command needs to outlive its client. Keep every instance socket private.

## Manage short-lived jobs

Point the Docker CLI at the socket printed by `.build/supalight jobs` to run short-lived Linux ARM64 containers. The Docker CLI can create, start, inspect, list, wait for, stop, kill and remove jobs. The jobs socket has its own container list.

You can ping the jobs API and list jobs without starting Docker. A job starts Docker if it can't [reuse an image](#reuse-an-image-without-docker) prepared by a one-shot task or another job. The first request on the regular Docker socket also starts Docker. Use that socket to pull or build the image first.

```sh
.build/supalight start
docker --host "$(.build/supalight socket)" pull --platform linux/arm64 alpine:3.23
jobs_host=$(.build/supalight jobs)
docker --host "$jobs_host" run --rm --network=none alpine:3.23 \
  sh -c 'echo out; echo err >&2; exit 37'
echo "$?"
```

In the foreground, the CLI streams `out` to stdout and `err` to stderr. The last command prints `37`, the job's exit code. `--rm` removes the job, its files and its logs on exit.

Use `docker run -a stdout` or `-a stderr` to select one output stream. One client can [attach](guest/jobs/attach.go) at startup with `docker run` or, for output only, `docker start -a`.

To pipe input to a foreground job, use `docker run --rm -i` as the default root user. Keep at least one output stream attached. The Docker CLI attaches both stdout and stderr by default.

With the Linux ARM64 Node image stored in this instance, this command prints `arm64`.

```sh
printf '%s\n' 'console.log(process.arch)' |
  docker --host "$jobs_host" run --rm -i --pull=never --network=none node:22.23.3-bookworm-slim node -
```

Closing stdin still lets the job send output. Disconnecting does not cancel the job. If a write to the client fails or exceeds the 15-second deadline per output frame, the service closes the attachment and stdin.

A disconnect or output failure can leave the program with only part of the input followed by a normal end of file. `docker run` may report an error or return the program's exit code. If you need the entire input, have the program check its expected length or checksum.

Use the regular Docker socket for a TTY (`-t`) or a second attachment. You also need it for stdin with `-d`, without `--rm` or as a non-root user.

To run in the background and read the logs later, use `-d` and omit `--rm`.

```sh
id=$(docker --host "$jobs_host" run -d alpine:3.23 sh -c 'echo finished; exit 37')
docker --host "$jobs_host" wait "$id"
docker --host "$jobs_host" logs "$id"
docker --host "$jobs_host" rm "$id"
```

Expect `37` from `wait` and `finished` from `logs`. Starting an exited job again preserves its writable files. Jobs use the same sandbox as one-shot tasks, with a private writable layer in guest memory. Creation resolves the current image tag and pins that image for the job. The image's entrypoint and command apply unless overridden.

Jobs inherit the image environment and working directory. Jobs leave `PATH`, `HOSTNAME` and `HOME` unset unless the image or request supplies them. Use `--env KEY=value` to override a variable or `--env KEY=` to set an empty value. With `--env KEY`, the Docker CLI sends the value from your local environment if set and a bare key otherwise. Anyone who can inspect the job can read supplied values.

Give `--workdir` an existing absolute directory without `..` components. The same rule applies to an image working directory. Jobs collapse repeated slashes and `.` components in requested paths. Jobs do not create missing directories. A start can succeed before the sandbox reports a directory error in the logs and exits with a nonzero status. Omit `--rm` when debugging a detached job. With `-d --rm`, the job and its logs disappear on exit.

```sh
docker --host "$jobs_host" run --rm --network=none --env NODE_ENV=production --workdir /tmp \
  alpine:3.23 sh -c 'printf "%s %s\n" "$NODE_ENV" "$PWD"'
```

This command prints `production /tmp`. Omit `--rm` to keep the job and reuse its settings on restart. `docker inspect` shows the merged `Config.Env` and `Config.WorkingDir`. An empty working directory in inspect means the process starts in `/`.

Inspect keeps bare keys and repeated entries in request order, followed by image entries for names the request omitted. A bare key suppresses the image value. For ordinary names the last assignment still takes effect, so `A=1` followed by `A` launches with `A=1`. For `PATH` and `HOSTNAME`, a final bare key also clears earlier assignments.

The image environment and the merged list each have a limit of 512 entries and 64 KiB, including one terminator per entry. Image entries must contain `=`.

The default network is a private bridge. Use `--network=none` to work offline or `--network=container:ID` to share a running job's network. A full Docker container ID works too, unless the container uses host networking.

Jobs on the default bridge can bind TCP and UDP ports below 1024. Jobs with `--network=none` and one-shot tasks on their own networks cannot. A job or task that joins another network follows that network's port rules.

Use `--add-host` with a DNS name and a literal IP address. For example, this job resolves `npm.internal` on its own loopback interface.

```sh
docker --host "$jobs_host" run --rm --network=none --add-host npm.internal:127.0.0.1 \
  alpine:3.23 getent hosts npm.internal
```

Jobs accept up to 64 extra host entries. Jobs with entries mount a read-only `/etc/hosts` containing loopback aliases and the supplied names. `docker inspect` shows the job's own entries in `HostConfig.ExtraHosts`. A job sharing another job's network inherits its entries at each start and cannot supply its own. Sharing a full-engine container's network does not copy its hosts file. Use the Docker socket for `host-gateway`.

The jobs socket does not support a symbolic link at `/etc/hosts` when a job supplies or inherits host entries, even if it runs as root. Use the full Docker socket in that case. Without host entries, Supalight leaves `/etc/hosts` in place, so it can remain a symbolic link.

For jobs without stdin, use `--user` to run without root. Give a name from the image's `/etc/passwd` or a numeric ID, such as `--user node` or `--user 1000`. To choose the group, append a colon and a group name from the image's `/etc/group` or a numeric ID, as in `--user 1000:1000`. Numeric IDs need no entry in either file. Without a group in the request, the job gets the group of its passwd entry. An ID without an entry gets group 0, as in Docker. The job runs with that kernel user ID, that single group ID and no capabilities. `--user root`, `--user 0`, `--user 0:0` and `--user root:root` run the job as root, the same as without `--user`.

A job with a non-root user is the exception to the `HOME` rule above. Its `HOME` comes from the passwd entry unless the job or image sets a non-empty value. An ID without an entry, or an entry with an empty home, gets `HOME=/`.

```sh
docker --host "$jobs_host" run --rm --network=none --user 1000:1000 alpine:3.23 \
  sh -c 'id -u; id -g; echo "$HOME"; touch /tmp/mine; touch /etc/mine 2>/dev/null || echo denied'
```

This prints `1000`, `1000`, `/` and `denied`. File permissions apply as they do in Docker. Inside the job, files that belong to any other user or group show ID 65534, so `ls -l` and new archives report root's files as `nobody`. Programs such as `su` and `sudo` cannot gain privileges. `docker inspect` shows the requested value in `Config.User`. Supalight resolves the user once, when it creates the job.

`/proc/self/uid_map` and `/proc/self/gid_map` describe the job's user namespace relative to its immediate parent, a namespace inside the sandbox. A job running as user and group 1000 reads the numbers `1000 0 1` in both files, where 0 is its ID in that parent namespace. The job's ID is 1000 both inside the job and in the guest kernel. A program that takes the middle number as the ID outside the job gets 0, so run `id` or read the `Uid` and `Gid` lines of `/proc/self/status` instead.

Creation refuses a user who belongs to additional groups unless you name one group, as in `--user postgres:postgres`. It also refuses root with another group, ID 65534, and account files that link outside the image or through an absolute path. A job with a non-root user fails to start when `/etc` or `/etc/resolv.conf` is a link in its files, and its log shows `Cannot run the job as this user`. A non-root job with host entries reports the same error if `/etc/hosts` is a link. The working directory rule above also covers a directory the user cannot enter. Use the Docker socket for those cases, for `--group-add` and for images that set a non-root `USER`.

After an interrupted start, check `docker ps -a` on the jobs socket for a job left in `created`. Remove unused jobs with `docker rm`. Even an exited job keeps the VM awake. An instance can hold 256 jobs. `docker logs` returns a snapshot of up to 1 MiB of recent combined output. Explicitly stopping Supalight discards all jobs, their files and their logs.

Use `.build/supalight socket` for durable containers, Compose, builds, non-root images, volumes, ports, resource limits, health checks, attaching to running containers, `docker logs -f` and translated images. The jobs socket implements a subset of Docker API v1.48. It never routes a container operation to the full engine.

### Reuse an image without Docker

While Docker is dormant, jobs and one-shot tasks can reuse a prepared image by tag or full image ID. The image must be a single image, or an index with exactly one Linux ARM64 image, and Docker's store must still hold its manifest, config and every layer. Supalight reads the store without changing it and follows the current tag on every job and task. Anything else starts Docker and takes the usual path. That covers an image that is new, removed, changed or has several ARM64 variants, and a guest built with a different Docker release than Supalight expects.

While Docker runs, a new job or a task named by tag is refused if Docker removed or replaced the ARM64 files an earlier job or task used in this boot. A task given the full `sha256:` image ID still runs from the mounted view until the VM stops. Existing jobs keep their files and settings. Restart Supalight to use the image again.

During [cleanup](guest/jobs/pins.go), Supalight tries to keep at most 512 views and drop views for images Docker no longer offers. Cleanup runs when the VM stops or sleeps with Docker running or when Docker starts at boot. The cache can exceed that target between cleanups or if cleanup is delayed. A removed image's layers can still occupy disk space that `docker system df` does not count. An older Supalight build can discard these views when it boots.

## When the VM sleeps

By default, Supalight checks for work after 60 seconds without a connected client. A running task, any job (even an exited one) or an open Docker event stream keeps the VM awake. So do running or paused containers, containers with a restart policy, enabled plugins and an active Swarm. Stopped containers without a restart policy can stay on disk.

When idle, the guest stops Docker if it is running and unmounts the disk. A small Blood process holds the Mac sockets open. The next connection to the Docker, jobs or task socket wakes the VM.

`supalight status` checks readiness without waking a sleeping VM, starting Docker or resetting the idle timer. It reports `Docker dormant` when the jobs API is ready and Docker hasn't started.

During a transition, the check can wait about five seconds before giving up. `Stopped or starting` (exit code 1) means the check couldn't confirm the VM's state. A running VM started by an older version can also give this result. To switch the VM to the new version, run `supalight stop` and then `supalight start` when you can interrupt your workloads. Save any job files and logs you need before stopping.

Supalight can defer Docker on a new disk or after a verified clean, idle shutdown. It starts Docker at boot for older disks without that record, pending recovery, saved containers (even stopped ones), Swarm data or plugin state. Docker applies restart policies when it starts.

## Stop the VM

Run `.build/supalight stop` to shut down the VM and disable wake until the next start. Use it even if you interrupted `start`.

After sending the request, the [CLI](main.blood) waits up to 30 seconds. If it times out, shutdown can continue. Check `machine.log` in the instance directory. Repeat `stop` to wait again without shortening a container's stop timeout, even if it's unlimited.

A first `stop --force` also starts a graceful shutdown. Only a later `.build/supalight stop --force` during that shutdown asks the [guest](guest/shutdown) to kill all remaining Docker containers. **You can lose unfinished writes.** The guest still tries to sync and unmount the disk. The CLI checks whether the VM stopped. It cannot confirm that the guest received the force request.

## What runs where

Blood manages the CLI, instance lock, data disk and sockets. It starts a separate worker that boots Linux through Apple's Virtualization framework. The worker is also a Blood program. Blood parses its settings, assembles the VM configuration and decides when the VM listens, sleeps and stops. Objective-C sources compiled into the worker keep Apple's objects, delegates and completion handlers. Only that worker loads the framework and has the virtualization entitlement. Keep `supalight`, `supalight-vm` and the `guest` directory together when moving a build. Each instance retains its own MAC address and releases its DHCP lease on normal shutdown.

The guest boots Supalight's [own Linux kernel](#kernel-maintenance). The read-only Alpine system runs stock `dockerd` with [embedded containerd](https://docs.docker.com/engine/daemon/embedded-containerd/) and integrated BuildKit. This experimental Docker feature runs containerd in the daemon process. It keeps the containerd image store and omits the Kubernetes CRI service. The default OCI runtime is crun 1.32. Use `docker run --runtime=runc` to select runc.

The guest [rebuilds the containerd task shim](guest/shim) with a [Go scheduler backport](https://go.dev/cl/873403) for a race that can stall container starts. The build also disables transparent huge pages for the shim’s Go heap with `disablethp=1`. Containers do not inherit this setting. Remove the backport when Alpine’s Go toolchain includes the [fix](https://go.dev/issue/83882). Before switching to Alpine’s packaged shim, verify it includes the fix and compare heap mappings and memory use with several containers running.

A sparse 24 GiB ext4 disk holds `/var/lib`. New disks use the ext4 journal and support file verity. Supalight disables fast commits on new disks because replaying them after an abrupt VM stop can prevent the disk from mounting.

Existing disks keep their format. Disks with fast commits enabled remain at risk. Use `.build/supalight stop` for a graceful shutdown and keep backups of important data.

The guest uses NAT for outbound traffic. The Docker API stays on Unix sockets and vsock.

The [guest relay](guest/network.c) accepts jobs connections over vsock only from the host. It forwards requests to a private Unix socket. The first request starts a [Go service](guest/jobs) that looks up images through containerd and uses the [task launcher](guest/tasks.c) for isolation. While Docker is dormant it reads containerd's store read-only instead. The guest build installs the Go toolchain in a build stage. The Mac needs no Go installation.

## Networking

Docker publishes TCP and UDP ports on Mac loopback. Both fixed and dynamically allocated ports work. Try `docker run --rm -p 127.0.0.1:8080:80 nginx:alpine` with the instance's Docker socket selected. A Mac port conflict fails container startup. An explicit guest interface address keeps the mapping inside Linux.

For TCP, the Mac looks up this VM's DHCP lease and opens a connection on the matching virtual bridge. Linux routes that connection to the published container through Docker's firewall. The route accepts traffic only from the Mac gateway and disappears when the port closes. If the lease or route is unavailable, or a burst exceeds the direct connection budget, Supalight uses virtio sockets. Applications may see different source addresses on the two paths.

The build includes a small [Linux module](guest/flow.c) that restores segmentation information on large TCP packets from the virtual network. The guest keeps the bridge MTU and firewall in place. If the guest cannot load the module, Linux uses its usual packet processing. The module runs only in the VM.

UDP forwarding keeps up to 512 peers per mapping and expires idle peers after 90 seconds. Packets can drop under load. The Mac only sends replies to local clients that contacted the published port.

Use `host.docker.internal` for a TCP callback to Mac localhost. The guest DNS server resolves it to `192.0.2.254` on default and named bridges and in bridged tasks. A container with custom DNS can use `--add-host=host.docker.internal:host-gateway`.

**By default, containers can reach every TCP port on Mac loopback through this gateway.** Set `SUPALIGHT_HOST_PORTS=none` to disable it or list the services you want to expose. The Mac enforces the policy even if a container uses the IP directly. It applies to the callback gateway only. It does not filter ordinary outbound traffic.

```sh
.build/supalight stop
SUPALIGHT_HOST_PORTS=3000,8080 .build/supalight start
```

## Share a Mac directory

Bind mounts use guest paths. To share one Mac directory over virtiofs, select it before startup and use `/mnt/share` as the source in Docker. No Mac workspace is shared by default.

```sh
.build/supalight stop
SUPALIGHT_SHARE="$PWD" .build/supalight start
docker --host "$(.build/supalight socket)" run --rm \
  --mount type=bind,source=/mnt/share,target=/work alpine:3.23 ls /work
```

The share is read-only. Set `SUPALIGHT_SHARE_MODE=rw` at startup to let the VM change files on the Mac. Only share a directory you trust every Docker client to access. A share cannot contain the instance's private state. Restart without the setting to remove the share.

The guest can reuse what it knows about a shared file for about a second. A container that just used a file may read stale or partial data, or fail to open it, right after an edit on the Mac. This includes saves that replace the file. Retry after a moment. Container file watchers can miss Mac edits, so prefer polling on a shared tree.

Every open of a shared file crosses to the Mac. Keep `node_modules` and build caches on a named volume to avoid those crossings.

### Watch Mac edits without a bind mount

In a test with Compose 5.8.0 and a Node service, Watch copied asset edits into the container without restarting it. Each of four edits to `version.cjs` restarted `web` and interrupted a request.

Put these rules under `services.web` in `compose.yaml`.

```yaml
develop:
  watch:
    - action: sync
      path: ./src
      target: /home/node/src
      ignore: [version.cjs]
      initial_sync: true
    - action: sync+restart
      path: ./module
      target: /home/node/src
      include: [version.cjs]
      initial_sync: false
```

Keep assets in `./src` and only `version.cjs` in `./module`. Watch skips the module on startup. Start with the current copy in `/home/node/src` and preserve it across restarts. The service user needs write access there and the commands `stat`, `mkdir`, `rmdir` and `rm`.

Use a running instance with the service image already loaded. From the Supalight directory, use the same `SUPALIGHT_HOME` you started it with. Replace `/path/to/project` with your project directory. This example skips the project's `.env` file.

```sh
(
    host=$(.build/supalight socket) || exit 1
    cd /path/to/project || exit 1
    unset DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH
    unset COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
    export DOCKER_HOST="${host:?}" COMPOSE_DISABLE_ENV_FILE=1
    docker --host "$host" compose -f compose.yaml up -d --no-build --pull never web &&
        docker --host "$host" compose -f compose.yaml watch --no-up web
)
```

Wait for Watch to start before editing. Stopping Watch leaves `web` running.

## Return memory while services stay up

On macOS 27 or later, Supalight can use Mac memory as temporary Linux swap. This helps when a short job needs much more memory than a service you want to keep running. Set the swap pool at startup, then limit the job's resident memory with Docker. The feature requires a build with the macOS 27 SDK or later.

```sh
SUPALIGHT_SWAP_MIB=1024 .build/supalight start
docker --host "$(.build/supalight socket)" run --rm \
  --memory=128m --memory-swap=1024m --shm-size=784m alpine:3.23 \
  sh -ec 'dd if=/dev/urandom of=/dev/shm/data bs=1M count=768 2>/dev/null; sha256sum /dev/shm/data'
```

Here the job can use 128 MiB of guest RAM and up to 896 MiB of swap. Docker counts both toward `--memory-swap`. The VM shares the swap pool across containers. Linux can also use it under VM-wide pressure. When Linux discards a free 2 MiB block, Supalight releases its Mac memory. The pool disappears when the VM stops and never uses the guest data disk.

Paging can slow down a job and raise peak memory use. The benefit is a smaller footprint after the job exits. Unused pages in ordinary guest RAM may still count against the Mac until the VM sleeps. Leave swap disabled for workloads that fit comfortably in memory.

### Try 1 GiB of RAM with 3 GiB of swap

A smaller guest can reduce Supalight's footprint on the Mac. Some swap can stay in use after a job exits, and a large job can still run out of memory.

On one Mac, we compared this setup with the default 4 GiB guest without swap. We ran three 1.5 GiB jobs per setup on this kernel and on Alpine's packaged kernel, which earlier builds booted. The smaller guest's median Mac footprint was about 1.3 GiB lower, measured 5 to 8 seconds after each job. Reading back and verifying the data took 0.40 to 0.47 seconds longer. The smaller guest's footprint rose by about 50 MiB from the first job to the third.

Run this from the Supalight directory to check the guest totals. The new instance needs registry access to pull `alpine:3.23`.

```sh
env -i PATH="$PATH" /bin/sh -eu <<'SH'
SUPALIGHT_HOME=$(mktemp -d /tmp/supalight.XXXXXX)
export SUPALIGHT_HOME HOME="${SUPALIGHT_HOME:?}"
trap '.build/supalight stop || exit 1' EXIT
trap 'exit 1' HUP INT TERM
printf 'SUPALIGHT_HOME=%s\n' "$SUPALIGHT_HOME"
SUPALIGHT_MEMORY_MIB=1024 SUPALIGHT_SWAP_MIB=3072 SUPALIGHT_HOST_PORTS=none \
    .build/supalight start
host=$(.build/supalight socket)
docker --host "${host:?}" run --rm alpine:3.23 \
    awk '/^(MemTotal|SwapTotal):/' /proc/meminfo
SH
```

Expect `MemTotal` just under 1 GiB and `SwapTotal` near 3 GiB. The shell requests shutdown on exit and leaves the printed directory on disk. If shutdown fails, retry `.build/supalight stop` with the printed `SUPALIGHT_HOME`.

## Current limits

Use only disposable development data and [shut down the VM gracefully](#stop-the-vm). On two earlier builds, Docker listed a deleted container again after an abrupt VM stop and reported that its writable layer was missing. We don't know whether this still happens in the current release or, if so, how often.

## Settings

Set these before starting a stopped VM. Use the same home for each command that addresses that instance.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SUPALIGHT_HOME` | `~/.supalight` | Private absolute directory for the disk, sockets, locks, and `machine.log`. Supalight creates it with mode 0700. |
| `SUPALIGHT_CACHE_IMAGES` | Empty | Up to 12 comma-separated `sha256:` image IDs for automatic Rosetta cache access with crun. |
| `SUPALIGHT_HOST_PORTS` | `all` | Mac loopback TCP ports allowed through the gateway. Use `none` or a comma-separated list to restrict callbacks. |
| `SUPALIGHT_SHARE` | Empty | Absolute path to one Mac directory mounted at `/mnt/share` in the guest. |
| `SUPALIGHT_SHARE_MODE` | `ro` | Use `rw` for read and write access. |
| `SUPALIGHT_CPUS` | `4` | Virtual CPU count |
| `SUPALIGHT_MEMORY_MIB` | `4096` | Guest memory limit in MiB |
| `SUPALIGHT_SWAP_MIB` | `0` | Optional [host-backed swap](#return-memory-while-services-stay-up) in MiB. Use an even number from 0 to 8192. |
| `SUPALIGHT_IDLE_SECONDS` | `60` | Seconds to wait before checking for idle. Use `0` to keep the VM running. |
| `SUPALIGHT_DISK_SYNC` | `fsync` | Use `full` to flush the drive's internal cache on guest sync requests. |

The guest uses [expedited Linux RCU grace periods](https://docs.kernel.org/admin-guide/kernel-parameters.html) to reduce the time spent cleaning up network namespaces. This can increase CPU use and energy consumption.

The default [fsync mode](https://developer.apple.com/documentation/virtualization/vzdiskimagesynchronizationmode/fsync) reduces write latency. A sudden power loss can lose data still in the drive cache. Choose [full synchronization](https://developer.apple.com/documentation/virtualization/vzdiskimagesynchronizationmode/full) for stronger durability.

Keep `.build/guest` beside the signed executable. If startup fails, check `machine.log` under the selected home. Use `.build/supalight stop` for a graceful shutdown before moving the disk or replacing the guest.

## Kernel maintenance

Every build boots the same kernel. The [guest build](guest/Dockerfile) compiles it from upstream Linux source with [this configuration](guest/kernel.config), and `make smoke` checks that the release ends in `-supalight`.

| Fact | Value |
| --- | --- |
| Source | `linux-7.3.11.tar.xz` from cdn.kernel.org |
| Source SHA-256 | `8113b22d40f3b971283e134e5c666b3ad7f3874d9c1e9bbc0356ca3ff6cfc65e` |
| Release | `7.3.11-supalight` |
| CPU limit | 64, from `CONFIG_NR_CPUS=64` |
| BTF | Missing. The kernel has no debug information, so `/sys/kernel/btf` does not exist. |
| Module signing | The build signs nothing and the kernel has no signing key. It loads unsigned modules and marks itself tainted. |

The kernel also omits 32-bit ARM programs and KVM. The block and ext4 drivers are built in, so the initrd carries no modules. External modules need a build that matches this release and its symbol versions.

Alpine updates do not update this kernel. For a security fix, change the Linux version and checksum in the guest build, review the new configuration defaults and rerun `make smoke`. The build fails if the resolved configuration drops a line of the requested one, and it prints the resolved configuration's SHA-256.

## Verify

`make test` runs Blood tests, checks ownership and types, and runs the linter. `make smoke` needs Python 3.9 or later. It uses a temporary VM to verify concurrent startup, streaming, TCP in both directions, UDP publishing, callback restrictions, task isolation, both OCI runtimes, a local image build, disk persistence, sleep and concurrent wake. Set `SUPALIGHT_TEST_AMD64=1` to exercise translated Node with and without the cache device.

See the [benchmark instructions and measurements](bench/README.md) for the timed workloads.
