# Supalight

Run Docker Engine in a small Linux VM on Apple silicon. Supalight serves a private Docker socket, keeps images and volumes on disk, and releases the VM's memory when idle. It leaves your Docker context alone.

## Try it

Use an Apple silicon Mac with the Command Line Tools, [Blood](https://github.com/anomalyco/blood) 0.0.28, and the Docker CLI with Buildx. The first build needs a working ARM64 Linux builder to compile the kernel and assemble the guest. It also downloads a pinned LLVM archiver, about 52 MB, to package the stream library for the guest. Once built, Supalight runs independently. The [benchmarks](bench/README.md) cover macOS 27.0 and 27.2.1.

```sh
make
.build/supalight start
docker --host "$(.build/supalight socket)" run --rm alpine:3.23 uname -m
.build/supalight status
.build/supalight stop
```

The container should print `aarch64`. For multiple Docker commands in one shell, start Supalight, unset `DOCKER_CONTEXT`, then run `export DOCKER_HOST=$(.build/supalight socket)`. Use `unset DOCKER_HOST` when finished.

`.build/supalight start` waits for Docker to answer. The `socket` command prints the socket address without starting the VM. Every Docker client uses that one socket. If you used the jobs API, see [Breaking changes](#breaking-changes).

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

## The app

`make app` builds `.build/Supalight.app`. Copy it to your Applications folder. The app contains the engine, so nothing else needs installing.

Opening the app starts the engine. The window lists containers, images and volumes, and groups containers by Compose project. Click a container to follow its logs, or click its port to open it in the browser. The power button stops and starts the engine. Closing the window quits the app and leaves the engine to [sleep when idle](#when-the-vm-sleeps).

The app and the command line share one engine and one home directory. If you started the engine from the terminal, the app uses it as it is. The window refreshes once a second. In the background it stops asking when no container runs, so an open window does not keep an idle VM awake.

The app is a [Blood package](app) on Blood's native UI toolkit. It talks to `docker.sock` like any other client and never blocks on it. `make app-check` drives its logic against a temporary engine. `make app-preview` renders every screen in both themes to `.build/previews` without a VM.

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

One-shot tasks use a private `run.sock` and never appear in `docker ps`. Use `docker run -d` on the Docker socket if a command needs to outlive its client. Keep every instance socket private.

### Reuse an image without Docker

While Docker is dormant, one-shot tasks can reuse a prepared image by tag or full image ID. The image must be a single image, or an index with exactly one Linux ARM64 image, and Docker's store must still hold its manifest, config and every layer. Supalight reads the store without changing it and follows the current tag on every task. Anything else starts Docker and takes the usual path. That covers an image that is new, removed, changed or has several ARM64 variants, and a guest built with a different Docker release than Supalight expects.

While Docker runs, a task named by tag is refused if Docker removed or replaced the ARM64 files an earlier task used in this boot. A task given the full `sha256:` image ID still runs from the mounted view until the VM stops. Restart Supalight to use the image again.

During [cleanup](guest/images/pins.go), Supalight tries to keep at most 512 views and drop views for images Docker no longer offers. Cleanup runs when the VM stops or sleeps with Docker running or when Docker starts at boot. The cache can exceed that target between cleanups or if cleanup is delayed. A removed image's layers can still occupy disk space that `docker system df` does not count. An older Supalight build can discard these views when it boots.

## When the VM sleeps

By default, Supalight checks for work after 60 seconds without a connected client. A running task or an open Docker event stream keeps the VM awake. So do running or paused containers, containers with a restart policy, enabled plugins and an active Swarm. Stopped containers without a restart policy can stay on disk.

When idle, the guest stops Docker if it is running and unmounts the disk. A small Blood process holds the Mac sockets open. The next connection to the Docker or task socket wakes the VM.

`supalight status` checks readiness without waking a sleeping VM, starting Docker or resetting the idle timer. It reports `Docker dormant` when a one-shot task woke the VM and Docker hasn't started. The first connection to the Docker socket starts it.

During a transition, the check can wait about five seconds before giving up. `Stopped or starting` (exit code 1) means the check couldn't confirm the VM's state. A running VM started by an older version can also give this result. To switch the VM to the new version, run `supalight stop` and then `supalight start` when you can interrupt your workloads.

Supalight can defer Docker on a new disk or after a verified clean, idle shutdown. It starts Docker at boot for older disks without that record, pending recovery, saved containers (even stopped ones), Swarm data or plugin state. Docker applies restart policies when it starts.

## Stop the VM

Run `.build/supalight stop` to shut down the VM and disable wake until the next start. Use it even if you interrupted `start`.

After sending the request, the [CLI](main.blood) waits up to 30 seconds. If it times out, shutdown can continue. Check `machine.log` in the instance directory. Repeat `stop` to wait again without shortening a container's stop timeout, even if it's unlimited.

A first `stop --force` also starts a graceful shutdown. Only a later `.build/supalight stop --force` during that shutdown asks the [guest](guest/shutdown) to kill all remaining Docker containers. **You can lose unfinished writes.** The guest still tries to sync and unmount the disk. The CLI checks whether the VM stopped. It cannot confirm that the guest received the force request.

## What runs where

Blood manages the CLI, instance lock, data disk and sockets. It starts a separate worker that boots Linux through Apple's Virtualization framework. The worker is also a Blood program. Blood parses its settings, assembles the VM configuration and decides when the VM listens, sleeps and stops. Objective-C sources compiled into the worker keep Apple's objects, delegates and completion handlers. Only that worker loads the framework and has the virtualization entitlement. Keep `supalight`, `supalight-vm` and the `guest` directory together when moving a build. Each instance retains its own MAC address and releases its DHCP lease on normal shutdown.

Docker API connections cross between the Mac and the guest over one framed stream each. The [stream package](stream) decides framing, credit, flow control and close ordering for both ends. It is Blood. The worker takes it as a package dependency. The [guest relay](guest/network.c) links the same package as a static library built for `aarch64-linux-musl`. Native code on each side keeps the sockets, the event loop and shutdown.

The guest boots Supalight's [own Linux kernel](#kernel-maintenance). The read-only Alpine system runs Alpine's packaged `dockerd`, containerd shim and runc, unmodified, with [embedded containerd](https://docs.docker.com/engine/daemon/embedded-containerd/) and integrated BuildKit. This experimental Docker feature runs containerd in the daemon process. It keeps the containerd image store and omits the Kubernetes CRI service. The default OCI runtime is crun 1.32. Use `docker run --runtime=runc` to select runc.

A sparse 24 GiB ext4 disk holds `/var/lib`. New disks use the ext4 journal and support file verity. Supalight disables fast commits on new disks because replaying them after an abrupt VM stop can prevent the disk from mounting.

Existing disks keep their format. Disks with fast commits enabled remain at risk. Use `.build/supalight stop` for a graceful shutdown and keep backups of important data.

The guest uses NAT for outbound traffic. The Docker API stays on Unix sockets and vsock.

For a read-only share, the Mac worker [watches the directory](host/share.m) and sends changed paths to the guest over vsock. A small [Linux module](guest/refresh.c) looks each path up again, drops its cached pages and notifies its watchers. The module also lists the watched paths, which the guest sends back every second for the Mac to check.

The [task launcher](guest/tasks.c) accepts one-shot tasks over vsock only from the host and isolates each one. To prepare an image, it asks a [Go service](guest/images) on a Unix socket that never leaves the guest. The first request starts that service. It looks up images through containerd. While Docker is dormant it reads containerd's store read-only instead. The guest build installs the Go toolchain in a build stage. The Mac needs no Go installation.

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

On a read-only share, Supalight forwards Mac edits to file watchers in containers. A watcher of the file or its directory gets an `inotify` event, and its next read returns the new content. This covers saves in place, saves that replace the file and replaced directories. In the [share test](test/share.py), `node --watch` restarted once for each save.

A save reaches a watcher within two seconds. The Mac's file event service usually reports it in milliseconds, but that service can run seconds late, drop an edit, or stay silent while a program keeps the file open. So once a second the guest also sends the Mac the files and directories that containers watch, and the Mac compares each one, and each entry of a watched directory, with what it last reported. In a test of 25 saves the event service never reported, the slowest event took 0.99 seconds. The check costs one `lstat` per watched path each second.

A watcher that starts less than a second before a save can miss it when the event service also stays silent. Supalight scans the share again when the Mac drops edits or the connection to the guest restarts. Watchers can then get events for files that did not change. Moving the shared directory on the Mac stops the events until you restart Supalight, and `machine.log` says so.

Supalight does not forward Mac edits on a read-write share, so prefer polling there. While no container watches the share, the guest can reuse what it knows about a shared file for about a second. A container that just used a file may then read stale or partial data, or fail to open it, right after an edit on the Mac. Retry after a moment.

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

[Shut down the VM gracefully](#stop-the-vm) and keep backups of data you can't recreate. An abrupt VM stop can lose unfinished writes.

Docker removes a container's directory without syncing its parent. If the VM stops abruptly right after `docker rm`, the container can be listed again without its writable layer and fail to start. Remove it again.

## Breaking changes

Supalight serves one Docker socket with one container list. The jobs API, the `jobs.sock` socket and its separate container list no longer exist. `supalight jobs` and `supalight start --jobs` exit with status 2 and name this section. Nothing listens at `jobs.sock`. Supalight never forwards a jobs request to Docker.

Move each use of the jobs socket as follows.

| Earlier use | Use now |
| --- | --- |
| `supalight start --jobs` | `supalight start`. It waits for Docker. |
| A foreground command without input, such as `docker --host "$(supalight jobs)" run --rm IMAGE COMMAND` | `supalight run IMAGE COMMAND`. Name the command, because `run` ignores the image entrypoint and command. |
| Piped input with `docker run --rm -i` | `docker run --rm -i` with `--host "$(supalight socket)"`. `supalight run` closes standard input. |
| A named or detached job, and `docker start`, `wait`, `logs`, `inspect`, `ps`, `stop`, `kill` or `rm` on it | The same Docker commands with `--host "$(supalight socket)"`. |
| `--env`, `--workdir`, `--user` or `--add-host` | The same flags with `--host "$(supalight socket)"`. `supalight run` takes none of them. It uses the image's environment and working directory and requires the default root user. |
| `--network=none` or `--network=container:ID` | `supalight run --network=none` or `--network=container:ID` with the full ID of a running Docker container. Docker accepts the same flags. |

Review isolation before you move a script to the Docker socket. A job ran without capabilities, behind a seccomp allowlist, in its own user namespace, with a writable layer in guest memory. A Docker container gets Docker's default capabilities and keeps its writable layer on the data disk until you remove it. Add `--rm`, `--cap-drop=ALL` and `--security-opt=no-new-privileges` where a script relied on those limits. `supalight run` keeps the restricted sandbox.

`SUPALIGHT_CACHE_IMAGES` no longer exists. `supalight start` exits with status 2 while the variable is set. Unset it and add `--device=supalight.dev/rosetta=cached` to each trusted AMD64 container, as shown in [Try it](#try-it). Supalight no longer adds the Rosetta cache socket to a container on its own.

A repeated `supalight start` with different [settings](#settings) fails instead of reporting success. Stop the instance first to change them.

Jobs held their files and logs in guest memory. On an instance started by an earlier build, read the logs you need from the jobs socket with that build before you run `supalight stop`. Images prepared for jobs stay on the data disk and work with `supalight run`.

## Settings

Set these before starting a stopped VM. Use the same home for each command that addresses that instance.

`supalight start` on an instance that is running or asleep compares these settings with the ones the instance started with. If any value differs, `start` exits with status 1, names each difference and leaves the instance unchanged. It does not wake a sleeping VM. Run `supalight stop`, then `supalight start` to apply a change. An unset variable requests its default.

`supalight status` prints the host callback ports and the shared directory in effect below the state line. It reads them from the instance directory, so a sleeping VM stays asleep.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SUPALIGHT_HOME` | `~/.supalight` | Private absolute directory for the disk, sockets, locks, and `machine.log`. Supalight creates it with mode 0700. |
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

`make test` runs Blood tests, checks ownership and types, and runs the linter. `make guest` runs the Go tests of the [image service](guest/images) while it builds. `make smoke` needs Python 3.9 or later. It uses a temporary VM to verify concurrent startup, streaming, TCP in both directions, UDP publishing, callback restrictions, task isolation, both OCI runtimes, a local image build, disk persistence, Mac edits reaching watchers on a share, sleep and concurrent wake. The share check pulls the Linux ARM64 `node:22.23.3-bookworm-slim` image. Set `SUPALIGHT_TEST_AMD64=1` to exercise translated Node with and without the cache device.

`make test` also runs `make stream`. It builds the [stream package](stream) as a static library, runs its frame fixtures, and replays 4,152 generated event traces against a scripted peer. The harness checks every payload byte and every buffer address, then compares one digest of all I/O calls, results and state with the value pinned in [the harness](stream/test/check.c). A deliberate protocol change updates the pin for both targets in the same commit. `make stream-linux` builds the package for `aarch64-linux-musl`, then links and runs the harness in an Alpine build stage. `make stream-guest` runs that Linux harness inside a temporary VM. The build fails if the generated [C header](stream/stream_abi.h) differs from the committed copy.

`python3 test/upgrade.py CLI HOME [IMAGE...]` checks that a build opens a home an earlier build saved. `HOME` holds the `data.raw` and `mac-address` of a stopped instance with `alpine:3.23`, a volume `fixture` whose `/known` reads `fixture-volume-v1`, an exited container `stopped` that prints `stopped-ran`, and a container `restarts` with `--restart=always`. The test boots a copy twice. Each boot must keep `alpine:3.23` and every named image, the volume's file, the stopped container's files and output, and the restarted container. Keep saved homes under `.build/homes`.

See the [benchmark instructions and measurements](bench/README.md) for the timed workloads. `make bench` runs the whole suite against a new instance and prints a report.

The tests keep each image they pull as an archive in `.build/images` and load it from there on later runs. When Docker Hub refuses a pull, they fetch the same official image from `mirror.gcr.io`. Delete the directory to pull again.

`make bundle` packs `supalight`, `supalight-vm` and the `guest` directory into `.build/supalight-VERSION-arm64.tar.gz` with a `SHA256SUMS` file. It unpacks the archive again, checks every sum and the worker's signature, then writes the archive's own checksum beside it. Run the smoke test against an unpacked bundle with `SUPALIGHT_BIN=/absolute/path/supalight ./test/smoke`.
