# rocm-xio: five issues found using it as a library on gfx1250 with the emulated ionic NIC

Found at `main` `45930de592b1a2a742ea42dcc0e108a1e7a61976`, ROCm core-10.2 (clang 24.0.0git), in
a qemu-tool guest (kernel 7.2.6) with an emulated gfx1250 GPU and the rocm-ernic NIC, which
presents as ionic. All were worked around locally to get an external consumer (MFlashKV's HIP
backend) and `xio-tester` running.

## 1. Nothing device-links for gfx1250

`__builtin_amdgcn_s_waitcnt` cannot be selected for that target:

```
LLVM ERROR: Cannot select: intrinsic %llvm.amdgcn.s.waitcnt
```

- Uses: `src/endpoints/nvme-ep/nvme-ep.hip:1148` and
  `src/endpoints/sdma-ep/sdma_device.hpp:438, 443, 448, 566`.
- Effect: `xio-tester` and any consumer linking `librocm-xio.a` with `-fgpu-rdc` fail at link,
  even if they never call those endpoints.
- Workaround used: replace it with `__threadfence_system()` under `__gfx1250__`. The right
  equivalent is the maintainers' to choose.

## 2. DMA-BUF registration is wrongly disabled on new kernels, then a null pointer is dereferenced

- `IBVWrapper::init_dmabuf_support_flag()` (`src/common/ibv-wrapper.cpp`) requires
  `CONFIG_DMABUF_MOVE_NOTIFY=y` in `/boot/config-*`. The 7.2 kernel no longer has that option, so
  DMA-BUF support is reported as off.
- `reg_mr()` then calls plain `ibv_reg_mr` on a GPU pointer, which fails and returns null.
- The `QueuePair` constructor reads `mr_nonfetching_atomic_->lkey` without checking: segfault at
  address `0x24` in `xio-tester rdma-ep` and in any consumer.
- Fixes needed: don't require the removed option, and check the registration results.

## 3. NIC completion errors are not reported (the important one)

- With the wrong opcode set (item 4) the NIC failed every work request: its log shows
  "unsupported op=33" and completions in error.
- `xio-tester rdma-ep --provider ionic --loopback -n 16` still printed "Test completed
  successfully!" (with "Warning: No valid timing data collected").
- A consumer's kernel returned with its work silently not done and no error anywhere.
- Per provider today: the ionic quiet path does not check CQE status;
  `ernic::Ops::poll_cq_until` does not check it either; `bnxt::Ops::check_cqe_error` calls
  `abort()` on the device.
- Request: record completion status on the `QueuePair` (an error flag or count the caller can
  read after `quiet`/`quiet_single`) for all providers, and don't abort. A consumer cannot do
  this itself because rocm-xio owns the CQ.

## 4. ionic firmware version is a build-time guess

`IONIC_FW_VERSION` defaults to 2. The emulated rocm-ernic implements ionic RDMA version 1 and
rejects version 2 opcodes. Building with `-DIONIC_FW_VERSION=1` works. Please detect the version
from the device at run time, or fail clearly when it does not match.

## 5. The NVMe header fetch saves an error page as a header

`scripts/build/fetch-nvme-headers.sh` uses `curl -sS` without `-f`. When GitHub returned HTTP 429,
the 313-byte error text was saved as `linux-nvme.h`, and the build failed much later with
confusing errors in `nvme-ep.h`. Use `-f` and fail the fetch.

## Requests from a library consumer (not bugs)

- `rdma_ep::Backend` opens its own device and PD per instance, so two QPs cannot share a memory
  registration.
- `quiet()` waits with no deadline; a non-blocking poll or a timeout would let callers enforce
  their own.
- `Backend` aborts the process on setup errors instead of returning them.
