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

## License

[MIT with Commons Clause v1.0](./LICENSE)
