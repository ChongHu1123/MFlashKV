# HIP backend working notes

Fork-only material for the AMD HIP work. None of it is intended for upstream. Written
2026-12-08.

## Branches

| Branch | Tip | Contents |
| --- | --- | --- |
| `for-upstream/feat/hip-rdma` | `01dc090` | PR 1: `mflashkv::hip` over rocm-xio rdma-ep |
| `for-upstream/feat/hip-nvme-direct` | `f3a233b` | PR 2, stacked on PR 1: `mflashkv::hip::direct`, `direct_bench`, target local queues |
| `notes/hip-backend` | this branch | These notes |

Both PRs were built and tested against rocm-xio
`45930de592b1a2a742ea42dcc0e108a1e7a61976`.

## Files here

| File | For | What it is |
| --- | --- | --- |
| `pr1-hip-rdma.md` | upstream reviewers | Proposed title and description for PR 1 |
| `pr2-hip-nvme-direct.md` | upstream reviewers | Proposed title and description for PR 2 |
| `rocjitsu-issue-note.md` | rocjitsu maintainers | Two rocjitsu problems found in the VM tests |
| `rocjitsu-branch-note.md` | rocjitsu agent | The change needed on a rocjitsu branch |
| `qemu-branch-note.md` | QEMU agent | Which QEMU fork commits the VM tests depended on |
| `rocm-xio-issues-note.md` | rocm-xio maintainers | Five rocm-xio issues and three requests |
| `vm-test-setup.txt` | whoever reruns the VM tests | The working qemu-tool storage setup on snoc-think |
| `patches/` | the agents above | rocjitsu patch, QEMU diff, rocm-ernic diff |
| `../HIP_BACKEND.md` | history | The first draft's notes; predates the PR split and is out of date |

## What has been tested, and where

| Path | Real hardware (RX 9070, gfx1201, snoc-think) | Emulated (gfx1250 on rocjitsu, two QEMU guests) |
| --- | --- | --- |
| PR 1, RDMA | Build only: the host has no RDMA NIC | Write and read-back across two guests over emulated ionic NICs |
| PR 2, rocm-xio kernel module | Read, write, read-back; `direct_bench` to 1.08M IOPS | Not run |
| PR 2, target local queues | Read, write, read-back; per-QID split; recovery after `SIGKILL` | Write, read-back, two-link `direct_bench` |

## Not yet done

- No run on a physical RDMA NIC, and no run on an MI355X. Access to
  `smci355-ccs-aus-m09-09.cs-aus.dcgpu` needs the conductor CLI, which is not reachable from
  snoc-beelink or snoc-think.
- An RDMA queue and a local queue on the same target at the same time.
- Multi-block RDMA batches end to end (single-block requests only so far).
- The NIC-error gap: rocm-xio does not report NIC completion errors, so the RDMA backend cannot
  fault a link on them. See `rocm-xio-issues-note.md`, item 3.

## Things a new session should know

- The upstream target only accepts mlx5 NICs and three SSD vendor IDs. PR 2 adds the `vendors`
  parameter and an HCA lookup that works for any RDMA driver on kernels from 6.12.
- On rocjitsu, build for `--offload-arch=gfx1250-strict` and run with
  `HSA_DISABLE_GFX12_STRICT=0`.
- The emulated rocm-ernic NIC is an ionic RDMA version 1 device: rocm-xio needs
  `-DGDA_IONIC=ON -DIONIC_FW_VERSION=1`.
- Uncommitted work outside this repo, on snoc-think: the rocm-ernic change on branch
  `feat/dma-mmio-write` in `~/Projects/rocm-ernic`, and the saved copies in
  `~/.cache/mflashkv-vm-test/`.
- Stephen commits and signs; write commit messages to `/tmp/MFlashKV-commit-msg.txt` and show the
  command. No new project directories or worktrees.
