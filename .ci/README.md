# CI for the fork

This branch, `main-ci`, is upstream's `main` plus the CI in `.ci/` and `.github/`. Nothing here
is meant for upstream.

| Branch | Contents |
| --- | --- |
| `main` | Mirror of `MiniMax-AI/MFlashKV` `main` |
| `main-ci` | `main` plus this CI. Changes arrive by pull request |
| `for-upstream/*` | Work proposed upstream, each branch based on `main` and holding no CI files |

## What runs

`.github/workflows/ci.yml` resolves `.github/ci-refs.txt` (upstream's `main` and this
repository's `for-upstream/*` branches) to the commits they are at, and runs five jobs for each,
plus two jobs that do not depend on the branch.

| Job | Where | What |
| --- | --- | --- |
| `lint` | Runner | `.ci/lint.sh`: what the branch adds to upstream's `main`, and nothing upstream already holds. codespell on the added lines and on the commit messages, `git diff --check`, a `Signed-off-by` on every commit, no subject over 72 characters. clang-format on the changed lines is reported as a warning, never a failure: upstream's own files do not follow its `.clang-format`. Upstream's `main` adds nothing to itself and records a skip |
| `build` | `rocm/dev-ubuntu-24.04` 7.2.4 container | `.ci/build.sh`: the SSD target for `TRANSPORT=verbs` (in-tree RDMA headers) and `TRANSPORT=none` against Ubuntu 24.04's kernel headers; where the branch has `src/hip`, rocm-xio and the HIP library and examples for gfx942 and gfx950 |
| `guest` | A guest of qemu-tool's `storage` fleet, booted by [qemu-tool-action](https://github.com/sbates130272/qemu-tool-action) | `.ci/guest-target.sh` on the fleet's server guest (Linux 7.2, an emulated RDMA NIC, 24 QEMU NVMe controllers): build the target for that kernel, take over one controller, export a queue endpoint on the NIC, stop, unload, and check that the native driver gets the controller back with its data unchanged |
| `gpu-nvme` | The client guest of that fleet, with the device servers of [GPU jobs](#gpu-jobs) | `.ci/guest-gpu.sh nvme`: build rocm-xio and the HIP backend for the guest's emulated gfx1250, give the `TRANSPORT=none` target the guest's QEMU NVMe, and have GPU kernels write a block, read it back and run a short read benchmark on one link; then check that the native driver gets the controller back |
| `gpu-rdma` | Both guests of that fleet, same device servers | `.ci/guest-gpu.sh rdma-client` and `rdma-server` set the guests up, then `.ci/rdma-test.sh` on the runner: a GPU kernel on the client writes a block over RDMA to the `TRANSPORT=verbs` target on the server, another reads it back, and the two are compared |
| `lint-ci` | Runner, once per run | `.ci/lint-ci.sh`: the CI itself. `bash -n` and shellcheck on `.ci/*.sh`, actionlint (which also shellchecks each step's script) and yamllint on `.github/`, codespell on both, and that git can read each of `.ci/patches/` |
| `fleet` | The `storage` fleet as qemu-tool ships it, once per run | qemu-tool's own tests of the fleet (`operation: test`): NVMe-oF, NFS over RDMA and the object store. Nothing of MFlashKV's; it says whether the fleet the other jobs stand on works on the runner. Advisory: it does not fail the run, because those tests refuse to build ROCm/hipObject's `develop` at any commit but the one qemu-minimal pins, and so fail whenever that branch moves |

Each job writes a table of its steps to the run's summary and uploads its logs.

A branch whose target has no `vendors` parameter cannot take over QEMU's NVMe, so its `guest`
job records a skip and boots nothing. That is upstream's `main` and
`for-upstream/feat/hip-rdma` today; their target also does not build on Linux 7.2. The GPU jobs
skip a branch the same way when it lacks the examples or the target they run.

## GPU jobs

A GPU kernel that drives an SSD or a NIC stores to that device's doorbell register. In the
fleet the GPU, the NIC and the NVMe are three devices of one QEMU, the first two served by
rocjitsu and rocm-ernic over vfio-user, and the store gets through only with:

- a QEMU with `vfio-user-pci.x-peer-mmio` (`sbates130272/qemu`, branch
  `feat/vfio-user-peer-mmio-master`), run with `-global vfio-user-pci.x-peer-mmio=on`;
- a rocjitsu and a rocm-ernic that send a register store to another device's BAR as
  `VFIO_USER_DMA_WRITE` (`ROCm/rocm-systems` branch
  `users/stebates/rocjitsu-peer-register-store`, `ROCm/rocm-ernic` branch
  `users/stebates/dma-register-store-by-message`).

The storage fleet does not pin those yet, so the workflow names them itself, in `QEMU_IMAGE`,
`ROCJITSU_IMAGE` and `ERNIC_IMAGE`. **While any of the three contains `PLACEHOLDER`, `gpu-nvme`
and `gpu-rdma` are skipped** and the run's summary says so. To turn them on, set all three to
images of one build (qemu-tool refuses a fleet whose three tags do not share a build stamp),
by tag or by `tag@sha256:digest`. To try a set without committing it:

```sh
gh workflow run ci.yml --ref main-ci -f qemu-image=... -f rocjitsu-image=... -f ernic-image=...
```

The jobs layer five elements on the `storage` flavor: the three image references,
`vm-nvme-vram: false` (the client's NVMe is a plain QEMU device, reached through x-peer-mmio),
and the `-global` above in `vm-qemu-args`.

Things the guest side works around, all in `.ci/guest-gpu.sh`:

- rocm-xio at `ROCM_XIO_REF` does not run on gfx1250 as it is; `.ci/patches/rocm-xio-gfx1250.patch`
  is applied to it. Drop the patch when rocm-xio no longer needs it.
- Code is built for `gfx1250-strict` and run with `HSA_DISABLE_GFX12_STRICT=0`, which is what
  the emulated GPU's stepping needs.
- The emulated NIC is an ionic RDMA device, version 1 firmware. rocm-xio is built with that
  provider alone, and the examples run against rocm-xio's own build of rdma-core, whose ionic
  provider has the direct-verbs entry points.

**One link at a time.** QEMU's vfio-user client has no second socket for server-to-client
commands (nutanix/libvfio-user#279), so a doorbell store and a command from QEMU can cross on
the one socket, which ends the GPU's session. Two GPU kernels ringing doorbells concurrently
lose it within seconds; one is reliable. The benchmark therefore runs one link (`BENCH_LINKS`),
and each GPU job ends with `.ci/collisions.sh`, which fails the job if the GPU or NIC servers
logged the signs of a collision.

## When it runs

- **Nightly**, if the repository variable `CI_NIGHTLY_ENABLED` is `true`. GitHub runs schedules
  from the default branch only, so `main-ci` has to be the fork's default branch.
- **By hand**: `gh workflow run ci.yml --ref main-ci`.
- **On a pull request into `main-ci`** that touches `.ci/` or `.github/`.

A push to a `for-upstream/*` branch starts nothing, because those branches do not hold the
workflow file.

## Not covered

- **GPU I/O, until the three images are named.** With the placeholders in place no job runs a
  HIP kernel: the `build` job compiles the initiators and the `guest` job stops at the target's
  endpoint.
- **Concurrent links, queues or data in GPU memory, and real hardware.** The GPU jobs run one
  link, with queues and data in host memory, on emulated devices; gfx942 and gfx950 are built
  but never run.
- **CUDA, Ascend and the OFED build of the target.**

## Pins

`ROCM_XIO_REF`, `QEMU_MINIMAL_REF`, `QEMU_IMAGE`, `ROCJITSU_IMAGE` and `ERNIC_IMAGE` in the
workflow, the container digest, the linters by version (actionlint also by checksum), and the
actions by commit. `.github/dependabot.yml` proposes updates of the actions, weekly, as pull
requests into `main-ci`; Dependabot reads that file from the default branch only. The fleet's other images are the ones
qemu-tool's `storage` flavor pins.
