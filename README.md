# Supalight

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/app-dark.png">
  <img src="docs/app-light.png" alt="The Supalight window with a list of containers" width="720">
</picture>

Supalight runs Docker containers on a Mac with Apple silicon. It starts one small Linux virtual machine (VM), runs the standard Docker Engine inside it, and shuts the VM down while you are not using it. You keep using the `docker` command.

## Install

You need a Mac with Apple silicon and macOS 15 or later.

1. Download `supalight-VERSION-arm64.zip` from the [releases page](https://github.com/supabitapp/supalight/releases) and unzip it.
2. Move `Supalight.app` to Applications and open it. Choose **Install** to set up system links or **Skip** to use Supalight without administrator access.
3. Wait for the engine to start. Open a new terminal window and run `docker version` to check the client and server.

Supalight includes `supalight`, the Docker CLI, Compose, Buildx and the macOS Keychain helper. It appends `~/.supalight/bin` to your shell path for zsh, bash or fish. Other shells need that path added manually. Supalight links missing plugins in `~/.docker/cli-plugins`.

**System links are optional.** With administrator approval, Supalight adds missing commands in `/usr/local/bin` and points `/var/run/docker.sock` at its engine for apps that use that path. This replaces an existing Docker socket link. Supalight leaves an actual socket or regular file alone. Run `supalight setup` to enable this later or `supalight setup --remove` to undo it.

Starting the engine selects the `supalight` Docker context. Stopping it restores the previous context unless you switched to another one. Closing the window or letting the VM sleep keeps the context selected. An explicit `DOCKER_HOST` or `DOCKER_CONTEXT` takes priority.

## Updates

Release builds check for updates automatically. Choose **Supalight → Check for Updates…** to check now. Turn off **Automatically Check for Updates** in the same menu to check manually.

Choose **Install and Relaunch** to replace the app. Running containers stay up. To load a new engine immediately, run `supalight stop` and `supalight start` when you can interrupt your containers.

## Everyday use

Run a container. This one prints `aarch64`:

```sh
docker run --rm alpine uname -m
```

Publish a port, then open `http://localhost:8080`. `docker rm -f web` removes the container again. `-p 8080:80` also lets other machines on your network connect, and `-p 127.0.0.1:8080:80` keeps the port on your Mac:

```sh
docker run -d --name web -p 8080:80 nginx:alpine
```

Share a folder. A container can mount anything under `/Users`, `/Volumes`, `/private`, `/tmp` and `/var/folders` by its Mac path. When you save a file on the Mac, a program that watches it in a container, such as `node --watch`, sees the change, usually within two seconds:

```sh
docker run --rm -v "$PWD":/work -w /work alpine ls
```

Run Intel images. They need Rosetta, which you install once, and a restart of Supalight afterwards. The last command prints `x86_64`:

```sh
softwareupdate --install-rosetta
supalight stop
supalight start
docker run --rm --platform linux/amd64 alpine uname -m
```

Add `--device=supalight.dev/rosetta=cached` to keep the translated program on disk, so that later runs of the same Intel program start faster. Containers with this option share one cache. Use it only with images you trust.

Use Compose as usual. With this `compose.yaml` in the current folder, `docker compose up -d` starts the service and `docker compose down` removes it:

```yaml
services:
  web:
    image: nginx:alpine
    ports: ["8080:80"]
```

Reach a server that listens on your Mac's `127.0.0.1` from a container at `host.docker.internal`, for example `http://host.docker.internal:3000`.

Use the window. It lists your containers, images and volumes, and groups the containers of a Compose project. Click a container to read its logs, or click its port to open it in the browser. The power button stops and starts the engine. Closing the window quits the app and leaves the engine running.

## Sleep, stop and data

The VM shuts down after 60 seconds without work, and the next `docker` command starts it again. It stays up while a container is running or paused, while any container has a restart policy, while Docker runs a swarm or a plugin, and while a Docker client is connected. Stopped containers, images and volumes stay on disk.

`supalight status` prints `Running`, `Sleeping` or `Stopped or starting`. It does not wake a sleeping VM.

`supalight stop` shuts the VM down until the next `supalight start`. It waits up to 30 seconds for the containers to finish. If it reports a timeout, the shutdown is still going on. Run `supalight stop` again to keep waiting, or `supalight stop --force` to kill the containers that are left. A killed container can lose writes it had not finished.

Supalight keeps everything in `~/.supalight`. The file `data.raw` is the disk with your images, containers and volumes. It takes only the space that is in use, and the space of deleted data returns to the Mac when the VM sleeps or stops. If the engine does not start, read `machine.log` in the same folder.

To remove Supalight, quit the app. If you enabled system links, run `supalight setup --remove` first. Then run these commands in zsh or bash. They delete every Supalight image, container and volume.

```sh
supalight stop
docker context rm -f supalight
for plugin in docker-compose docker-buildx; do
  link="${DOCKER_CONFIG:-$HOME/.docker}/cli-plugins/$plugin"
  if [ "$(readlink "$link")" = "$HOME/.supalight/bin/$plugin" ]; then rm "$link"; fi
done
rm -rf ~/.supalight
```

Move `Supalight.app` to the Trash. Remove the line containing `.supalight/bin` from `~/.zshrc`, your bash login profile or `~/.config/fish/conf.d/supalight.fish`.

## Settings

`supalight start` reads these environment variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `SUPALIGHT_CPUS` | Every core, at most 64 | Processor cores the VM may use. |
| `SUPALIGHT_MEMORY_MIB` | Half the Mac's memory, at most `8192` | The most memory the VM may take, in MiB. |
| `SUPALIGHT_IDLE_SECONDS` | `60` | Seconds without a connected Docker client before the VM may sleep. `0` keeps it running. |
| `SUPALIGHT_HOST_PORTS` | `all` | Ports on your Mac that containers may reach through `host.docker.internal`: `all`, `none`, or a list such as `3000,8080`. |
| `SUPALIGHT_DISK_SYNC` | `fsync` | `full` also empties the drive's own cache each time a container asks for its data to be saved. Slower, and safer if the Mac loses power. |
| `SUPALIGHT_HOME` | `~/.supalight` | Folder for the disk, the sockets and the log. An absolute path of at most 90 bytes. |

A running or sleeping VM keeps the settings it started with, and `supalight start` with other values fails and names the difference. To change a setting, stop first:

```sh
supalight stop
SUPALIGHT_MEMORY_MIB=4096 supalight start
```

Set the variables in your shell profile so that every start asks for the same values. The app starts the engine with the defaults. With another `SUPALIGHT_HOME`, Supalight adds no Docker context. Run `export DOCKER_HOST=$(supalight socket)` in that terminal instead.

## Limits

- Intel images run through Rosetta and do not start without it.
- The VM takes memory from the Mac as it needs it, up to its limit, and gives it back only when it sleeps or stops. A container that runs for days keeps that memory taken.
- Images, containers and volumes share one disk that grows with use, up to 256 GiB. If the Mac runs out of free space, containers get `read-only file system` errors and can lose what they had just written. Free some space, then run `supalight stop` and `supalight start`.
- A container start can hang when many containers start at the same moment. This is rare. The container stays in `Created` and so does every command that waits for it. `supalight stop` followed by `supalight start` clears it. The cause is [a fault in the Go runtime](https://github.com/golang/go/issues/81759) that a part of Docker Engine is built with.
- macOS cannot eject a disk under `/Volumes` after a container has opened files on it. Run `supalight stop` first, or wait until the VM sleeps.
- Every time a container opens a file in a shared folder, the request goes to the Mac. Folders with many small files, such as `node_modules`, are faster in a Docker volume.
- Files in a shared folder belong to your Mac account, whichever user the container runs as, and `chown` changes nothing. While a container has a shared file open for writing, programs that watch the file in containers do not see edits made on the Mac.
- `-p 127.0.0.1:80:80` fails with `Permission denied`, because macOS keeps ports below 1024 on a single address for root. `-p 80:80` works. A published UDP port can drop packets under load and serves at most 512 clients at a time.
- Whoever can use the Docker socket can read and change every file your Mac account can, through shared folders. The socket is open to your account only. Containers can also connect to every TCP server that listens on your Mac's `localhost`, unless you set `SUPALIGHT_HOST_PORTS=none`.
- If the Mac loses power or the VM is killed, a container can lose writes it had not finished. Stop with `supalight stop`, and keep copies of data you cannot make again.

## Build from source

You need the Xcode Command Line Tools, [Blood](https://github.com/anomalyco/blood) 0.0.28, Python 3.9 or later, and the Docker client with Buildx and an engine that builds `linux/arm64` images. A running Supalight is such an engine. The first build compiles the Linux kernel through it. If you use [mise](https://mise.jdx.dev/), run `mise install` to install the pinned tool versions.

```sh
make
make test
make smoke
make app
```

`make` builds the engine into `.build`. `make test` runs the unit tests and the linter. `make smoke` starts a temporary VM and tests it from the outside. `make app` builds `.build/Supalight.app`. [docs/development.md](docs/development.md) explains how the parts fit together.

## License

Supalight uses the [MIT License with Commons Clause v1.0](LICENSE). The software bundled with the app keeps its own licenses. The release includes the notices in `Contents/Resources/Licenses` and a separate source archive.
