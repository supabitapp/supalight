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
| Card | 1 | Starts and ends the processes that use the Mac's GPU for containers |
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

## Clock

The guest's counter stands still while the Mac sleeps, and the Mac corrects its own clock all the time. So Linux asks the hypervisor for the Mac's time, the way it asks KVM, and `guest/clock.blood` compares the two clocks once a second. A clock that is more than 50 ms off jumps. A better one catches up slowly, so that programs do not see time go backwards. Timers in the guest do not count the time that the Mac was asleep, as on a Linux laptop.

`test/clock.py` sets Linux's clock back, which is what a sleep does to it.

## GPU

Linux sees a virtio graphics card without a screen (`vmm/card.blood`, `vmm/renders.blood`). Containers use it through Vulkan with Mesa's driver "Venus", which sends Vulkan calls to the Mac instead of to hardware.

The hypervisor does no graphics work. `virgl_render_server` from virglrenderer runs each program's calls on MoltenVK, which runs them on Metal. `graphics/build` builds the first and fetches the second at fixed versions. Each program in the guest that opens the card gets a process of its own on the Mac. The two talk through memory that they share, which the guest finds at addresses above its own memory. So the card's thread is only busy while a program starts, ends or asks for memory.

Containers can send a renderer anything. Each one runs in a sandbox that lets it read its own folder, use the GPU and write to a cache for compiled shaders, and nothing else. The hypervisor checks every number that a renderer or the guest sends, and waits at most 10 seconds for an answer. The renderers end 10 seconds after the last program closes the card.

On an M5 Max, llama.cpp with Qwen2.5 3B (Q4_0) gave these tokens per second on January 2, 2027:

| Where | Reading a prompt | Writing |
| --- | --- | --- |
| Container, GPU | 2,226 | 153 |
| Container, 18 CPUs | 509 | 74 |
| Mac, Metal without tensor units | 2,440 | 208 |
| Mac, Metal | 6,733 | 209 |

Vulkan has no access to the tensor units in the GPU of an M5. CUDA cannot work, because it needs NVIDIA's hardware.

`guest/graphics-in-mac-pages.patch` makes Linux hand out the card's memory in pieces of 16 KiB, the size of a page on the Mac.

## Intel images

[FEX](https://github.com/FEX-Emu/FEX) translates Intel programs inside the guest, so Rosetta is not needed. `guest/fex` builds it. `guest/intel-memory-order.patch` lets a thread ask for the order in which Intel's CPUs write to memory. FEX translates at most 500 instructions at once here, not 5,000, because Chromium otherwise took 21 seconds to start instead of 1.5.

## Not proven yet

- The Mac going to sleep and waking up. A test sets the guest's clock back as a sleep would, but no test has put a Mac to sleep.
- macOS 26. All tests ran on macOS 27.2.
- SMB drives and folders that macOS asks the user about. The server sends such requests to a clerk.
- A VM that runs for days.
- Random requests from a hostile guest. Unit tests cover some broken queues and requests.
- A file that the Mac changes in the moment between a container's write and our look at its time. The container could keep the old content in its cache until the next change.
