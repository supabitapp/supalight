# Development

This page is for people who change Supalight. It describes the code in this repository: the command line in the top-level `.blood` files, the VM worker in `host/`, the guest in `guest/` and the app in `app/`. See the [user guide](./usage.md) for installation and everyday use.

## Parts

Supalight is three programs on the Mac and one Linux system.

| Part | Code | Job |
| --- | --- | --- |
| `supalight` | `*.blood` | The command line. It owns the instance folder, its locks and the data disk. `start` runs a copy of itself as a supervisor that holds `docker.sock` and runs the worker. |
| `supalight-vm` | `host/` | The worker. It boots the VM with [our own hypervisor](./hypervisor.md) in `vmm/` and is the only program with the hypervisor entitlement. `worker.blood` builds the VM configuration and `life.blood` decides when the VM listens, sleeps and stops. The Objective-C files hold Apple's objects, the sockets and the event loop. |
| Guest | `guest/` | The Linux system: our kernel build, a kernel module (`refresh.c`), an Alpine image with Alpine's own `dockerd`, shell scripts for boot and shutdown, and one Blood program installed as `/sbin/network`. |
| `Supalight.app` | `app/`, `mac/` | The window. `app/` is a Blood static library that holds the app's state and logic and talks to `docker.sock` like any other Docker client. `mac/` draws it with SwiftUI and AppKit. The app carries the engine in `Contents/Resources/engine`. |

## How the app is split

`app/core.blood` exports the C functions that `mac/Core.swift` calls. All calls happen on the main thread.

- Swift sends each action as one JSON `Msg` (`app/state.blood`, `mac/Command.swift`).
- Blood answers with snapshots: the screen, the log lines, the folder listing and the open file. `app/screen.blood` defines them, and `scripts/screen-types` generates the matching Swift types during the build.
- Blood waits for sockets, shells and timers on one kqueue. Swift watches its descriptor and calls `sl_core_turn` when it has work.
- After a trap in Blood, the state cannot be trusted. The app shows the reason and closes. Containers keep running.

