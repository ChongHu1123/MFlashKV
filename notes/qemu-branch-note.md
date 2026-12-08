# QEMU fork: branch needed for the MFlashKV / rocm-xio VM tests

## What this is for

Two MFlashKV pull requests (an AMD HIP backend over RDMA, and a direct GPU-to-NVMe transport)
were tested on 2026-12-08 in the qemu-tool `storage` flavor: two guests, an emulated gfx1250 GPU
(rocjitsu) and emulated RDMA NICs (rocm-ernic) attached with `vfio-user-pci`, and QEMU's own NVMe
devices. Both pass. This note says which QEMU changes that depended on, so they can live on one
branch that does not depend on `pci-mmio-bridge`, which is being deprecated.

## The build that was tested

`sbates130272/qemu`, branch `dev/stephen/pci-mmio-bridge-submit`, tip `4cb9698b61`
(image `...qemu-libvfio-user-sbates-fork:20261112.gdca6903-qemu.4cb9698-vfu.3719c3a`), built
against the libvfio-user fork at `3719c3a`. It is 24 commits on top of the 11.1.3 release commit
`005c61c0ef`. Only this whole build was tested; no subset of it was.

## What the tests exercised in QEMU

1. **A vfio-user server writing to a register of another device.** The server sends
   `VFIO_USER_DMA_WRITE` for a guest physical address that is not RAM (libvfio-user fork's
   `vfu_mmio_write()`), and QEMU dispatches it as an MMIO write. Used three ways:
   - emulated GPU to QEMU's NVMe doorbells (BAR0 + 0x1000...),
   - emulated GPU to the emulated NIC's doorbell page (BAR2 of the ionic device),
   - emulated NIC to QEMU's NVMe doorbells (an RDMA Write whose destination is the register).
2. **QEMU's NVMe using memory in the emulated GPU's BAR**, with `vram-dev=<id>,vram-bar=<n>` on
   the `nvme` device: I/O payload DMA into GPU memory, and submission and completion queues
   placed in GPU memory.
3. Ordinary NVMe doorbell writes arriving through `address_space` dispatch (the `nvme` device's
   `ioeventfd` was at its default, off).

## The 24 commits, sorted by what the tests needed

Needed (exercised):

| Commit | Subject |
| --- | --- |
| `c88c83ebe2` | hw/vfio-user: extend DMA_WRITE to dispatch MMIO GPAs (Option A) |
| `b7adbca873` | docs/vfio-user: document vfu_mmio_write and Option A DMA_WRITE extension |
| `ecc35a4a15` | nvme: Add support for GPU VRAM peer-to-peer DMA |
| `b423731a6d` | hw/nvme: Add vram-dev and vram-bar properties to NvmeCtrl |
| `605e7381b9` | hw/nvme: Use pci_get_bar_addr() for dynamic VRAM BAR lookup |
| `a2ee87e34b` | hw/vfio: assign region fd to RAMBlock for vfio-user P2P DMA |
| `0d55dc8e22` | nvme: allow queues and descriptor lists in VRAM |
| `76751462d7` | nvme: resolve vram-dev lazily by id rather than eager link |

In the tested build, not known to be exercised (keep unless there is a reason to drop):

| Commit | Subject |
| --- | --- |
| `8c830fec7b` | hw/nvme: Add tracepoint for completion queue DMA writes |
| `5fe782b316` | hw/nvme: Add tracepoints for IO DMA read/write operations |
| `d2bc5a586a` | hw/nvme: Add lbaf-mask property to filter advertised LBA formats |
| `a62c567799` | nvme: optional polling of shadow doorbells |
| `4cb9698b61` | nvme: read shadow doorbells via address_space_memory, not PCI DMA AS |
| `5b557c7cda` | hw/vfio-user: implement host MMIO doorbell via eventfd (Option B) |
| `8d6c509b4d` | hw/vfio-user: fix doorbell use-after-free and add pci-testdev test trigger |
| `89f14af8b9` | hw/vfio-user: fix free(): invalid pointer crash in doorbell teardown |
| `a7bbe2a3ee` | docs/vfio-user: document P2P DMA paths, host doorbell fd, and pci-mmio-bridge |

`pci-mmio-bridge` only (candidates to leave off the new branch):

| Commit | Subject |
| --- | --- |
| `d29485b3da` | hw/pci: Add PCI MMIO Bridge for device-to-device MMIO |
| `1da87b2274` | pci-mmio-bridge: Add guest testing infrastructure and kernel modules |
| `a968052080` | pci-mmio-bridge: Support multi-bus BDF resolution |
| `79fa4e330b` | hw/pci: back pci-mmio-bridge shadow buffer with a memfd |
| `ff77520a48` | hw/pci: use QEMU_CLOCK_HOST for pci-mmio-bridge poll timer |
| `44f91ca2f7` | hw/pci: add E820 reservation, override GPA support, and fix header for pci-mmio-bridge |
| `a512166276` | hw/pci: fix vfio-user write path and override GPA commit trigger |

Check `a512166276` before dropping it: its subject mentions the vfio-user write path, so it may
carry a fix the non-bridge paths need. `a7bbe2a3ee` (docs) also describes the bridge.

## Optional: x-peer-mmio

`feat/vfio-user-peer-mmio` (`1bf7d5d2d0`, `560e89fe11`, `970b8b1c77`, `703cf757d7`) adds
`x-peer-mmio`, which announces other devices' BARs to each vfio-user server so the ordinary
`vfu_addr_to_sgl` / `vfu_sgl_write` path can reach them. That branch sits on plain 11.1.3 and so
lacks the NVMe `vram-dev` work. The four commits apply cleanly on `4cb9698b61`; the combined diff
is `patches/qemu-4cb9698-plus-peer-mmio.diff` beside this note, and it builds
(image `...qemu-libvfio-user-sbates-fork:local-peer-mmio` on snoc-think). It was **not** deployed
or run: the tests passed without it, using `vfu_mmio_write()`. Without `x-peer-mmio`, the
vfu-doorbell ringer's `mode=sgl` fails with `ENOENT` against the NVMe, as expected.

## How to check a new branch

On a qemu-tool `storage` stack with the vfu-doorbell rig on the client
(`qemu/overlays/vfu-doorbell.xml` layered by hand, `setpci -d 1de0:0002 COMMAND=0x4:0x4`):

1. `vfu-ring selftest`: all six ringer scenarios pass.
2. `vfu-ring ring --ringee qemu-nvme,sq=free --count 1 --write value=5`: the controller raises
   `NVME_AEN=0x010000` (watch `udevadm monitor --kernel --property`; clear with
   `nvme error-log` between runs). A CPU write (`--ringer cpu`) gives the same event.
3. Ringer writes to the emulated NIC's doorbell BAR increase `uar_writes` in
   `/run/ernic-stats/<nic>.stats` by the number sent.
4. MFlashKV `direct_write` / `direct_read` round trip and the RDMA write and read across the two
   guests. The working setup is recorded in `~/.cache/mflashkv-vm-test/README.txt` on snoc-think.

One known hazard: the rig's `poll-mmio` case (the ringer writing while the guest polls it over
MMIO) did not return within 30 s on the tested build. That is the documented single-socket
deadlock; a synchronous `vfu_mmio_write()` from a device thread is exposed to it.
