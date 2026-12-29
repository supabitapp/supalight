# Supalight

Run Docker Engine in a small Linux VM on Apple silicon. This first milestone boots a VM, serves a private Docker socket, and keeps images and volumes across restarts. It leaves your Docker context alone.

## Try it

Use an Apple silicon Mac with the Command Line Tools, [Blood](https://github.com/anomalyco/blood) 0.0.26, and the Docker CLI with Buildx. The first build needs a working ARM64 Linux builder to assemble the guest. Once built, Supalight runs independently. Testing so far covers macOS 27.0.

```sh
make
.build/supalight start
docker --host "$(.build/supalight socket)" run --rm alpine:3.23 uname -m
.build/supalight status
.build/supalight stop
```

The container should print `aarch64`. For multiple Docker commands in one shell, start Supalight, unset `DOCKER_CONTEXT`, then run `export DOCKER_HOST=$(.build/supalight socket)`. Use `unset DOCKER_HOST` when finished.

If Rosetta is already installed, try a translated Linux AMD64 image.

```sh
.build/supalight start
docker --host "$(.build/supalight socket)" run --rm --platform linux/amd64 \
  node:22.23.3-bookworm-slim node -p process.arch
```

## What runs where

Blood manages the CLI, instance lock, data disk, sockets, readiness check, and shutdown. The Objective-C adapter starts one VM through Apple's Virtualization framework and forwards bytes between the Mac socket and a virtio socket. The VM boots directly from an ARM64 kernel and a small initramfs.

The read-only Alpine system runs stock `dockerd`, containerd, and the integrated BuildKit builder. The default OCI runtime is crun 1.32. Use `docker run --runtime=runc` to select runc. A second, sparse 24 GiB ext4 disk holds `/var/lib`. New disks use ext4 fast commits. Existing disks keep their format and containerd image store. The guest uses NAT for outbound traffic. The Docker API stays on Unix sockets and vsock.

Mac directory sharing and published ports on Mac localhost are still pending. Docker bind paths and published ports refer to the guest. The VM can keep memory after a container exits. Stopping it releases that memory. Git build contexts and swap limits are unavailable in this guest. Use disposable development data for now.

## Settings

Set these before starting a stopped VM. Use the same home for each command that addresses that instance.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SUPALIGHT_HOME` | `~/.supalight` | Private absolute directory for the disk, sockets, locks, and `machine.log`. Supalight creates it with mode 0700. |
| `SUPALIGHT_CPUS` | `4` | Virtual CPU count |
| `SUPALIGHT_MEMORY_MIB` | `4096` | Guest memory limit in MiB |
| `SUPALIGHT_DISK_SYNC` | `fsync` | Use `full` to flush the drive's internal cache on guest sync requests. |

The default [fsync mode](https://developer.apple.com/documentation/virtualization/vzdiskimagesynchronizationmode/fsync) reduces write latency. A sudden power loss can lose data still in the drive cache. Choose [full synchronization](https://developer.apple.com/documentation/virtualization/vzdiskimagesynchronizationmode/full) for stronger durability.

Keep `.build/guest` beside the signed executable. If startup fails, check `machine.log` under the selected home. Use `.build/supalight stop` for a graceful shutdown before moving the disk or replacing the guest.

## Verify

`make test` runs Blood tests, checks ownership and types, and runs the linter. `make smoke` uses Python 3.9 or later and starts a temporary VM and tests concurrent startup, streaming, exec, a local image build, shutdown, and persistence. Set `SUPALIGHT_TEST_AMD64=1` to include the translated Node workload.

See the [benchmark instructions and measurements](bench/README.md) for the timed workloads.
