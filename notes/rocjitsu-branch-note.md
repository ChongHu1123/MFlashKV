# rocjitsu: branch needed for the MFlashKV / rocm-xio VM tests

## What this is for

Two MFlashKV pull requests (an AMD HIP backend over RDMA, and a direct GPU-to-NVMe transport)
were tested on 2026-12-08 in the qemu-tool `storage` flavor with rocjitsu as the emulated gfx1250
GPU. Both pass, and rocm-xio's `xio-tester rdma-ep --provider ionic --loopback` passes too. They
need one rocjitsu change that upstream does not have. This note describes it so it can go on a
branch.

## Base

rocm-systems `develop` at `80065c5b9904bd22f87e503953b2ba52aadb2c99`, `emulation/rocjitsu`.

## The change: deliver a GPU store to another device's register

**Problem.** A kernel stores 4 or 8 bytes to a GPU address that maps another PCI device's BAR: a
NIC doorbell or an NVMe doorbell, mapped in the guest with
`hipHostRegister(..., hipHostRegisterIoMemory)`. The page-table walk is correct, but
`VfioDeviceHost::copy_guest_memory` (`lib/rocjitsu/src/rocjitsu/vmm/vfu/vfio_device_host.cpp`)
cannot map the destination as memory and returns `Faulted`. The wavefront halts and the guest
waits forever.

**Fix.** Send a register-width write to the client with the libvfio-user fork's
`vfu_mmio_write()`, which QEMU delivers to whatever owns the address.

**Patch.** `patches/rocjitsu-80065c5-register-writes-clean.patch` beside this note (also in
`~/.cache/mflashkv-vm-test/` on snoc-think). Two files, 42 insertions:

- `cmake/rj_libvfio_user.cmake`: define `RJ_HAVE_VFU_MMIO_WRITE` when the libvfio-user header
  declares `vfu_mmio_write`.
- `vmm/vfu/vfio_device_host.cpp`: a helper `write_peer_register()`, called
  - in `copy_guest_memory` where `prepare_gap()` fails for a write to the guest (this is the
    branch the doorbell stores actually take),
  - in `copy_guest_memory` where `reaches_uncovered()` is true,
  - in `atomic_store` for both of those cases.

**Status of the patch.** The image that was tested
(`...rocm-rocjitsu-sbates-fork:local-mmio-write-vmlog` on snoc-think) has this logic plus extra
`DEBUG` log lines. The patch file is the same change rewritten without them, and has **not** been
rebuilt or rerun. Rebuild before trusting it.

## Build requirements

- libvfio-user must be the fork that has `vfu_mmio_write`: `sbates130272/libvfio-user` at
  `3719c3a852820502a7adc9c0c363fd64d48addf0`, the commit QEMU is built against. With upstream
  libvfio-user the define is absent and behaviour is unchanged.
- At `80065c5`, GCC 14 fails the `-Werror` build on an ignored `read()` result
  (`vfio_device_host.cpp:985`, `(void)::read(quiesce_wake_->fd(), ...)`). The CI image recipe's
  patch for this no longer applies to `develop`. The test build passed
  `-Wno-error=unused-result`; a proper fix belongs on the branch.

## How the guest must run GPU code

Build for `--offload-arch=gfx1250-strict` and run with `HSA_DISABLE_GFX12_STRICT=0`. Code built
for plain `gfx1250` goes through the B0-to-A0 translation hook, which mis-ran both test code
objects (details in `rocjitsu-issue-note.md`).

## How to check the branch

In a qemu-tool `storage` client guest with the vfu-doorbell rig attached:

1. `~/.cache/mflashkv-vm-test/gpudb.hip` (on snoc-think): a kernel stores to the ringee's
   register at BAR0 + 0x2000. Expect the store to arrive: `vfu-ring dump 0` shows `writes=1`, and
   `vfu-ring log` shows the value (5 for the plain store, 6 for rocm-xio's fenced store).
2. `xio-tester rdma-ep --provider ionic --loopback -n 16` passes (rocm-xio built with
   `-DGDA_IONIC=ON -DIONIC_FW_VERSION=1`).
3. MFlashKV `direct_write` / `direct_read` round trip, and the RDMA write and read across the two
   guests. The working setup is in `~/.cache/mflashkv-vm-test/README.txt` on snoc-think.

## Open design points for the branch

- **Deadlock exposure.** `vfu_mmio_write()` is synchronous and is called with `vfu_mutex_` held.
  No deadlock occurred in the GPU runs, but the vfu-doorbell rig's `poll-mmio` case (the
  documented single-socket deadlock) did not return within 30 s on the same QEMU.
- **Which route is intended.** The alternative is QEMU's `x-peer-mmio`, where QEMU announces
  other devices' BARs and the ordinary DMA write path reaches them. rocjitsu currently refuses
  such windows ("ignoring the guest window ... no usable shared mapping or peer route").
- **Scope of the fallback.** It applies to any write of up to 8 bytes that cannot be mapped,
  not only to known device registers. A stray store to an unmapped address would be forwarded
  to QEMU instead of faulting.
- **Faults should not hang.** Independently of this change, a data-access fault left the guest
  waiting instead of reporting an error.
