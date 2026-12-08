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
repository's `for-upstream/*` branches) to the commits they are at, and runs two jobs for each.

| Job | Where | What |
| --- | --- | --- |
| `build` | `rocm/dev-ubuntu-24.04` 7.2.4 container | `.ci/build.sh`: the SSD target for `TRANSPORT=verbs` (in-tree RDMA headers) and `TRANSPORT=none` against Ubuntu 24.04's kernel headers; where the branch has `src/hip`, rocm-xio and the HIP library and examples for gfx942 and gfx950 |
| `guest` | A guest of qemu-tool's `storage` fleet, booted by [qemu-tool-action](https://github.com/sbates130272/qemu-tool-action) | `.ci/guest-target.sh` on the fleet's server guest (Linux 7.2, an emulated RDMA NIC, 24 QEMU NVMe controllers): build the target for that kernel, take over one controller, export a queue endpoint on the NIC, stop, unload, and check that the native driver gets the controller back with its data unchanged |

Each job writes a table of its steps to the run's summary and uploads its logs.

A branch whose target has no `vendors` parameter cannot take over QEMU's NVMe, so its `guest`
job records a skip and boots nothing. That is upstream's `main` and
`for-upstream/feat/hip-rdma` today; their target also does not build on Linux 7.2.

## When it runs

- **Nightly**, if the repository variable `CI_NIGHTLY_ENABLED` is `true`. GitHub runs schedules
  from the default branch only, so `main-ci` has to be the fork's default branch.
- **By hand**: `gh workflow run ci.yml --ref main-ci`.
- **On a pull request into `main-ci`** that touches `.ci/` or `.github/`.

A push to a `for-upstream/*` branch starts nothing, because those branches do not hold the
workflow file.

## Not covered

- **GPU I/O.** No job runs a HIP kernel, so neither initiator is exercised: the `build` job
  compiles them and the `guest` job stops at the target's endpoint. The storage fleet's client
  guest has an emulated gfx1250 GPU, but the device-server images the fleet pins cannot deliver
  a GPU store to another device's register (a NIC or NVMe doorbell), and rocm-xio `main` needs
  local changes to run on gfx1250.
- **CUDA, Ascend and the OFED build of the target.**

## Pins

`ROCM_XIO_REF` and `QEMU_MINIMAL_REF` in the workflow, the container digest, and the actions by
commit. The fleet's own images are the ones qemu-tool's `storage` flavor pins.
