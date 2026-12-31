# Supalight

Run Docker containers on Apple silicon Macs.

## Desktop app

[Releases](https://github.com/supabitapp/supalight/releases) · [Build from source](./docs/development.md#build)

Move `Supalight.app` to Applications and open it. Requires macOS 15 or later.

## Command line

In a new terminal, this should print `aarch64`.

```sh
docker run --rm alpine uname -m
```

The Linux VM sleeps when idle and wakes on the next Docker request.

## Documentation

- [Install and first run](./docs/usage.md)
- [Ports and Compose](./docs/usage.md#ports-and-compose)
- [Shared folders](./docs/usage.md#shared-folders)
- [Intel images](./docs/usage.md#intel-images)
- [Settings](./docs/usage.md#settings)
- [Troubleshooting](./docs/usage.md#troubleshooting)
- [Development](./docs/development.md)

## Related open-source projects

- **Docker workflows** · [Arca](https://github.com/Vas-Solutus/arca), [Colima](https://github.com/abiosoft/colima), [Dory](https://github.com/Augani/dory), [Harbor](https://github.com/abeldzan/harbor), [Kiri](https://github.com/libracoder/kiri), [Lighter](https://github.com/fieldwork-ai/lighter), [Rancher Desktop](https://github.com/rancher-sandbox/rancher-desktop)
- **Other container and VM tools** · [Apple Container](https://github.com/apple/container), [Finch](https://github.com/runfinch/finch), [Lima](https://github.com/lima-vm/lima), [Orchard](https://github.com/andrew-waters/orchard), [Podman Desktop](https://github.com/podman-desktop/podman-desktop)

[Compare runtimes, interfaces and licenses](./docs/alternatives.md)
