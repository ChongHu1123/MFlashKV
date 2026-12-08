# Proposed PR 1: AMD HIP initiator over RDMA

Branch: `for-upstream/feat/hip-rdma` (2 commits on `main`, 16 files, about 1,300 lines added).

## Title

feat(hip): add an AMD HIP initiator on rocm-xio rdma-ep

## Description

### What this adds

`mflashkv::hip`, an AMD GPU initiator that reaches the existing verbs target over RoCEv2. It
mirrors the `mflashkv::cuda` host API on `hipStream_t` and shares the batch descriptors, the NVMe
layouts and the endpoint ABI, so an application switches backends by changing the namespace and
the stream type.

The transport is the GPU-resident queue pair of
[ROCm/rocm-xio](https://github.com/ROCm/rocm-xio)'s rdma-ep, so any NIC provider rocm-xio
supports (bnxt, mlx5, ionic, rocm-ernic) can carry it. There is no DOCA dependency.

- `include/mflashkv/hip.hpp`, `hip_link.hpp`: public API and link types.
- `src/hip/`: host setup (`host.cc`), device transport (`rdma.hpp`, `lanes.hpp`), wave logic
  (`batch.hpp`), kernels (`batch_kernels.hip`), `Makefile`.
- `examples/hip/`: `read` and `write`, the same flow as the CUDA examples.
- `README.md`, `DESIGN.md`, `API_IOLINK.md`: HIP rows and sections.

One block of 32 lanes serves each link. The lanes build NVMe commands and parse completions in
parallel, and lane 0 posts the RDMA work: payload and SQ writes, an ordering read, then the NVMe
doorbell.

### Differences from the CUDA backend

These follow from rocm-xio's interface and are documented in `API_IOLINK.md`:

- **One link per context.** rocm-xio opens one protection domain and one RC queue pair per
  backend, so a second `prepare_link` on a context returns `-EBUSY`.
- **One WQE per page.** No SGL, fenced or unsignaled chains. NIC completions are awaited on the
  GPU, including inside `submit_batches`.
- **Read policy.** `Fused` and `Pipelined` behave the same: the CQ is read first, then pages for
  successful commands.
- **Timeout.** Each wave's NVMe completion deadline is enforced. rocm-xio waits for NIC
  completions without a deadline.
- **Local address.** rocm-xio selects the RoCEv2 GID on port 1 and connects at the port's active
  MTU; a target with a lower path MTU limit is refused with `-ENOTSUP`.

### Build

```sh
make -j hip XIO=/path/to/rocm-xio DEPTH=256
```

`XIO` is a built rocm-xio tree. The RDMA provider defines are read from its `CMakeCache.txt` so
the queue pair layout matches the library. `ARCH` selects the GPU architecture (default
`native`).

### Testing

Built and tested against rocm-xio `45930de592b1a2a742ea42dcc0e108a1e7a61976` with ROCm 10.2
(HIP 7.17).

- **Build:** clean at `-Wall -Wextra` for gfx1201 on a Radeon RX 9070 host, and for
  gfx1250-strict.
- **Wave logic:** a host-side, single-lane simulation against a fake NVMe target covers batches
  of up to 1,500 blocks at queue depths 256 and 512, out-of-order completions, ring wrap, an NVMe
  error, a rejected request and a stalled SSD.
- **End to end, emulated hardware:** two QEMU guests, an emulated gfx1250 GPU and emulated ionic
  RDMA NICs. A GPU write of one block followed by a GPU read on a second queue returns the same
  data; a read of a different block differs; the server NIC's error counters stay at zero.

Not tested:

- **No physical RDMA NIC.** The backend has not run on real RDMA hardware. The test host has no
  RDMA NIC.
- **Only single-block requests ran end to end.** Multi-block batches and multi-wave batches ran
  in the simulation only.
- **mlx5, bnxt and rocm-ernic providers** were not exercised; the emulated NIC uses the ionic
  provider.

### Notes for reviewers

- **Target build.** The emulated test needed the verbs target to build without OFED and to
  accept a non-mlx5 NIC. Those changes are in the follow-up PR, not here.
- **NIC errors.** rocm-xio does not report NIC completion errors to the caller on the ionic
  path, so a failed RDMA operation is not turned into a link fault by this backend. This has
  been raised with rocm-xio.
- **rocm-xio fixes needed for some setups.** Building for gfx1250 and running on kernels without
  `CONFIG_DMABUF_MOVE_NOTIFY` both needed local workarounds in rocm-xio, and the emulated ionic
  NIC needs rocm-xio built with `-DIONIC_FW_VERSION=1`.
- **Clock unit.** The second commit fixes the deadline clock: HIP reports the wall-clock rate in
  kHz.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
