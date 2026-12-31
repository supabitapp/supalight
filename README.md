# Supalight

Run Docker Engine in a small Linux VM on Apple silicon. Supalight serves a private Docker socket, keeps images and volumes on disk, and releases the VM's memory when idle. It adds a `supalight` Docker context and leaves your current one selected.

## Try it

Use an Apple silicon Mac with the Command Line Tools, [Blood](https://github.com/anomalyco/blood) 0.0.28, and the Docker CLI with Buildx. The first build needs a working ARM64 Linux builder to compile the kernel and assemble the guest. It also downloads a pinned LLVM archiver and linker, about 52 MB, to build the guest's Blood program on the Mac against the C library of the guest's Alpine release. Once built, Supalight runs independently. The [benchmarks](bench/README.md) cover macOS 27.0 and 27.2.1.

```sh
make
.build/supalight start
docker --context supalight run --rm alpine:3.23 uname -m
.build/supalight status
.build/supalight stop
```

The container should print `aarch64`. The first `start` adds a Docker context named `supalight` for the instance in `~/.supalight`. If no other Docker engine is set up, it also selects that context, so plain `docker` commands work. Otherwise run `docker context use supalight` to switch. For an instance with its own `SUPALIGHT_HOME`, unset `DOCKER_CONTEXT` and run `export DOCKER_HOST=$(.build/supalight socket)`.

`.build/supalight start` waits for Docker to answer. The `socket` command prints the socket address without starting the VM. Every Docker client uses that one socket. If you used the jobs API, `supalight run` or `SUPALIGHT_SWAP_MIB`, see [Breaking changes](#breaking-changes).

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

The command line comes with the app, at `Supalight.app/Contents/Resources/engine/supalight`. Link it into a directory on your `PATH` to use it from a terminal. The app and the command line share one engine and one home directory. If you started the engine from the terminal, the app uses it as it is. The window refreshes once a second. In the background it stops asking when no container runs, so an open window does not keep an idle VM awake.

The app is a [Blood package](app) on Blood's native UI toolkit. It talks to `docker.sock` like any other client and never blocks on it. `make app-check` drives its logic against a temporary engine. `make app-preview` renders every screen in both themes to `.build/previews` without a VM.

## Build from a Git branch

With Supalight running, you can export build artifacts from a public Git repository without a local checkout. In this example, a Git server on [Mac loopback](#networking) port 8080 serves `app.git` and its submodule over HTTP. Both allow anonymous reads.

```sh
docker --host "$(.build/supalight socket)" buildx build --builder default \
  --output type=local,dest=./out 'http://192.0.2.254:8080/app.git#release'
```

BuildKit reads the Dockerfile from the `release` branch and checks out the submodule at the commit that branch records. The files from the final build stage appear in `./out`.

## When the VM sleeps

By default, Supalight checks for work after 60 seconds without a connected client. An open Docker event stream keeps the VM awake. So do running or paused containers, containers with a restart policy, enabled plugins and an active Swarm. Stopped containers without a restart policy can stay on disk.

When idle, the guest stops Docker and unmounts the disk. A small Blood process holds the Mac socket open. The next connection to the Docker socket wakes the VM. Docker starts on every boot and wake, and applies restart policies when it starts.

`supalight status` checks readiness without waking a sleeping VM or resetting the idle timer.

During a transition, the check can wait about five seconds before giving up. `Stopped or starting` (exit code 1) means the check couldn't confirm the VM's state. A running VM started by an older version can also give this result. To switch the VM to the new version, run `supalight stop` and then `supalight start` when you can interrupt your workloads.

## Stop the VM

Run `.build/supalight stop` to shut down the VM and disable wake until the next start. Use it even if you interrupted `start`.

After sending the request, the [CLI](main.blood) waits up to 30 seconds. If it times out, shutdown can continue. Check `machine.log` in the instance directory. Repeat `stop` to wait again without shortening a container's stop timeout, even if it's unlimited.

A first `stop --force` also starts a graceful shutdown. Only a later `.build/supalight stop --force` during that shutdown asks the [guest](guest/shutdown) to kill all remaining Docker containers. **You can lose unfinished writes.** The guest still tries to sync and unmount the disk. The CLI checks whether the VM stopped. It cannot confirm that the guest received the force request.

## What runs where

Blood manages the CLI, instance lock, data disk and sockets. It starts a separate worker that boots Linux through Apple's Virtualization framework. The worker is also a Blood program. Blood parses its settings, assembles the VM configuration and decides when the VM listens, sleeps and stops. Objective-C sources compiled into the worker keep Apple's objects, delegates and completion handlers. Only that worker loads the framework and has the virtualization entitlement. Keep `supalight`, `supalight-vm` and the `guest` directory together when moving a build. Each instance retains its own MAC address and releases its DHCP lease on normal shutdown.

Docker API connections cross between the Mac and the guest over one framed stream each. The [stream package](stream) decides framing, credit, flow control and close ordering for both ends. It is Blood. The worker takes it as a package dependency. So does the guest's [own program](guest), which is Blood as well. On the Mac, Objective-C keeps the sockets, the event loop and shutdown.

The guest boots Supalight's [own Linux kernel](#kernel-maintenance). The read-only Alpine system runs Alpine's packaged `dockerd`, containerd shim and runc, unmodified, with [embedded containerd](https://docs.docker.com/engine/daemon/embedded-containerd/) and integrated BuildKit. This experimental Docker feature runs containerd in the daemon process. It keeps the containerd image store and omits the Kubernetes CRI service. The default OCI runtime is crun 1.32. Use `docker run --runtime=runc` to select runc.

A sparse 24 GiB ext4 disk holds `/var/lib`. New disks use the ext4 journal and support file verity. Each time the VM sleeps or stops, the guest discards the disk's free blocks, so `data.raw` returns the space of removed images, containers and volumes to the Mac. Supalight disables fast commits on new disks because replaying them after an abrupt VM stop can prevent the disk from mounting.

Existing disks keep their format. Disks with fast commits enabled remain at risk. Use `.build/supalight stop` for a graceful shutdown and keep backups of important data.

The guest uses NAT for outbound traffic. The Docker API stays on Unix sockets and vsock.

The Mac worker [follows the directories](host/share.m) that containers watch and sends each changed path with its state to the guest over vsock. A small [Linux module](guest/refresh.c) looks each path up again, drops its cached pages and notifies its watchers. It leaves a file alone while a container has it open for writing. The module also lists the watched paths, which a [Blood program](guest/share.blood) in the guest sends to the Mac every second, and it records the state each container change produced so that a container's own write is not announced twice.

## Networking

Docker publishes TCP and UDP ports on the Mac at the address you give. `-p 8080:80` listens on every Mac interface over IPv4 and IPv6, so other machines on your network can reach it. `-p 127.0.0.1:8080:80` and `-p [::1]:8080:80` listen on loopback only. Any other Mac address listens on that address alone. Both fixed and dynamically allocated ports work. Try `docker run --rm -p 127.0.0.1:8080:80 nginx:alpine` with the instance's Docker socket selected.

When you leave the Mac port to Docker, as in `-p 80`, it comes from 40000 to 60999. Other engines count up from 32768, so both can run at once. A port already in use, or an address the Mac does not have, fails container startup. The error names the address and port, as in `bind 127.0.0.1:8080 on the Mac: Address in use`. macOS lets another program hold a port on one address while Supalight takes the same port on every interface. The more specific listener then receives the traffic for its address.

Ports below 1024 work on every interface, as in `-p 80:80`. macOS refuses them on one specific address without root, so `-p 127.0.0.1:80:80` fails with `Permission denied`. Supalight has no privileged helper. With the macOS firewall on, macOS decides whether `supalight-vm` may accept connections from other machines. We have not tested that prompt.

A TCP connection reaches the container on one of two paths. Virtio sockets open a connection about three times faster. The direct route carries a large transfer more than ten times faster. Every published port starts on virtio sockets. Once a connection that moved 16 MiB has closed, later connections to that port take the direct route. Applications may see different source addresses on the two paths.

For the direct route, the Mac looks up this VM's DHCP lease and opens a connection on the matching virtual bridge. Linux routes that connection to the published container through Docker's firewall. The route accepts traffic only from the Mac gateway and disappears when the port closes. If the lease or route is unavailable, Supalight uses virtio sockets.

Direct connections have a budget of 256, refilled at 48 a second. A storm of new connections beyond it uses virtio sockets. The [path comparison](bench/README.md#published-tcp-ports) has the numbers.

The build includes a small [Linux module](guest/flow.c) that restores segmentation information on large TCP packets from the virtual network. The guest keeps the bridge MTU and firewall in place. If the guest cannot load the module, Linux uses its usual packet processing. The module runs only in the VM.

UDP forwarding keeps up to 512 peers per mapping and expires idle peers after 90 seconds. Packets can drop under load. The Mac only sends replies to clients that contacted the published port. On a Mac with several interfaces, a reply to a port published on every interface leaves from the address macOS routes it through.

Use `host.docker.internal` for a TCP callback to Mac localhost. The guest DNS server resolves it to `192.0.2.254` on default and named bridges. A container with custom DNS can use `--add-host=host.docker.internal:host-gateway`.

**By default, containers can reach every TCP port on Mac loopback through this gateway.** Set `SUPALIGHT_HOST_PORTS=none` to disable it or list the services you want to expose. The Mac enforces the policy even if a container uses the IP directly. It applies to the callback gateway only. It does not filter ordinary outbound traffic.

```sh
.build/supalight stop
SUPALIGHT_HOST_PORTS=3000,8080 .build/supalight start
```

## Bind mount Mac folders

Bind mounts take Mac paths. `/Users`, `/Volumes`, `/private`, `/tmp` and `/var/folders` are shared with the VM at the same paths, writable, on every start. There is nothing to configure.

```sh
docker --host "$(.build/supalight socket)" run --rm -v "$PWD":/app -w /app alpine:3.23 ls
```

A Compose file with a relative bind works the same way. For a `-v` bind, Docker creates a missing source directory on the Mac. A source outside those five folders is a path inside the VM.

**Every Docker client on the socket can read and change every file your Mac account can under those folders.** Keep the socket private. macOS may ask before `supalight-vm` first reads a protected folder such as Documents or a removable disk.

Files a container creates belong to your Mac account. The Mac checks access as your account, so a container user's ID does not restrict it. Inside a container, a shared file appears to belong to whichever user last asked the Mac about it, and the VM keeps that answer for about a second. `root` sees `root` and user 1000 sees user 1000, but a user who looks within a second of another can see the other's IDs. `chown` succeeds and changes nothing. `chmod` changes the mode on the Mac. Set-user-ID bits and device files on a share have no effect.

The instance directory holds the data disk and the sockets. The VM mounts an empty read-only directory over it, so a bind mount of it, or of a folder above it, shows nothing there. That stops a container from reading or damaging the disk by accident. It does not stop a Docker client that asks for it. A privileged container can unmount the cover or mount the share again, and a bind with `bind-recursive=disabled` skips the cover.

macOS cannot eject a disk under `/Volumes` after a container has opened files on it. Run `supalight stop` first, or wait for the VM to sleep.

Supalight forwards Mac edits to file watchers in containers. A watcher of the file or its directory gets an `inotify` event, and its next read returns the new content, also through a descriptor it already holds. This covers saves in place, saves that keep the old modification time, saves that replace the file, deletions and replaced directories. In the [share test](test/share.py), `node --watch` restarted once for each save. A change of mode or owner on the Mac is announced as a modification too, because the Mac cannot tell it from a save that restored the file's times.

A watch ends when its path stops leading to its file. That happens when the Mac replaces or deletes the file or a directory above it. The watcher gets `IN_DELETE_SELF` and `IN_IGNORED`, as it does on Linux when a watched file is replaced, and can watch the path again. Under memory pressure Linux can forget where an idle watched file lives. Mac edits to that file then go unannounced until a container uses the file again.

A save reaches a watcher within two seconds. The Mac's file event service usually reports it in milliseconds, but that service can run seconds late, drop an edit, or stay silent while a program keeps the file open. In our tests it ran late for a few minutes after 60,000 files were created and deleted. So once a second the guest also sends the Mac the files and directories that containers watch, and the Mac compares each one, and each entry of a watched directory, with what it last reported. The check costs one `lstat` per watched path each second. The Mac follows only the directories that containers watch, never the whole shared tree.

A container's own change is announced once, by Linux, and the Mac's report of it is dropped. In the share test a container appended to a file about 130 times beside a watcher while the Mac saved other files in the same directory. The watcher got one event per append, and a service that rewrites a module it loads never restarted itself. The guest reads the file's state from the Mac when a container closes a watched file it changed, and drops only a report of exactly that state. So a Mac save after a container's write is still announced. In a test, all 15 Mac saves made 20 ms after a container's write were announced, and 9 of 15 made 2 ms after it, before Linux had closed the file. Reading that state costs one request per changed file. A container that wrote 4,000 small files into a watched directory took about 8% longer than before, and the same test in a directory nobody watches took the same time.

Three limits remain. While a container holds a file open for writing, Mac edits to that file are not announced and its cached pages stay. For a file nobody watched when a container changed it, and for a name a container deleted, the guest drops the Mac's first report within two seconds without comparing states. A change a container makes through a memory mapping raises no event in Linux, so the watcher gets one event for it, from the Mac's report.

A watcher that starts less than a second before a save can miss it when the event service also stays silent. When the Mac's event service drops edits, the next once-a-second check finds them. When the connection to the guest restarts, Supalight reports every watched path again, and the names that disappeared meanwhile. Watchers can then get events for files that did not change.

While no container watches a file or its directory, the VM can reuse what it knows about that file for about a second. A container that just used it may then read stale or partial data, or fail to open it, right after an edit on the Mac. Retry after a moment.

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

## Current limits

[Shut down the VM gracefully](#stop-the-vm) and keep backups of data you can't recreate. An abrupt VM stop can lose unfinished writes.

Docker removes a container's directory without syncing its parent. If the VM stops abruptly right after `docker rm`, the container can be listed again without its writable layer and fail to start. Remove it again.

A container start can hang under heavy parallel load. In [stress runs](test/stall.py) with 12 clients per VM, this happened about once in 10,000 starts. The process Docker starts beside each container is built with Go 1.27.5, where [garbage collection can wait forever](https://github.com/golang/go/issues/81759). The container stays in `Created`, and so does any request for it. Restart Supalight to clear it. Other containers keep working. The guest takes the fix from Alpine once its `containerd` package is built with Go 1.27.6 or later. Run `docker version --format '{{.Server.GoVersion}}'` to see the version Docker itself was built with.

## Breaking changes

Supalight serves one Docker socket with one container list. The jobs API, the `jobs.sock` socket and its separate container list no longer exist. Neither do `supalight run` and its `run.sock` socket. `supalight jobs`, `supalight start --jobs` and `supalight run` exit with status 2 and name this section. Nothing listens at `jobs.sock` or `run.sock`. Supalight never forwards a jobs request to Docker.

Move each use of the jobs socket or `supalight run` as follows.

| Earlier use | Use now |
| --- | --- |
| `supalight start --jobs` | `supalight start`. It waits for Docker. |
| A foreground command, such as `supalight run IMAGE COMMAND` or `docker --host "$(supalight jobs)" run --rm IMAGE COMMAND` | `docker run --rm IMAGE COMMAND` with `--host "$(supalight socket)"`. Add `--entrypoint` where a script relied on `supalight run` replacing the image entrypoint. |
| Piped input with `docker run --rm -i` | The same command with `--host "$(supalight socket)"`. |
| A named or detached job, and `docker start`, `wait`, `logs`, `inspect`, `ps`, `stop`, `kill` or `rm` on it | The same Docker commands with `--host "$(supalight socket)"`. |
| `--env`, `--workdir`, `--user`, `--add-host`, `--network=none` or `--network=container:ID` | The same flags with `--host "$(supalight socket)"`. |

Review isolation before you move a script to the Docker socket. A job or a `supalight run` task ran without capabilities, behind a seccomp allowlist, with a writable layer in guest memory. A Docker container gets Docker's default capabilities and keeps its writable layer on the data disk until you remove it. Add `--rm`, `--cap-drop=ALL` and `--security-opt=no-new-privileges` where a script relied on those limits.

`SUPALIGHT_CACHE_IMAGES` no longer exists. `supalight start` exits with status 2 while the variable is set. Unset it and add `--device=supalight.dev/rosetta=cached` to each trusted AMD64 container, as shown in [Try it](#try-it). Supalight no longer adds the Rosetta cache socket to a container on its own.

`SUPALIGHT_SWAP_MIB` and the Mac-backed swap pool no longer exist. `supalight start` exits with status 2 while the variable is set. Unset it and give the VM the memory its jobs need with `SUPALIGHT_MEMORY_MIB`. The VM returns its memory to the Mac when it sleeps.

`SUPALIGHT_SHARE` and `SUPALIGHT_SHARE_MODE` no longer exist, and neither does `/mnt/share`. `supalight start` exits with status 2 while either variable is set. Unset them and use the Mac path as the bind source, as shown in [Bind mount Mac folders](#bind-mount-mac-folders). The folders are always writable. Add `:ro` to a bind that must not change Mac files.

A repeated `supalight start` with different [settings](#settings) fails instead of reporting success. Stop the instance first to change them.

Jobs held their files and logs in guest memory. On an instance started by an earlier build, read the logs you need from the jobs socket with that build before you run `supalight stop`. Images stay on the data disk. An instance that used `supalight run` keeps read-only views of those images, so `docker rmi` may not free their space. Delete its home directory to start clean.

## Settings

Set these before starting a stopped VM. Use the same home for each command that addresses that instance.

`supalight start` on an instance that is running or asleep compares these settings with the ones the instance started with. If any value differs, `start` exits with status 1, names each difference and leaves the instance unchanged. It does not wake a sleeping VM. Run `supalight stop`, then `supalight start` to apply a change. An unset variable requests its default.

`supalight status` prints the host callback ports in effect below the state line. It reads them from the instance directory, so a sleeping VM stays asleep.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SUPALIGHT_HOME` | `~/.supalight` | Private absolute directory for the disk, sockets, locks, and `machine.log`. Supalight creates it with mode 0700. |
| `SUPALIGHT_HOST_PORTS` | `all` | Mac loopback TCP ports allowed through the gateway. Use `none` or a comma-separated list to restrict callbacks. |
| `SUPALIGHT_CPUS` | Every core | Virtual CPU count, at most 64 |
| `SUPALIGHT_MEMORY_MIB` | Half the Mac's memory, at most `8192` | Guest memory limit in MiB |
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
| Relayed connections | About 32,000 at once. The VM worker closes new ones beyond that |
| BTF | Missing. The kernel has no debug information, so `/sys/kernel/btf` does not exist. |
| Module signing | The build signs nothing and the kernel has no signing key. It loads unsigned modules and marks itself tainted. |

The kernel also omits 32-bit ARM programs and KVM. The block and ext4 drivers are built in, so the kernel mounts the system disk itself and boots without an initrd. External modules need a build that matches this release and its symbol versions.

Alpine updates do not update this kernel. For a security fix, change the Linux version and checksum in the guest build, review the new configuration defaults and rerun `make smoke`. The build fails if the resolved configuration drops a line of the requested one, and it prints the resolved configuration's SHA-256.

## Verify

`make test` runs Blood tests, checks ownership and types, and runs the linter. `make smoke` needs Python 3.9 or later. It uses a temporary VM to verify concurrent startup, streaming, TCP in both directions, UDP publishing, callback restrictions, both OCI runtimes, a local image build, disk persistence, disk space returning to the Mac, bind mounts of Mac folders, Mac edits reaching watchers, sleep and concurrent wake. The datagram and share checks load the Linux ARM64 `node:22.23.3-bookworm-slim` image. Set `SUPALIGHT_TEST_AMD64=1` to exercise translated Node with and without the cache device.

`make test` also runs `make stream`. It builds the [stream package](stream) as a static library, runs its frame fixtures, and replays 4,152 generated event traces against a scripted peer. The harness checks every payload byte and every buffer address, then compares one digest of all I/O calls, results and state with the value pinned in [the harness](stream/test/check.c). A deliberate protocol change updates the pin for both targets in the same commit. `make stream-linux` builds the package for `aarch64-linux-musl`, then links and runs the harness in an Alpine build stage. `make stream-guest` runs that Linux harness inside a temporary VM. The build fails if the generated [C header](stream/stream_abi.h) differs from the committed copy.

`python3 test/upgrade.py CLI HOME [IMAGE...]` checks that a build opens a home an earlier build saved. `HOME` holds the `data.raw` and `mac-address` of a stopped instance with `alpine:3.23`, a volume `fixture` whose `/known` reads `fixture-volume-v1`, an exited container `stopped` that prints `stopped-ran`, and a container `restarts` with `--restart=always`. The test boots a copy twice. Each boot must keep `alpine:3.23` and every named image, the volume's file, the stopped container's files and output, and the restarted container. Keep saved homes under `.build/homes`.

See the [benchmark instructions and measurements](bench/README.md) for the timed workloads. `make bench` runs the whole suite against a new instance and prints a report.

The tests keep each image they pull as an archive in `.build/images` and load it from there on later runs. When Docker Hub refuses a pull, they fetch the same official image from `mirror.gcr.io`. Delete the directory to pull again.

`make bundle` packs `Supalight.app`, with the engine inside, into `.build/supalight-VERSION-arm64.zip`. It unpacks the archive again, checks the signatures of the app and the VM worker, then writes the archive's checksum beside it. Run the smoke test against an unpacked app with `SUPALIGHT_BIN=/absolute/path/Supalight.app/Contents/Resources/engine/supalight ./test/smoke`.
