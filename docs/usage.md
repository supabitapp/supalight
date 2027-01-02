# Using Supalight

On an Apple silicon Mac with macOS 26 or later, [build the app](./development.md#build) or download an arm64 build from [Releases](https://github.com/supabitapp/supalight/releases).

1. Drag Supalight to Applications and open it there. If you open it from the disk image or Downloads, it offers to move itself.
2. Choose **Skip** to run without administrator access or **Install** to add [system links](#system-links).
3. Once the engine starts, run `docker version` in a new terminal. Look for both Client and Server.

Click a container to read its logs or a port to open it in your browser. Closing the window leaves containers running and keeps Supalight in the menu bar.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="app-dark.png">
  <img src="app-light.png" alt="Containers grouped by Compose project with their status and published ports" width="720">
</picture>

## Working with containers

Press **⌘1**, **⌘2** or **⌘3** to switch between Containers, Images and Volumes. Press **⌘F** to search the current list. A container search can match a name, Compose project, image, port or ID prefix. Right-click a row to see its actions.

Open a container to switch between five tabs.

- **Info** shows health, IDs, the startup command, ports, mounts, networks and environment variables. Values are hidden until you reveal them. Click a published port to open it.
- **Logs** shows the last 1,000 lines. Press **⌘F** to find text and **⌘G** to move between matches. Select lines to copy them, which pauses following, or use the toolbar to show only matches, toggle timestamps and wrapping, pause or resume following, and copy logs.
- **Terminal** opens Bash or falls back to sh. Your shell stays open when you switch tabs or containers. Hold **⌘** and click a link to open it. Type `exit` to end the session.
- **Files** lets you browse folders, upload files and download files or folders. Double-click an item to open it. Folder downloads are tar archives. Open a text file up to 1 MB and press **⌘S** to save. If the file changed on disk, Supalight asks before overwriting it. Changes to a bind mount also change the file on your Mac.
- **Stats** charts the last minute of CPU, memory, network and disk activity. Each fully used CPU counts as 100%. Rates appear after two readings.

The Files tab also works with stopped containers and images without a shell. In either case, start a container with a shell to save through a symbolic link. If you quit with unsaved edits, Supalight asks whether to review or discard them.

## Projects and resources

- **Containers** → click a Compose project name. Start or stop its services, open a container, or choose **Combined logs** to follow messages from multiple services in time order. Each line identifies its source.
- **Images** → double-click an image to see its configuration and layers. **History** shows the build steps. **Run** creates a container using the image’s default command. Leave the name blank for an automatic name. To publish a TCP port on this Mac only, choose a Mac port from 1024 to 65535 and enter the port the server listens on inside the container.
- **Volumes** → open a volume, then choose **Browse files**. You can preview text files up to 1 MB and download individual files, even if no container uses the volume. Supalight mounts the volume read-only in a temporary container without network access.
- **Networks** (**⌘4**) → expand a network to see connected containers and their addresses. Create a bridge by name or remove an unused network. Supalight keeps built-in networks and networks that stopped containers need to start again.
- **Disk usage** (**⌘5**) → compare image layers, containers, volumes and build cache. Confirm each cleanup separately. Removing dangling images leaves tagged images in place. Clearing unused build cache can slow the next build. Neither action removes volumes.

While Supalight is open, its menu bar icon shows the running container count. Use its menu to open Supalight or start and stop the engine. Stopping the engine interrupts running containers.

## Docker CLI and context

Supalight includes the Docker CLI, Compose, Buildx and the macOS Keychain helper. It appends `~/.supalight/bin` to `PATH` for zsh, bash and fish. For another shell or a read-only profile, it asks once that you add the folder yourself. Missing plugin links go in `~/.docker/cli-plugins` by default.

Starting the engine selects the `supalight` Docker context. Stopping restores your previous context unless you switched away. Sleep keeps the context selected. If Docker connects elsewhere, check `docker context ls` and any `DOCKER_HOST` or `DOCKER_CONTEXT` overrides.

## System links

Run `supalight setup` to add missing commands in `/usr/local/bin` and point `/var/run/docker.sock` at Supalight. This changes which engine other apps use and requires administrator approval.

Supalight saves any previous socket link and leaves actual sockets and regular files alone. Run `supalight setup --remove` to undo setup.

Only your account can access the socket. Anyone with socket access can read and change shared files with your Mac account's permissions.

## Testcontainers

For a Node.js project that uses Testcontainers, start Supalight and run the tests with both socket paths set for that command.

```sh
DOCKER_HOST="$(supalight socket)" \
TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock \
npm test
```

`DOCKER_HOST` connects the test process on your Mac to Supalight. The override tells Ryuk, the cleanup container, to mount the Docker socket inside the Linux VM. Without it, Ryuk can fail to start with a read-only filesystem error because the VM hides Supalight’s private directory.

## Ports and Compose

Start a web server on [localhost:8080](http://localhost:8080).

```sh
docker run -d --name web -p 127.0.0.1:8080:80 nginx:alpine
```

Run `docker rm -f web` to remove it. Use `-p 8080:80` to allow access from other machines on your network.

If you omit the host port with `-p 127.0.0.1::80`, Docker picks a port inside the VM. If a Mac app already uses that port, the container can fail to start. Specify a free host port as in the example above.

For Compose, save this as `compose.yaml`. Run `docker compose up -d` to start it and `docker compose down` to remove it.

```yaml
services:
  web:
    image: nginx:alpine
    ports: ["127.0.0.1:8080:80"]
```

Containers can reach all TCP ports on your Mac's loopback interface by default. Use `http://host.docker.internal:3000` for a server on `127.0.0.1:3000`. Restrict access with [`SUPALIGHT_HOST_PORTS`](#settings).

## Shared folders

Mount folders under `/Users`, `/Volumes`, `/private`, `/tmp` and `/var/folders` by their Mac paths. A container sees a change you make on the Mac the next time it opens the file. If a Mac program changes a file through a memory map, as some databases do, the container sees the change after that program flushes or closes the map.

If you disconnect a drive while a container uses it, reconnect the drive and restart that container. Until then, other containers may fail to open files on that drive, or on a drive that takes its place, with `Not a directory` or `Bad file descriptor`.

```sh
docker run --rm -v "$PWD":/work -w /work alpine ls
```

File watchers usually see edits within two seconds, except while a container holds the file open for writing. Your Mac account owns shared files. Running `chown` has no effect.

Each file open requires a request to macOS. Use a Docker volume for directories with many small files such as `node_modules`.

## GPU

Containers can use the Mac's GPU through Vulkan. Ask for it with `--gpus all`, or with `--device /dev/dri`:

```sh
docker run --rm --gpus all debian:trixie sh -c 'apt-get update -qq && apt-get install -y -qq mesa-vulkan-drivers vulkan-tools && vulkaninfo --summary'
```

In a Compose file:

```yaml
services:
  model:
    deploy:
      resources:
        reservations:
          devices:
            - capabilities: [gpu]
```

The image needs Mesa's Vulkan driver: `mesa-vulkan-drivers` on Debian 13, Ubuntu 22.04 and later, `mesa-vulkan-virtio` on Alpine 3.24 and later. Mesa in Debian 12 is too old. Programs with a Vulkan backend work, such as llama.cpp. Programs that need CUDA do not, and PyTorch has no Vulkan backend on Linux.

## Intel images

Images for Intel and AMD CPUs run without any setup. This prints `x86_64`.

```sh
docker run --rm --platform linux/amd64 alpine uname -m
```

They are slower than images for ARM, so Docker picks the ARM version when there is one.

## Sleep and shutdown

After 60 seconds without a Docker client, the VM sleeps unless a container is running, paused or has a restart policy. An active swarm or enabled plugin also keeps it awake.

| Command | Effect |
| --- | --- |
| `supalight status` | Shows the engine state without waking the VM. |
| `supalight stop` | Shuts down the VM and disables automatic wake. |
| `supalight start` | Starts the engine and restores automatic wake. |

If shutdown times out after 30 seconds, repeat `supalight stop` to keep waiting. Forcing shutdown with `supalight stop --force` can lose unfinished writes.

The VM returns memory and unused disk space to macOS on sleep or shutdown. Images, containers and volumes share `~/.supalight/data.raw`, which grows up to 256 GiB. Back up important data.

## Settings

Press **⌘,** to save CPU, memory and disk sync preferences for both the app and the CLI. The data disk section shows space in use and the maximum size. It does not resize the disk. Run `supalight settings` to see which values will apply, or `supalight settings reset` to clear saved preferences. Environment variables take precedence.

Running and sleeping instances keep their startup values. Stop and start the engine to apply a change. For example, to set a 4 GiB memory limit for one start, run

```sh
supalight stop
SUPALIGHT_MEMORY_MIB=4096 supalight start
```

Set variables in your shell profile for future command-line starts. Apps launched from Finder do not read your shell profile.

| Variable | Default | Effect |
| --- | --- | --- |
| `SUPALIGHT_CPUS` | All cores, up to 64 | CPU cores available to the VM. |
| `SUPALIGHT_MEMORY_MIB` | Half the Mac's memory, up to 8192 MiB | VM memory limit in MiB. |
| `SUPALIGHT_IDLE_SECONDS` | `60` | Seconds before the idle check. Use `0` to disable sleep. |
| `SUPALIGHT_HOST_PORTS` | `all` | TCP ports reachable through `host.docker.internal`. Use `all`, `none` or a list like `3000,8080`. |
| `SUPALIGHT_DISK_SYNC` | `fsync` | `full` also flushes the drive cache. Slower, but safer on power loss. |
| `SUPALIGHT_HOME` | `~/.supalight` | Directory for the disk, sockets and log. Absolute path, up to 90 bytes. |

A custom `SUPALIGHT_HOME` skips Docker context setup. Run `export DOCKER_HOST="$(supalight socket)"` in the same terminal.

## Troubleshooting

- If the engine fails to start, check `~/.supalight/machine.log`.
- If a container stays in `Created` after many start at once, restart the engine. See the [Go runtime issue](https://github.com/golang/go/issues/81759).
- If a full Mac disk causes `read-only file system` errors, free space and restart the engine. Recent writes may be lost.
- If macOS cannot eject a shared disk, stop the engine or wait for sleep.
- If `-p 127.0.0.1:80:80` reports `Permission denied`, use a host port above 1023. Publishing with `-p 80:80` also allows network access.
- Each published UDP port supports up to 512 clients and can drop packets under load.

## Updates

Release builds check automatically. Use the Supalight menu to turn off automatic checks or choose **Check for Updates…**.

**Install and Relaunch** leaves containers running. Restart the engine to load the new version.

## Uninstall

Quit the app. If you enabled system links, run `supalight setup --remove`. Wait for `supalight stop` to finish successfully.

**These commands delete all containers, images and volumes in the default Supalight folder.** Back up your data first, then run them in zsh or bash.

```sh
docker context rm -f supalight
for plugin in docker-compose docker-buildx; do
  link="${DOCKER_CONFIG:-$HOME/.docker}/cli-plugins/$plugin"
  if [ "$(readlink "$link")" = "$HOME/.supalight/bin/$plugin" ]; then rm "$link"; fi
done
rm -rf ~/.supalight
```

Trash `Supalight.app` and remove the line containing `.supalight/bin` from `~/.zshrc`, your bash login profile or `~/.config/fish/conf.d/supalight.fish`.
