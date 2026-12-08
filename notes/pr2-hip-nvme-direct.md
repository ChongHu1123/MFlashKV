# Proposed PR 2: direct NVMe transport for the HIP backend, and local target queues

Branch: `for-upstream/feat/hip-nvme-direct`, stacked on `for-upstream/feat/hip-rdma` (7 commits
on top of PR 1, 21 files, about 1,700 lines added). Until PR 1 merges, its diff against `main`
includes PR 1. The branch carries its own copy of PR 1's clock fix (`1c53786`), which drops out
on rebase.

## Title

feat(hip): add a direct GPU-to-NVMe transport and local target queues

## Description

### What this adds

`mflashkv::hip::direct`, an AMD GPU initiator for an SSD in the same host. The GPU writes NVMe
commands into a queue pair of its own, rings the SSD's doorbells and polls the completion queue,
and the SSD moves payload to and from GPU memory by peer-to-peer DMA. There is no NIC in the
path. It uses the same batch descriptors and wave scheduling as `mflashkv::hip` and builds into
the same `libmflashkv_hip.a`.

The queue pair can come from either of two owners of the controller:

1. **ROCm/rocm-xio's nvme-ep kernel module**, which adds a queue pair beside the native NVMe
   driver (`ContextOptions::controller`).
2. **The MFlashKV target module**, which keeps exclusive ownership of the offline SSD and hands
   the GPU individual QIDs (`ContextOptions::target`). The other QIDs stay available to remote
   RDMA initiators, so one SSD can serve both.

### Changes

Initiator:

- `include/mflashkv/hip_direct.hpp`, `hip_direct_link.hpp`; `src/hip/direct_host.cc`,
  `direct_queue.hpp`, `direct_kernels.hip`.
- A request names its registration by index in `IoRequest::lkey` and a 4 KiB-aligned page by
  address, so PRP1 is a full 64-bit bus address.
- The lanes scan the completion queue together; CQEs are matched by CID, bounds-checked and
  de-duplicated. A link records why it stopped (`Fault::Timeout` or
  `Fault::InvalidCompletion`) and the rejected entry.
- `create_context` rejects a queue depth above the controller's `CAP.MQES`.
- Examples `direct_read`, `direct_write` and `direct_bench` (read-only throughput).

Target (`target/`):

- **Local queues.** `MFLASHKV_LOCAL_PREPARE` moves a QID's queue pair from the target's DRAM
  onto GPU memory passed as a DMA-BUF and marks the QID `MFLASHKV_LOCAL`; an RDMA `PREPARE` on
  it then returns `EBUSY`. `MFLASHKV_LOCAL_MAP` maps a GPU payload range for the SSD. On release,
  or when the owning file closes for any reason, the queue pair is deleted before the GPU memory
  is unmapped and the DRAM queue pair is recreated; if a queue pair cannot be deleted the
  controller is stopped instead.
- **`TRANSPORT=none`** builds a target with no remote transport, for hosts that only use local
  queues. It needs no OFED.
- **`vendors`** module parameter admits SSDs outside the built-in vendor list.
- **Kernel portability.** Builds on kernels from 6.12 (no `no_llseek`), finds the HCA without
  `ib_device_get_by_name()` and without requiring mlx5 on those kernels, and follows the DMA-BUF
  `move_notify` to `invalidate_mappings` rename.

### Testing

rocm-xio `45930de592b1a2a742ea42dcc0e108a1e7a61976`, ROCm 10.2 (HIP 7.17).

**Real hardware:** Radeon RX 9070 (gfx1201), 16 GB SLC NVMe SSD, Linux 7.0.

- Read, write and read-back verified byte for byte through both owners: rocm-xio's kernel module
  and the target module (`TRANSPORT=none`). After restoring the native driver, the filesystem
  sees the data the GPU wrote.
- Per-QID split on the target: two QIDs local while two stay idle; an RDMA `prepare` on a local
  QID is refused; all QIDs recover after the initiator is killed with `SIGKILL`.
- Throughput, random 4 KiB reads into GPU memory (`direct_bench`, rocm-xio kernel module):

  | Links | Queue depth | Blocks per round | IOPS |
  | --- | --- | --- | --- |
  | 1 | 256 | 1 | 21,315 |
  | 1 | 256 | 64 | 584,303 |
  | 1 | 1024 | 1,023 | 907,232 |
  | 4 | 1024 | 1,023 | 1,080,612 |

  `fio` with io_uring and O_DIRECT on the same SSD: 349,232 IOPS with one job and 1,087,126 with
  four. Four GPU links reach the drive's ceiling.

**Emulated hardware:** QEMU guests with an emulated gfx1250 GPU and QEMU's NVMe, Linux 7.2.6.

- Write and read-back through a target local queue, and a two-link `direct_bench` run with no
  faults.
- The verbs build of the target, with the local-queue code, loads there on an emulated ionic
  RDMA NIC and serves the PR 1 initiator.

**Simulation:** the wave logic passes a host-side, single-lane simulation against a fake SSD
(multi-wave batches, ring wrap, out-of-order completions, NVMe error, rejected requests,
timeout).

Not tested:

- **RDMA and local queues on one target at the same time.** Each was run on its own target
  instance.
- **The verbs target with OFED.** The verbs build was compiled and run only against in-tree RDMA
  headers on Linux 7.2.6.
- **Local queues with `hbm=1`** are refused rather than supported, and local queues are not
  built for `TRANSPORT=urma`.
- **rocm-xio's emulated-controller (MMIO bridge) doorbell path** is implemented but was not run.

### Notes for reviewers

- **Scope.** The target changes add an ioctl interface and a build mode. If you would rather
  review them separately, the last two commits (`54d0a3f`, `f3a233b`) split off cleanly.
- **Queue IDs with rocm-xio's kernel module.** That path takes QIDs from the native driver's own
  range (the controller's highest by default). The target path avoids this by owning the
  controller.
- **Registrations must be contiguous for the SSD.** rocm-xio and the target both refuse a GPU
  range that maps as more than one segment; a power-of-two allocation of 2 MiB or more
  registers as one.
- **Queue memory with rocm-xio's kernel module** stays mapped until the process exits; rocm-xio
  has no call to free it.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
