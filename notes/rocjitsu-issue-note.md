# rocjitsu: gfx1250 B0-to-A0 translation breaks kernel entry for larger code objects; GPU stores to another device's register fault

## Environment

- rocjitsu from rocm-systems `develop` `80065c5b9904bd22f87e503953b2ba52aadb2c99`, built with
  libvfio-user fork `3719c3a`, config `gfx1250_mi455x.json`, served over vfio-user to QEMU
  (sbates fork, `4cb9698`).
- Guest: `qemu-tool-rocm-golden:20261202.gfa32148`, kernel 7.2.6-dmabuf, ROCm core-10.2
  (HIP 7.17.26434), `hipcc --offload-arch=gfx1250 -fgpu-rdc`.

## Issue A: translated code object starts executing in the wrong function

**Symptom.** A HIP kernel fails with "an illegal memory access was encountered" (error 700). The
guest logs a no-retry page fault at address 0. Small kernels work; two larger code objects fail
every time, including as the first GPU program after a restart.

**What the trace shows.** With `RJ_LOG_GROUPS=VM`, for a kernel whose symbol is at object address
`0x1f500`:

| | Instructions |
| --- | --- |
| Expected at entry (from `llvm-objdump` of the object) | `s_setreg_imm32_b32`, `s_mov_b64 s[64:65], 0`, `v_nop`, `global_prefetch_b8`, `s_load_b64 s[2:3], s[0:1], 0x0` |
| Executed at entry (rocjitsu log, pc = base + `0x1f500`) | `v_and_b32_e32` (`36002904`), `v_and_b32_e32` (`36082B05`), `s_wait_loadcnt`, `s_delay_alu`, `v_mad_nc_u64_u32 v[0:1], v0, 24, v[12:13]` (`D6FA0000 04313100`), `v_mad_u32`, `global_load_b64` |

The executed bytes are found in the untranslated object at `0x3796C`, inside a different function,
`0x1846C` bytes past the kernel's entry. The registers that code uses were never set, so the
`global_load_b64` reads virtual address 0 and the wavefront halts:
`HALT(DataVmAccess) pc=base+0x1f520 outcome=2`.

**Translation log for the failing object** (`HSA_HOTSWAP_VERBOSE=1`):

```
[hsa-hotswap-rj] eager translation source_id=fnv1a64:a62fe131c92287a3 input_revision=b0
output_revision=a0 outcome=translated changed=503 input_bytes=338936 output_bytes=338936
translation_status=0 status=0
```

**Workaround.** `HSA_HOTSWAP_ENABLE=0`. With the hook off, the same binaries run correctly.

**Correct usage, confirmed 2026-12-08.** Building for `--offload-arch=gfx1250-strict` and running
with `HSA_DISABLE_GFX12_STRICT=0` avoids the translator altogether: the device then reports as
`gfx1250-strict`, the hook installs but translates nothing, and both failing reproducers pass
with the hook at its default. Without `HSA_DISABLE_GFX12_STRICT=0` the guest's HIP runtime
rejects a strict code object ("device kernel image is invalid", error 200), because the device
reports as plain `gfx1250`.

So this issue only affects code built for plain `gfx1250`. What remains worth fixing is the
failure mode: the translator reports `outcome=translated ... status=0` for an object it then runs
from the wrong address, and the only symptom is a page fault at address 0.

**Not established.** The translated object was not inspected, so "entry point not adjusted" is a
hypothesis. `HSA_HOTSWAP_DUMP_DIR` with `HSA_HOTSWAP_DUMP_SOURCE=1` wrote nothing, presumably
because the translation reported success.

**Reproducers.**

- rocm-xio `main` (`45930de`): `xio-tester rdma-ep --provider ionic --loopback -n 1` (faults
  reading `0x3f80`).
- MFlashKV, `sbates130272/MFlashKV` branch `for-upstream/feat/hip-nvme-direct`: `direct_write`.

## Issue B: a GPU store to another device's register faults, and the guest then waits forever

**Symptom.** A kernel stores 4 or 8 bytes to a GPU address that maps another PCI device's BAR
(mapped in the guest with `hipHostRegister(..., hipHostRegisterIoMemory)`): a NIC doorbell, an
NVMe doorbell. The kernel never completes. In the cases run, `hipDeviceSynchronize()` did not
return and rocjitsu sat at 0% CPU.

**Trace.** The page-table walk is correct: PTE `0x80c00000fe202277`, system bit set, resolves to
guest physical `0xfe202000`, the target register. The store then reaches
`VfioDeviceHost::copy_guest_memory` (`vmm/vfu/vfio_device_host.cpp`).
`guest_regions_.reaches_uncovered()` is false, `prepare_mapped_span()` fails because the address
is not mappable memory, and the function returns `Faulted`. The wavefront halts with
`HALT(DataVmAccess) outcome=2`.

**Change that makes it work.** Where the mapping fails (and in `atomic_store`), a write of up to
8 bytes is sent with the libvfio-user fork's `vfu_mmio_write()`, which QEMU delivers to whatever
owns the address. Patch against `80065c5`:
`~/.cache/mflashkv-vm-test/rocjitsu-80065c5-register-writes-clean.patch` on snoc-think (2 files,
42 insertions). The patch as saved is a cleaned copy of what was tested and has not itself been
rebuilt.

**Result with the change.** GPU stores arrive at a vfu-doorbell ringee (values checked), at the
emulated rocm-ernic doorbell page, and at QEMU's NVMe doorbells. Two full I/O paths that depend
on it then pass.

**Open questions.**

- `vfu_mmio_write()` is synchronous and is called with `vfu_mutex_` held. The vfu-doorbell rig's
  `poll-mmio` case, the documented single-socket deadlock, did not return within 30 s on this
  QEMU. No deadlock was seen in the GPU runs, but the risk is there.
- Is the intended route instead QEMU's `x-peer-mmio` (fork branch `feat/vfio-user-peer-mmio`),
  with rocjitsu accepting non-mappable windows? Today it logs "ignoring the guest window ... no
  usable shared mapping or peer route".
- A faulted data access should surface in the guest as a fault rather than a hang.
