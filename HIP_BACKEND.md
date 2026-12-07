# AMD (HIP) backend for MFlashKV — design & change notes

Status: **compiles** on snoc-strix (gfx1151, ROCm 7.x / HIP 7.17). Not yet run on
hardware. Next step is a QEMU VM test with emulated GPU + NVMe (see §6).

This backend adds AMD GPU support to MFlashKV by talking **NVMe directly from
the GPU** through [ROCm/rocm-xio](https://github.com/ROCm/rocm-xio)'s `nvme-ep`
endpoint, instead of the CUDA backend's RoCEv2/RDMA path to a target-owned
controller.

---

## 1. Why nvme-ep, not rdma-ep

MFlashKV's job is GPU→NVMe block I/O. The CUDA backend reaches a target module
that owns the NVMe controller over RDMA (RoCEv2) — RDMA is only the *transport*
it happened to use. rocm-xio's `nvme-ep` already implements the native AMD
equivalent: the GPU writes NVMe SQEs into a memory-mapped submission queue,
rings the NVMe doorbell, and polls completions, with a kernel module that owns
the controller and translates VRAM addresses so PRP1/PRP2 are valid for the SSD.

`rdma-ep` (GPU-initiated RDMA) was considered and rejected for this port: it
would reproduce the CUDA architecture (remote target, rkeys, WQE plumbing) and
add nothing for local NVMe. It also carries a fixed `rkey_`/`lkey_` per QP that
does not fit MFlashKV's per-request PRP model.

## 2. Files added / changed

**New (MFlashKV):**
- `include/mflashkv/hip.hpp` — public API, mirrors `cuda.hpp`
  (`create_context`, `register_buffer`, `prepare_link`, `activate_link`,
  `submit_batches`, `finish_batches`, `close_*`).
- `include/mflashkv/hip_link.hpp` — `DeviceLink` (GPU-visible NVMe queue
  pointers + doorbells + queue state), `IoLink`, queue-depth constants.
- `src/hip/nvme_queue.cuh` — device-side transport: `Lanes`/`group`/`bcast`/
  `now_ns`, `submit_wave`, `finish_wave`, SQE publish + doorbell ring.
- `src/hip/batch_kernels.hip` — `issue`/`finish` kernels + `submit_batches`/
  `finish_batches` launchers (faithful port of `batch_kernels.cu`).
- `src/hip/host.cc` — host setup: open controller, detect BDF, map BAR0,
  register buffers for DMA, create per-link queue pairs, upload descriptors.
- `src/hip/Makefile` — builds `libmflashkv_hip.a` with `hipcc`.

**Changed (MFlashKV):**
- `include/mflashkv/nvme.hpp` — `MFLASH_NVME_FN` now also expands to
  `__host__ __device__` under `__HIPCC__`/`__HIP_DEVICE_COMPILE__` so the shared
  NVMe helpers are callable from device code.
- `Makefile` — added a `hip` target (`make hip`).

**Changed (rocm-xio):** none required — see §4.

## 3. Design

- **Transport:** local NVMe. One CTA (one wavefront) per link drives one NVMe
  I/O queue pair. Each request becomes one NVMe Read/Write command; PRP1 is the
  DMA (bus) address of the request's registered GPU page, carried in the
  request's `lkey` field (unused by RDMA, repurposed here).
- **Queue setup (host):** `create_context` resolves the controller path, detects
  the PCI BDF, maps BAR0 for GPU doorbell access, and queries LBA size /
  namespace capacity. `prepare_link` creates a dedicated queue pair via
  `xio::nvme_ep::createQueue` (SQ/CQ in VRAM) and uploads a `DeviceLink`.
- **Memory registration:** `register_buffer` calls `xio::exportRegVramBuf` to
  export the caller's VRAM allocation as a DMA-BUF and learn its bus address for
  PRP1. The allocation stays caller-owned.
- **Doorbells:** computed from the GPU-mapped BAR0 as
  `bar0_gpu + 0x1000 + 8*qid` (SQyTDBL) and `+4` (CQyHDBL), rung with
  `xio::ringDoorbell` (which provides the required store fence).
- **Completions:** lane 0 polls the CQ single-consumer; each CQE's CID maps back
  to its request slot via `nvme::cid_slot`, so completions may arrive in any
  order. Phase-tag protocol matches the CUDA backend.
- **Timing:** `now_ns()` scales `wall_clock64()` (a steady counter) by
  `hipDeviceAttributeWallClockRate`, stored per link.
- **Read policy:** `Fused`/`Pipelined` collapse to one path — local NVMe reads
  DMA straight into the registered page, so there is no separate fetch stage.

## 4. What rocm-xio needs (answer: essentially nothing)

`nvme-ep` already exposes every primitive this backend uses:
`createQueue`/`deleteQueue`, `queryLbaSize`/`queryNamespaceCapacity`,
`exportRegVramBuf`, `mapPciBar`, `detectBdfFromDevice`,
`checkKernelModuleLoaded`, `resolveNvmeDevicePath`, and the device-side
`XioComEnqueue`/`XioComDequeue`/`ringDoorbell` + PRP helpers. Emulated-NVMe
detection and the QEMU MMIO-bridge doorbell path also already exist.

Requirements, not code changes:
- The **kernel module** (`kernel/rocm-xio/`) must be built (Kbuild) and loaded
  (`modprobe rocm-xio`) before the backend can run. It is a separate build from
  the userspace library.
- The userspace library is currently **static** (`librocm-xio.a`, built with
  `-fgpu-rdc`); consumers device-link at final link. A shared build
  (`BUILD_SHARED_LIBS=ON`) would be a convenience, not a requirement.

Possible future ergonomics (non-blocking): a small helper that bundles
"open controller + map BAR0 + create queue + compute doorbell pointers" would
remove the boilerplate now duplicated in `host.cc`.

## 5. Build

```sh
# On snoc-strix, with rocm-xio already built at ~/rocm-xio:
make hip                      # -> build/hip/<arch>/d2048/libmflashkv_hip.a
# Override the rocm-xio location if needed:
make hip XIO=/path/to/rocm-xio
```

Verified: `host.o` + `batch_kernels.o` compile and archive; `batch_kernels.o`
carries embedded GPU code (`llvm_offloading` sections; `issue`/`finish` present
as offloading entries).

## 6. Next step — QEMU VM test

Plan: run inside a QEMU VM with **emulated NVMe** (QEMU `0x1b36` device, which
rocm-xio detects via `detectEmulatedNvme`) and an emulated/passthrough GPU, to
validate queue creation, doorbell ringing, and a round-trip read/write without
touching real hardware. Open questions to resolve before testing:
- Exact "emulated GPU" story in the VM (no QEMU device exists for AMD GPUs —
  confirm whether this means VFIO passthrough of the Strix Halo GPU, or a
  software-emulation path).
- Building + loading the rocm-xio kernel module inside the guest.
- A minimal read/write example driving `submit_batches`/`finish_batches` (the
  CUDA `examples/` have not been ported yet).

## 7. Known gaps / TODO

- No examples ported yet (`examples/hip/read.cc`, `write.cc`).
- Doorbell offset formula (`0x1000 + 8*qid`) assumes the standard NVMe layout;
  confirm against the controller's CAP.DSTRD on real hardware.
- `close_context` does not unmap BAR0 (process-lifetime mapping for now).
- Single-consumer CQ polling (lane 0); parallel CQ consumption is a future
  optimization.
- `memory_mode` uses `SQ_DEVICE | CQ_DEVICE`; revisit if a controller needs
  coherent-host queues.