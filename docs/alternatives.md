# Open-source container tools for macOS

[Supalight](../README.md) runs Docker Engine in one Linux VM and includes the Docker CLI, Compose and Buildx. If you already use Docker, check which engine handles your commands. Some tools run Docker Engine directly. Others implement its API and may support a different set of features.

## Docker workflows

| Project | How it runs containers on a Mac | License |
| --- | --- | --- |
| [Arca](https://github.com/Vas-Solutus/arca) | Runs each container in a separate VM. Buildx requires the `docker-container` driver. | AGPL-3.0 |
| [Colima](https://github.com/abiosoft/colima) | Starts a Lima VM from the command line. Docker is the default runtime, and you supply the Docker CLI. | MIT |
| [Dory](https://github.com/Augani/dory) | Bundles Docker Engine, Compose and Buildx in a native app that can import existing containers, images and volumes. | GPL-3.0 |
| [Harbor](https://github.com/abeldzan/harbor) | Runs Docker Engine in a Linux VM and manages containers and Kubernetes from a native Mac app. | Apache-2.0 |
| [Kiri](https://github.com/libracoder/kiri) | Implements the Docker Engine API in Rust. You can run it headless or use its desktop app. | Apache-2.0 |
| [Lighter](https://github.com/fieldwork-ai/lighter) | Runs Docker workloads from the command line and gives Linux containers access to Apple silicon GPU acceleration. | Apache-2.0 |
| [Rancher Desktop](https://github.com/rancher-sandbox/rancher-desktop) | Lets you [choose between Docker Engine and containerd](https://docs.rancherdesktop.io/ui/preferences/container-engine/general/) and optionally run Kubernetes. | Apache-2.0 |

## Other container and VM tools

| Project | How it fits into a Mac development setup | License |
| --- | --- | --- |
| [Apple Container](https://github.com/apple/container) | Runs Linux containers in lightweight VMs on Apple silicon through the `container` CLI. | Apache-2.0 |
| [Finch](https://github.com/runfinch/finch) | Provides the `finch` CLI for building and running images with nerdctl, containerd and BuildKit. | Apache-2.0 |
| [Lima](https://github.com/lima-vm/lima) | Creates Linux VMs with shared folders and port forwarding. It also supplies the VM layer for Colima. | Apache-2.0 |
| [Orchard](https://github.com/andrew-waters/orchard) | Adds a native Mac interface for managing containers and machines with Apple Container. | MIT |
| [Podman Desktop](https://github.com/podman-desktop/podman-desktop) | Manages Podman machines and containers through a desktop app. Docker clients can connect through Podman’s compatibility API. | Apache-2.0 |

Project descriptions and licenses checked against the linked repositories on December 31, 2026.
