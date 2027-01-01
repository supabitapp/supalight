# Open-source alternatives

- [Apple Container](https://github.com/apple/container)
- [Arca](https://github.com/Vas-Solutus/arca)
- [Colima](https://github.com/abiosoft/colima)
- [Dory](https://github.com/Augani/dory)
- [Finch](https://github.com/runfinch/finch)
- [Harbor](https://github.com/abeldzan/harbor)
- [Kiri](https://github.com/libracoder/kiri)
- [Lighter](https://github.com/fieldwork-ai/lighter)
- [Lima](https://github.com/lima-vm/lima)
- [Orchard](https://github.com/andrew-waters/orchard)
- [Podman Desktop](https://github.com/podman-desktop/podman-desktop)
- [Rancher Desktop](https://github.com/rancher-sandbox/rancher-desktop)

## Hypervisors written in Blood

These run Linux or Android on Apple silicon through Hypervisor.framework. Read them before you write our own. All five are under the MIT License.

Our own hypervisor must run Intel images (`linux/amd64`) as well as ARM ones. Rosetta reaches the guest through Virtualization.framework today, so the replacement needs its own way. Vial translates Intel programs inside the guest with [FEX](https://github.com/FEX-Emu/FEX) (`guest/fex`), and a kernel patch gives those programs Intel's memory order (`guest/kernel/patches/intel-memory-order.patch`).

- [boxcrane](https://github.com/ZNZ-systems/boxcrane) runs Linux VMs and containers. `engine/hv` holds the hypervisor and returns freed memory to the Mac.
- [Vial](https://github.com/tomanagle/vial) runs Docker containers. `pkg/hv`, `pkg/vmm` and `pkg/virtio` hold the hypervisor, and `pkg/sharefs` serves shared folders.
- [BloodVM](https://github.com/Deepam02/bloodvm) runs small VMs on Linux and macOS. `host` shows how to share memory with a guest safely.
- [flick](https://github.com/Rohithgilla12/flick) runs each command of an image in its own VM.
- [bloodsim](https://github.com/icantcodefyi/bloodsim) runs Android, and saves and restores the whole machine.