Blood runs each container shell in a pseudo-terminal and passes its output on unchanged. `mac/Terminal/` interprets and draws it with [libghostty-vt](https://lib.ghostty.org/vt/), which [scripts/ghostty](../scripts/ghostty) downloads and checks.

`test/` holds the suites that run against a real VM. The worker looks for the guest in a folder named `guest` next to itself, so `supalight`, `supalight-vm` and `guest` move together.

The instance folder, `~/.supalight` by default, holds `data.raw` (the ext4 disk mounted at `/var/lib` in the guest), `docker.sock`, `stop.sock`, lock files, `settings` (the values the running VM started with), `mac-address` and `machine.log` (the output of the supervisor, the worker and the guest console).

## How a request travels

1. A Docker client connects to `docker.sock`. The supervisor created that socket and handed it to the worker.
2. The worker accepts the connection and hands its descriptor to the hypervisor, which opens a virtio socket to port 2375 in the guest and copies between the two itself (`host/machine.m`, `vmm/streams.blood`).
3. In the guest, `/sbin/network relay` accepts it and connects to `dockerd` on `/run/docker.sock` (`guest/relay.blood`, `guest/proxy.blood`).
4. When one side stops reading, only that direction ends, so `dockerd` can refuse an upload and the client still gets its answer. When the client disappears, both ends close, even while `dockerd` reads nothing.

The worker counts connected clients. After `SUPALIGHT_IDLE_SECONDS` without one, it asks the guest on port 2377 whether Docker is idle (`guest/idle`). If so, it opens port 2376. The guest then stops `dockerd`, returns free disk blocks to the Mac, unmounts the disk and powers off (`guest/supervisor.blood`, `guest/shutdown`). The worker exits with status 2. The supervisor then waits on `docker.sock` and runs the worker again when a client connects, so the client that woke the VM gets its answer after the boot.

The worker holds `ready.lock` while Docker answers, and the supervisor holds `sleep.lock` while the VM sleeps. `supalight status` reads those locks, so it does not wake the VM or keep it awake. If the engine is already up, `supalight start` asks Docker itself, because the lock of a worker that just crashed stays held for a few milliseconds. `supalight stop` connects to `stop.sock`.

## Published ports

`dockerd` starts with `--userland-proxy-path=/sbin/network`, so it runs our program for every published port (`guest/publish.blood`). That program asks the worker over port 2378 to bind the address and port on the Mac (`host/ports.m`). If the Mac refuses, the container start fails with the Mac's error.

The worker hands each client's socket to the hypervisor, like a Docker client's. The hypervisor connects it to that program, which connects to the container (`guest/proxy.blood`) and waits up to 200 ms for it to listen. The container sees the gateway of its network as the client's address. When the published port goes away, its connections are closed.

UDP ports use `host/datagram.m` and `guest/datagram.blood`.

`host.docker.internal` resolves to 192.0.2.254 in the guest. That address and the DNS server's are on a dummy interface, which Docker ignores when it picks the address of a swarm. The same program, started without arguments, listens there and forwards each connection to the worker, which connects to the Mac's loopback if `SUPALIGHT_HOST_PORTS` allows the port.

## Memory

An idle VM holds about 770 MiB. Memory that a container frees goes back to the Mac within about 20 seconds ([how](./hypervisor.md#memory)). Files that Linux keeps in its cache stay until they are deleted or the VM sleeps.

Measure with `mise run benchmark supalight --suites memory` before you change anything here.

## File changes in shared folders

The worker shares `/Users`, `/Volumes` and `/private` with the guest over virtiofs (`guest/share.h`, `host/worker.blood`). `guest/boot` mounts them at the same paths and binds `/tmp` and `/var/folders` from `/private`.

Linux keeps the contents of a shared file in memory after it is closed, while the Mac can change or replace the file at any time. [virtiofs-mac.patch](../guest/virtiofs-mac.patch) is the kernel's half of the answer, and the file server in `vmm/` turns it on with one flag when the folder is mounted:

- At each open, Linux asks the server by name. The reply says whether the name still leads to the same file and brings its attributes. If an editor has replaced the file, Linux looks the path up again. This works even when no process watches the directory.
- Linux keeps the cached contents only if the change time (`ctime`) is the same. Tools can set the modification time, so the patch does not rely on it. HFS+ and exFAT round the change time, so Linux reads files on those volumes again at each open.
- The question at an open also says that Linux is opening the file, and closing it sends a message that needs no reply. In between, the server keeps the file open, so a program can go on with a file that someone deletes or replaces on the Mac.
- Creating a file takes one request instead of two, and Linux knows the size and times of its own writes without asking.
- A file of the Mac's user belongs to whoever asks, until a container changes its owner.
- Linux refuses its own access control lists, which macOS would store without applying them, so that tools such as GNU `sed -i` use `chmod`.

The server covers what else differs between macOS and Linux. It lets Linux trust a name for 0.1 seconds, because a renamed folder makes every path through it stale. It reads a folder once when a program opens it, so a program that lists it in small pieces sees each file once. macOS cannot create a file that its owner may not read, so the server creates it readable and then sets the mode.

macOS does not move the change time while a program writes through a memory map. The contents become current when that program calls `msync` or unmaps the file.

For applications that watch files, three components deliver change notifications:

1. The `refresh.c` module lists the paths that containers watch. `guest/share.blood` sends that list to the worker once a second over port 2381.
2. The worker follows those directories with the Mac's file event service, and also compares each watched path with its last known state once a second (`host/share.m`). It sends the paths that changed back to the guest.
3. `guest/share.blood` writes them to `/dev/refresh`. The module drops the cached pages of each path and raises the inotify events that a watcher expects.

A watch reaches the worker up to a second after it starts. When the worker first sees a file that changed since the previous list, it reports that file, and the module ignores the report if Linux already had the new state.

The module records the state that a container's own write produced, so that write is not announced a second time.

macOS gives a new drive the device number of one that left, and its file server then confuses the files of the two for as long as Linux remembers the old ones. When any volume is unmounted, the worker tells the module to drop every cached entry of the shared folders that no process uses. Entries still in use go when the last process lets go of them, so the module must not hold files itself.

## The kernel

`guest/Dockerfile` compiles Linux from the kernel.org archive with `guest/kernel.config`. The archive, the Alpine base image and the crun binary are pinned by checksum. The kernel release ends in `-supalight`, and `make smoke` checks that.

The worker boots it with `rcu_nocbs=all` (`host/worker.blood`). Removing a container's network link waits for the kernel's deferred cleanup. With this option a thread runs that cleanup at once instead of at the next timer tick, which cuts the wait from about 2.4 ms to 0.5 ms.

[sme-stop.patch](../guest/sme-stop.patch) keeps the CPU's matrix instructions (SME) cheap to have. Without it, Linux stops the matrix unit at every system call, even if it is off, and Apple's M4 and later slow down for a moment each time.

To change the configuration, edit `guest/kernel.config` and run `make`. The build stops if the configuration that Kconfig resolves drops a line of the file. To move to another kernel version, change the archive address and checksum in `guest/Dockerfile`. Alpine updates do not change the kernel. Run `make smoke` after either change.

The Dockerfile rewrites three error messages in the crun binary. The Docker CLI searches the message for exact words to choose exit code 126 or 127, and crun's wording does not match.

`guest/containerd.toml` makes containerd flush each image layer to the data disk before it records the layer as unpacked. Without it, a crash after a pull leaves an image with empty files that another pull does not repair.

The system image is a read-only EROFS filesystem, compressed with LZ4 in 16 KiB clusters. The block and EROFS drivers are built in, so the kernel mounts it without an initrd. The `cache_strategy=readahead` mount option keeps less compressed data in guest memory than the default. `refresh.c` is built against the same tree in the same Dockerfile stage.

## Build

On an Apple silicon Mac, install Xcode 26 or later and [mise](https://mise.jdx.dev/). Run these commands from the repository root to install the [pinned tools](../mise.toml) and the [Git hooks](../hk.pkl).

```sh
mise trust
mise install
mise run hooks:install
```

Use `mise exec -- make test` if your shell does not activate mise. Building the guest also needs the Docker CLI with Buildx and an engine that supports `linux/arm64` builds.

Run `make app` in the repository root to build `.build/Supalight.app`. The first build compiles the Linux kernel. Follow the [installation steps](./usage.md) to use the app.

`make` builds everything the engine needs into `.build`:

- `supalight` and `supalight-vm`. The worker is signed ad hoc with `host/entitlements.plist`.
- `guest/Image` and `guest/system.erofs`, exported from the `guest/Dockerfile` build.
- `graphics/`, the programs that use the Mac's GPU for containers, from `graphics/build`. Without this folder next to the worker, the VM has no GPU.
- `linux/network`, the guest program. Blood compiles it on the Mac for `aarch64-linux-musl`, with the C library exported from the Alpine image and the linker from a pinned Zig release that `make` downloads into `.build/toolchain`.

`rm -rf .build` gives a clean build. It also deletes the image archives the tests keep in `.build/images`.

## Test

Before each commit, hk runs the lint checks that match the staged files. Before a push, it runs `make test`. Changes to the kernel configuration, modules, headers, Kbuild or Dockerfile also trigger `make guest`.

[CI](../.github/workflows/ci.yml) runs on pull requests and pushes to `main`. Depot runs `make test` on macOS and builds the guest on ARM Linux with Clang and LLD. Both jobs reject lockfile changes. The VM checks run on the release Mac.

| Command | What it does |
| --- | --- |
| `make lint` | Checks Blood lint and dead code, compiles Mac native sources with warnings as errors, and runs ShellCheck, Ruff and Arbitre. |
| `make test` | Runs lint, type checks and Blood tests. Builds the CLI, worker and app binary, checks that Swift reads every kind of snapshot, and tests the terminal view. Does not start a VM. |
| `make guest` | Builds the Linux program, kernel, modules and system image. Module warnings fail the build. |
| `make release-check` | Runs `make test`, `make app-check`, `make contract` and the smoke suite against the bundled engine without release credentials. |
| `make contract` | Checks that Supalight behaves like Docker on Linux for shared files, file watchers, the Docker API, crash recovery, Intel images and common developer workflows. Reports all failures and exits nonzero if any case fails. |
| `make smoke` | Runs `test/smoke` against a temporary VM with its own folder under `/tmp`. Needs Python 3.9 or later. |
| `make app-check` | Checks shell setup, system links and Docker context switching in temporary directories, then drives the app against a temporary VM, first through its window and then through its core. Exercises typing in a container shell, editing a file in a container, Compose logs, image inspection, container creation, a loopback HTTP request, network changes, cleanup, volume browsing and saved settings across engine restarts. |
| `make app-preview` | Renders every screen in both themes to `.build/previews` without a VM. The sidebar and the selected tab stay blank, because their glass is drawn by the window server. |

`test/smoke` starts the VM, runs a few checks inline and then one Python file per area: `streams.py`, `network.py`, `datagrams.py`, `crowd.py`, `published.py`, `gpu.py`, `binds.py`, `engine.py`, `settings.py`, `share.py` and `idle.py`. `SUPALIGHT_BIN` points the suite at another build:

```sh
SUPALIGHT_BIN=$PWD/.build/Supalight.app/Contents/Resources/engine/supalight ./test/smoke
```

The tests keep each image they pull as an archive in `.build/images` and load it from there on later runs. When Docker Hub refuses a pull, `test/pull` takes the same image from `mirror.gcr.io`.

`make contract` runs [test/contract.py](../test/contract.py) in a fresh VM per test. Its tests state what Docker, Linux or the [user guide](usage.md) promises, so a failure is a difference that users can see. Choose a group with `make contract SUITE=Files` or one test with `make contract SUITE=Testcontainers.test_guest_socket`. `Crash` kills the VM process to imitate a power failure.

The suite needs Python 3.9 or later. The Testcontainers test also needs Node.js 22.19.0 or later and npm, and checks automatic cleanup with the [guest socket override](usage.md#testcontainers). The first run downloads the Docker tools, images and Node client into `.build`.

Each VM publishes ports from 40000 upwards, so run `make smoke` while no other Supalight VM is running.

To check that a test is fair, run it against another engine. Set `CONTRACT_HOST` to the socket and `CONTRACT_FOLDER` to a folder that engine shares. This skips `Crash`. Use an engine without containers you need, because the swarm test makes the engine leave its swarm.

```sh
CONTRACT_HOST=unix://$HOME/other/docker.sock CONTRACT_FOLDER=$HOME python3 test/contract.py Files
```

## Benchmark Docker engines

### Disposable engines

Build Supalight with `make` first. The benchmark task uses [mise install-into](https://mise.jdx.dev/cli/install-into.html) to download a pinned Docker CLI and the tools listed in `benchmark.local.json`. It keeps them in `.build/benchmarks/tools` and leaves your shell and system tools alone.

```sh
mise run benchmark --prepare
mise run benchmark
mise run benchmark supalight --cpus 8 --memory 8 --runs 5
mise run benchmark supalight --suites memory boot
```

`--prepare` only downloads tools. A normal run downloads missing tools, then benchmarks each selected engine in order. With no names, it runs Supalight and all local profiles. Each managed VM defaults to 8 CPUs and 8 GiB. Use `--cpus` and `--memory` to match the engines you compare.

`--suites` chooses what to measure. The default is `speed`, the table at the end of this page.

- `memory` adds up the Mac memory of every process the engine owns, while a container holds 3 GiB, after it exits, after another container writes and reads a 2 GiB file, and after that file is gone. `footprint` is the number Activity Monitor shows. `resident` also counts file pages that macOS can drop. The last line of the log checks the method: close to 100% of the 3 GiB must show up in the footprint.
- `boot` starts the engine five more times with an existing disk and logs the time until Docker answers.

The memory suite finds processes by the files they have open. For an attached engine, list path fragments in `processes`. You can run the memory suite for several engines at once. Run the speed suite for one engine at a time on a quiet Mac.

The task creates a private home and Docker configuration for each target. VM data lives in a temporary directory under `/tmp` to keep Unix socket paths short. The task stops each managed engine and removes its temporary files. It keeps downloads, logs and JSON reports under `.build/benchmarks/`.

The repository ignores `benchmark.local.json`. Copy it to the root of another checkout to reuse your profiles. Without it, the task runs only Supalight. Profiles can execute programs, so review them before use.

For an engine you already run, use a socket path in a profile like this:

```json
{
  "existing": {"attach": "~/.supalight/docker.sock", "processes": ["/.supalight/"]}
}
```

An attached engine keeps its settings, data and image cache. The task runs the benchmark containers on it and leaves it running. Select `existing` alone if you want to measure that engine only.

For a disposable engine, `tools` maps each pinned mise package to its executable directory inside the download. Use `daemon` for a foreground process or provide both `start` and `stop`. Each command is an array of arguments. An optional `configure` command runs first. Set `env` and `socket` to direct the engine to its private state. The `LOCAL` profile in [scripts/benchmark_engines.py](../scripts/benchmark_engines.py) is a complete example.

The runner substitutes `{root}` (checkout), `{home}` (temporary home), `{vm}` (temporary VM directory), `{cpus}`, `{gib}` and `{mib}`. The default socket is `{vm}/docker.sock`. Choose commands that respect those directories and skip system setup. Profiles run as your Mac user.

### Running engines and saved reports

To run the workload directly, start the local engines you want to measure. Use Python 3.9 or later and the same Docker CLI for every run. List the context names, then pass one or more to the benchmark.

```sh
docker context ls
python3 scripts/benchmark.py supalight --runs 7 --output .build/before.json
```

With no arguments the script uses the current Docker connection. It also accepts a Unix socket or a label followed by `=` and a target. To compare a running development build with another local engine, replace `other` with its context name.

```sh
python3 scripts/benchmark.py "dev=$(supalight socket)" other --runs 7 --output .build/after.json
python3 scripts/benchmark.py --compare .build/before.json .build/after.json
```

The script leaves your Docker context unchanged. It pulls a pinned ARM64 Python image if needed, runs one warmup and five measured rounds per engine by default, then removes its containers, anonymous volume and temporary folder. The image stays cached. Use `--warmups` and `--runs` to change the counts. Engines need access to your home directory and must forward published ports to this Mac.

The report shows the median and range across rounds. JSON files include each sample, the engine and kernel versions, CPU count, memory limit and number of other running containers. The default destination is `.build/benchmarks/`. Save baselines outside `.build` before cleaning the build directory.

| Metric | What one round measures |
| --- | --- |
| `run_ms`, `exec_ms` | Wall time for the Docker CLI to run `true` in a new container with `--rm` or in a running one. Image pulls and VM startup are excluded. |
| `http_ms`, `http_mib_s` | Mean time for ten small HTTP requests and throughput for four 8 MiB responses through a published loopback port. Each request opens a new connection. |
| `sha256_ms` | Time to hash 256 MiB on one thread inside the container. |
| `volume_*_ms`, `bind_*_ms` | Time to write 256 files of 4 KiB each, then read them back from a Docker volume or a Mac folder. Reads can hit caches. Writes exclude `fsync`. |
| `container_mib` | [Docker stats](https://docs.docker.com/reference/cli/docker/container/stats/) memory usage for the HTTP server after the round. |
| `guest_used_mib` | Linux `MemTotal` minus `MemAvailable` from `/proc/meminfo`. This estimate includes other activity in the guest. |

Neither memory metric measures the VM’s physical footprint on macOS. Match CPU and memory settings, stop unrelated workloads and repeat in reverse order before drawing conclusions. Higher HTTP throughput is better. Lower times are better.

The script checks response bodies, the hash and file contents. A failed target or missing memory measurement makes the command exit nonzero. It still saves available results and tries the remaining targets.

## Package

`make app` builds `.build/Supalight.app` with the engine and command-line tools inside and signs it ad hoc. [scripts/docker-tools](../scripts/docker-tools) downloads the Apple silicon binaries and license files at build time and checks their SHA-256 hashes. `make disk` builds `.build/supalight-VERSION-arm64.dmg` with [scripts/disk-image](../scripts/disk-image). The version comes from `package.blood`.

`app/disk/layout` is the `.DS_Store` file that places the icons and background in the disk image window. It refers to the background by volume name, so keep **Install Supalight** as the name.

Bundled software keeps its own licenses. See `Contents/Resources/Licenses` in the app and the separate source archive in each release.

### System links

[mac/Install.m](../mac/Install.m) offers system setup once when the app runs from Applications. It runs [app/authorize.applescript](../app/authorize.applescript) inside the app so that the administrator prompt names Supalight. `supalight setup` runs the same script with `osascript`. [app/system-links](../app/system-links) links missing commands, saves a displaced socket link in `/var/run` and installs `/Library/LaunchDaemons/app.supabit.supalight.socket.plist`. At boot, the job runs `/bin/ln` once to recreate the socket link if the path is free. Removing system links restores the saved link if it still exists and Supalight still owns the path.

### Sign a release

Use the [Release workflow](../.github/workflows/release.yml) on `main`. GitHub Actions signs and notarizes the app, signs the update feed and publishes releases. Your Mac needs GitHub CLI access to the repository. It needs no signing credentials.

- To verify a build without publishing, run `make release` from a clean checkout of the latest `main`, or choose **Run workflow** in GitHub Actions and leave **Publish** unchecked. Download the `release` artifact from the completed run within seven days.
- To publish, push a higher version in [package.blood](../package.blood) to `main`. Run `mise exec -- make publish` from that clean commit on an Apple silicon Mac with Xcode and a running engine. Keep the checkout under `/Users` so the smoke suite can check bind mounts.

The [dispatch script](../scripts/dispatch) runs `make release-check` before publication because the hosted macOS runners lack nested virtualization. It records `supalight/vm` on the tested commit and starts the workflow. The workflow checks that status and the version before building. If `main` advances before publication, run `make publish` again from the new commit.

The ARM Linux job builds the guest and [collects sources](../scripts/sources.py). The macOS job builds and tests the app, then [signs it](../scripts/sign) with a temporary keychain, builds the disk image and notarizes both. The [release script](../scripts/release) checks the unpacked ZIP and the disk image with Gatekeeper. The [publish job](../scripts/publish) verifies the seven files against the commit manifest, refuses an existing tag and marks the new GitHub release as Latest.

The GitHub `release` environment accepts only the `main` branch. Its `OP_SERVICE_ACCOUNT_TOKEN` grants read access to the **Supalight Releases** vault. When rotating credentials, update **Supalight Apple Signing** in that vault. The [fnox profiles](../.github/fnox.toml) refer to the vault and items by ID.

### In-app updates

The release workflow bundles [Sparkle](https://sparkle-project.org/). The [updates profile](../.github/fnox.toml) reads the private key from the **Supalight Update Signing** item in 1Password. [scripts/appcast](../scripts/appcast) signs the final ZIP and feed, then verifies both signatures and the download URL.

The app reads `appcast.xml` from the latest GitHub release and verifies it with the public key in [app/Info.plist](../app/Info.plist). Each feed links to the ZIP under its matching version tag. Sparkle verifies the ZIP before extraction and offers to relaunch the app. Keep the same signing key across releases so installed copies can verify new updates.
