# The hypervisor

Supalight runs its Linux VM with its own hypervisor in `vmm/`, written in Blood on Apple's Hypervisor.framework. That framework provides CPUs, memory mappings and an interrupt controller. The devices, the boot of Linux and the file server for shared folders are ours. This page is for people who change that code.

## Start and stop

The worker fills in a `Plan` and calls `start` in `vmm/main.blood`, which returns once the VM's threads run. Three things pass between the two afterwards:

- `sl_vmm_call` connects the worker to a port in the guest.
- `sl_vmm_hand_over` gives the hypervisor a client's socket. It connects the client to a port in the guest and owns the socket from then on. `sl_left` tells the worker when the client is gone.
- `sl_arrived` hands the worker each connection from the guest. `sl_stopped` comes once, with 0 after a power off and another number after a failure.

A process has one VM, and the process ends with it.

## Threads

`Part` in `vmm/machine.blood` lists every kind of thread and `Device` lists every device.

| Thread | Count | Work |
| --- | --- | --- |
| CPU | one per CPU | Runs the guest. Answers shared folders, the console, random numbers and returned memory |
| Disk | 4 for the data disk, 1 for the system | Reads, writes and flushes |
| Exchange | 1 | Connections between the Mac and the guest |
| Network | 1 | Packets to and from macOS |
| Keeper | 1 | Closes files that nobody uses and follows drives as they come and go |
| Clerk | 0 to 128 | File requests that can wait for long, such as on a network drive |

Each thread has its own `Machine`, a set of handles to shared state. Every queue, device and group of files has a lock of its own. Guest memory has none, so a value from the guest is copied once and only the copy is checked.

A trap in any thread ends the VM. The thread logs the place of the trap, stops the CPUs and reports the failure. Writes that the guest already got an answer for are on the Mac at that point.

## Memory

The guest reports memory it has freed. macOS counts a page as ours until its mapping is replaced, so the hypervisor takes the block from the guest, maps fresh memory in its place and gives it back. This works in blocks of 2 MiB or less. `madvise` does not lower the count.

Memory that Linux uses to cache files stays with the VM.

## Shared folders

The CPU that asks also gets the answer, without waking another thread. If a request can take long, the CPU declines it. Linux then sends it again through a normal queue and a clerk answers it.

A change reaches the Mac before the container is told that it is done.

Files on the main disk are opened by their number through `/.vol`, so a file that the Mac moves is still found. The server keeps a file open for as long as the guest has it open. A program can therefore go on with a file that the Mac deletes or replaces.

`chown` and rights that macOS cannot express are kept in the extended attribute `app.supalight.owner`.

## Intel images

[FEX](https://github.com/FEX-Emu/FEX) translates Intel programs inside the guest, so Rosetta is not needed. `guest/fex` builds it. `guest/intel-memory-order.patch` lets a thread ask for the order in which Intel's CPUs write to memory.

## Not proven yet

- The Mac going to sleep and waking up. The guest's clock may be late afterwards.
- macOS 26. All tests ran on macOS 27.2.
- SMB drives and folders that macOS asks the user about. The server sends such requests to a clerk.
- A VM that runs for days.
- Random requests from a hostile guest. Unit tests cover some broken queues and requests.
- A file that the Mac changes in the moment between a container's write and our look at its time. The container could keep the old content in its cache until the next change.
