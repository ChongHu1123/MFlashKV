# Split issue and finish for a graph replay

This is a single-process, single-owner research example for an already
provisioned read-only link. It calls the existing submit_batches and
finish_batches API. The window is fixed at four rows of 192 immutable
4 KiB pages. Each replay submits the compacted miss list, joins the
producer before finishing, checks per-page status, and commits the
results into a contiguous uint8 mirror. The stream must drain before
the caller closes the queue or releases outputs. Discard a failed run
and terminate that worker. Never retry an ambiguous open or close in
the same process.

Build the optional shared library from the repository root with a
matching, prebuilt XIO checkout and the ROCm HIP toolchain.

```sh
make -C src/hip -f ../../examples/hip/window/window.mk window \
  ARCH=gfx950 DEPTH=1024 XIO="$XIO" BUILD="$PWD/build/window"
```

The default library accepts only shadow mode (`FIRST=0`). Put the
library at /poc/libgraph.so inside an isolated worker with one visible
GPU and a fresh private /out. The Python adapter requires ROCm PyTorch
and the companion MoRI MFlashWindow provider. Pass `Queue().bind` as a
single layer's window factory. The caller owns the expected read count
and increments it for every replay, including warmups. Never share the
queue across layers or concurrent graph replays. Do not disable Python
assertions. No native driver setup or storage allocation is included.

Real reads additionally require a trusted controller owner and a private
site header selected at build time via MFLASHKV_GRAPH_SITE. It must set
GRAPH_GPU_BDF (string), GRAPH_NVME_BDF (packed integer) and
GRAPH_NAMESPACE_LBAS to the validated device identities and geometry.
The owner must exclusively provision /dev/mflashkv_target with an empty
1024-entry queue 1, namespace 1, 512-byte sectors and the validated
immutable 1 GiB range. FIRST is the first 4 KiB block. Never point it at
an arbitrary filesystem extent. The controller owner must prevent writes,
relocation, reuse and other clients for the entire worker lifetime.

Use synthetic data only. An explicit EXPORT_SYNTHETIC_SEED=1 in shadow
mode writes a private seed.bin and map.json. The owner must supply those
same files and a device_map.json of 768 unique range-relative block indices
under a read-only /seed for real replay. The caller must independently
validate the mapping and contents. This sample never provisions a disk.

The optional controlled.bench(queue, session) helper expects a compatible
graph session with reset, prefetch, state, ticket, pending and window. It
compares a calibrated GEMM baseline with immediate, delayed and at-use
finish. The wait is the joined minus demand timestamp. The device can
execute other work between issue and finish, but finish itself can poll.
Its timings are specific to the workload, queue, page layout and device.
