# Supalight

Run Docker containers on Apple silicon Macs.

## Desktop app

[Releases](https://github.com/supabitapp/supalight/releases) · [Build from source](./docs/development.md#build)

Move `Supalight.app` to Applications and open it. Requires macOS 15 or later.

Open a container to inspect its configuration, follow logs, run a shell, edit files or watch resource usage. Press **⌘F** to search the current list or logs.

[Build from source](./docs/development.md#build) to try the [project dashboard, image and volume browsers, network controls and disk cleanup](./docs/usage.md#projects-and-resources).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/stats-dark.png">
  <img src="docs/stats-light.png" alt="The Stats tab shows one minute of CPU, memory, network and disk activity for an API container" width="860">
</picture>

## Command line

In a new terminal, this should print `aarch64`.

```sh
docker run --rm alpine uname -m
```

The Linux VM sleeps when idle and wakes on the next Docker request.

## Documentation

- [Install and first run](./docs/usage.md)
- [Working with containers](./docs/usage.md#working-with-containers)
- [Ports and Compose](./docs/usage.md#ports-and-compose)
- [Shared folders](./docs/usage.md#shared-folders)
- [Intel images](./docs/usage.md#intel-images)
- [Settings](./docs/usage.md#settings)
- [Troubleshooting](./docs/usage.md#troubleshooting)
- [Development](./docs/development.md)
- [Benchmark Docker engines](./docs/development.md#benchmark-docker-engines)
- [Open-source alternatives](./docs/alternatives.md)
