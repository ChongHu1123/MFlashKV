# HIP random 4 KiB read latency

This benchmark replays randomized, disjoint source pages into independently
scattered GPU slots. It uses one GPU, one SSD, one MFlashKV link and one
outstanding batch. Direct and RDMA share the same workload and validation code.
Use the same plan and fixture for both. See [Direct sliding](sliding.md)
for continuous queue refill and same-offset fio replay.

## Build

Use a Linux ROCm host with the HIP compiler, Python 3 and pciutils. The original
MI300X runs used ROCm 7.2.1, Linux 6.8.0-38-generic, rocm-xio
[ba392e9f](https://github.com/ROCm/rocm-xio/tree/ba392e9f479dbdc31033e97fc9cfff8683f4ed19)
and the MFlashKV HIP transport snapshots
[c273b93](https://github.com/sbates130272/MFlashKV/commit/c273b939d5b79d62d0210ffc3f998cbd43ca2c17)
and
[01dc090](https://github.com/sbates130272/MFlashKV/commit/01dc09053c2871dd978ed0c5c57ec7aa2c39896e).
The RDMA implementation is the same in both snapshots. For new builds, use
the revision in [rocm-xio.rev](rocm-xio.rev). It includes the
[fine-grained device SQ/CQ allocation](https://github.com/ROCm/rocm-xio/pull/233)
used by the XIO local NVMe path and the
[enqueue change](https://github.com/ROCm/rocm-xio/pull/256). The Direct batch
path still synchronizes the lanes and rings the doorbell with a system fence.
To reproduce the previous build, substitute
`3869a9f459db85c99a3a573545b77b1b3465704d` for the revision below, including
when building the XIO library. Rebuild both projects and record both commits,
the architecture and providers. These revisions differ by more than #256.

From the MFlashKV root, using a dedicated rocm-xio checkout at the pinned
revision and with its build prerequisites installed:

```sh
export PATH=/opt/rocm/bin:$PATH
export XIO=/path/to/rocm-xio
git -C "$XIO" fetch https://github.com/ROCm/rocm-xio.git "$(cat examples/hip/rocm-xio.rev)"
git -C "$XIO" switch --detach FETCH_HEAD
bash "$XIO/scripts/build/fetch-nvme-headers.sh" "$XIO/src/include/external/nvme"
cmake -S "$XIO" -B "$XIO/build" -DCMAKE_BUILD_TYPE=Release \
  -DOFFLOAD_ARCH=gfx942 -DBUILD_TESTING=OFF -DBUILD_CLIENTS=OFF \
  -DGDA_MLX5=ON -DGDA_BNXT=OFF -DGDA_IONIC=OFF -DGDA_ERNIC=OFF \
  -DCMAKE_PREFIX_PATH=/opt/rocm
cmake --build "$XIO/build" --target rocm-xio -j2
make hip XIO="$XIO" ARCH=gfx942 DEPTH=256
export BIN="$PWD/build/hip/gfx942/d256"
export UTIL="$PWD/examples/hip/latency.py"
```

Use the architecture and provider for your machine. The HIP Makefile imports
provider definitions from the XIO CMake cache, so the two builds must agree.
The XIO RDMA endpoint also needs the provider and libibverbs shared libraries
on the runtime loader path, including the unversioned libibverbs.so name.

## Prepare the workload and record hardware

```sh
umask 077
work=$(mktemp -d)
python3 "$UTIL" fixture "$work/fixture.bin" --pages 256
python3 "$UTIL" plan "$work/plans.txt"
sha256sum "$work/fixture.bin" "$work/plans.txt" > "$work/inputs.sha256"

# Capture before any controller takeover. On two hosts, collect one inventory per host.
python3 "$UTIL" inventory --nvme nvme0 --xio "$XIO" > "$work/storage-inventory.txt"
python3 "$UTIL" inventory --xio "$XIO" > "$work/initiator-inventory.txt"
"$BIN/direct_latency_bench" --clock-check 0 > "$work/clock-check.csv"
```

Replace `nvme0` with the actual controller name. The inventory captures PCIe
BDFs, tree, link speed and width, NUMA information, drive model and firmware.
The benchmark prints the BDF of the HIP device used. For RDMA, record the HCA
BDFs, link speed, RoCE GID, MTU and whether the path is same-host or cross-host.

Install the fixture into a known 4 KiB-aligned region on an allocated test SSD
using your site's device preparation workflow. Independently read back and
hash the whole region before running. Keep the same range and mapping for all
arms. The benchmark accepts the first *absolute* 4 KiB namespace block, even
on SSDs with 512 B LBAs. The initiator's fixture file supplies reference bytes.
See the [target setup guide](../../target/README.md) for exclusive controller
setup, driver restoration and endpoint handling. While the native driver
still exposes the test namespace, verify the installed region from the SSD:

```sh
# Set NS_DEVICE to the test namespace and FIRST to its first fixture block.
fixture_pages=$(($(stat -c %s "$work/fixture.bin") / 4096))
dd if="$NS_DEVICE" of="$work/readback.bin" iflag=direct bs=4096 \
  skip="$FIRST" count="$fixture_pages" status=none
cmp "$work/fixture.bin" "$work/readback.bin"
```

The default plan uses two seeds, six batch sizes (1, 8, 32, 64, 150, 256),
30 warmups and 200 formal repetitions per seed and size. All modes initialize
the GPU launch path with an untimed empty batch before replay. Negative repetitions
are warmups. This default repeatedly reads a 1 MiB window, so SSD cache
behavior can affect the result. To measure 512 unique pages in a batch, prepare and verify a
larger region and pass matching values of `--source-pages` and `--pages`.
Archive the exact plan with the samples. The historical generator carries the
batch-size order between seeds, so the complete seed list and its order matter.
At queue depth 256, 255 reads fit in the first wave and a batch of 256
requires a second wave. Include 255 and 256 to diagnose that boundary.

## Paired 2 MiB and 64 MiB reads

Use this profile to measure how SSD address distribution changes batch latency.
It fixes the payload at 512 candidate pages (2 MiB). Both plans use the same
64 MiB reference, source IDs, batch order, destination slots and cross-batch
reuse. Only the source block offsets differ.

```sh
umask 077
work=$(mktemp -d)
python3 "$UTIL" paired "$work/pair"
cd "$work/pair"
sha256sum compact.txt spread.txt fixture.bin
```

The command creates a new directory and writes regular files only.
Use the same Python version for regenerating a historical plan.
`manifest.json` contains the hashes and the mapping in **4 KiB block units**.

| Plan | Relative block for candidate i, 0 through 511 |
| --- | --- |
| `compact.txt` | i, within the first 2 MiB |
| `spread.txt` | `i + 512 * region[i]`, across 32 regions of 2 MiB each |

The spread map assigns one page to each 128 KiB bin. Each group of 32 IDs
uses a shuffled permutation of the 32 regions. The first and last pages
anchor the full span. Each region receives 16 pages, and 16 addresses are
shared by both plans. The default layout seed is 20261214. Use
`--layout-seed` to repeat with another permutation. The two copies of each
candidate have identical bytes, so preserve the plan as evidence of address
selection. Payload validation alone cannot distinguish those two copies.

For a separate address check, generate a fresh fixture with
`python3 "$UTIL" paired "$work/tagged" --address-tags`. The first four bytes
of each page encode its little-endian page number relative to the start of
the fixture. A misdirected read of the companion copy will now fail both
the consumer and full-page checks whenever the addresses differ. The
plans are unchanged. Use the tagged fixture for both preparation and
verification, keep its manifest, and report these runs separately from
the equal-payload comparison.

The request generator resets the size order to 1, 64, 150 at each seed
(3351 and 6789), shuffles the sizes each repetition, and moves all warmups
to the front without reordering within either group. Each batch samples
distinct IDs. The default 30 warmups and 300 measured repetitions per seed
and size give 1,980 batches, including 600 measured batches per size and
141,900 total page reads per plan. The older `plan` command retains its
original seed ordering.

### Verify the placement and run

Use the preparation and readback procedure above for the **entire** 64 MiB
fixture. Select a fully written, contiguous, exclusively allocated interval
for each base. For a file-backed fixture, check the underlying namespace
mapping and reject holes, unwritten extents and discontinuities. A file offset
alone is insufficient. Verify the mapping again before replay. On a namespace
with 512-byte sectors, divide an aligned starting LBA by 8 to get `FIRST`.
Keep both layouts at the same base within each pair. Use only a provisioned
target queue or a verified free native-driver queue.

For a direct run, set `DEVICE`, `QID`, `FIRST` and a fresh run directory.
Example in Bash, with `BIN` and `UTIL` set to absolute paths as above:

```bash
set -euo pipefail
pair="$work/pair"
arm=spread                      # compact for its companion run
run="$work/site01-round01-$arm"
mkdir "$run"
cp "$pair/$arm.txt" "$run/plan.txt"
(
  cd "$run"
  "$BIN/direct_latency_bench" 0 "$DEVICE" "$QID" 256 1 "$FIRST" \
    "$pair/fixture.bin" plan.txt submit >run.log 2>run.err
  python3 "$UTIL" summarize plan.txt samples.csv --floor >summary.csv
)
```

Confirm process success, `PASS`, controller counters and queue release after
each run. Keep the logs, input hashes, mapping, first block, QID and software
revisions with the samples. Verify the region independently after the run
and restore the original device state.

For a multi-site comparison, choose eight non-overlapping, verified bases
before timing. Run four rounds, reversing the order within every pair each
round. Start half the sites with each arm and rotate the site order. Keep GPU,
SSD, CPU affinity, queue owner, depth, runtime and warmup policy fixed. For a
second backend, replay the same absolute block and slot sequences. Preserve
per-site and per-round results, then pool the samples within **one** backend,
layout and timing mode. For example, after collecting all spread runs:

```bash
python3 "$UTIL" summarize "$pair/spread.txt" \
  "$work"/site*-round*-spread/samples.csv --floor >"$work/spread-summary.csv"
```

Each CSV must be complete, including warmups. Save the plan as `plan.txt`
beside each CSV before running the benchmark. The summary checks this file
against the reference plan byte for byte. For one legacy CSV with a missing
archive, `--allow-unarchived` prints a warning and checks only batch keys.
These keys are identical for compact and spread. Exclude these unverified
runs from layout comparisons. The flag cannot override a mismatch or skip
verification when pooling runs. Check that all expected sites and rounds
are present (32 runs give 19,200 measured batches per size). The tool pools
the measured samples before computing percentiles. Compare per-site changes
alongside the pooled result. A change in namespace address distribution does
not reveal the controller's internal flash placement.

Run the CPU-only workload and summarizer tests from the repository root with
`python3 examples/hip/test_latency.py`.

## Run each arm from a private directory

On the SSD host, use the existing target workflow to provision QID 1 at depth
256. For native-driver direct mode, use the rocm-xio device setup and an
explicit, available QID. See the [native-driver setup](../../README.md#hip-with-a-local-ssd).
For local target direct mode, use
`/dev/mflashkv_target`. The benchmark submits reads. Set `FIRST` to the verified
start block and adjust queue ID, depth and NSID to the reserved geometry.
A successful direct run releases the local QID, so the second mode can take
the same QID again.

```sh
mkdir "$work/direct-eager" "$work/direct-prequeued"
for timing in eager prequeued; do
  (
    cd "$work/direct-$timing" &&
    cp "$work/plans.txt" plan.txt &&
    "$BIN/direct_latency_bench" 0 /dev/mflashkv_target 1 256 1 "$FIRST" \
      "$work/fixture.bin" plan.txt "$timing" > run.log 2> >(tee run.err >&2) &&
    python3 "$UTIL" summarize "$work/plans.txt" samples.csv > summary.csv
  ) || exit
done
```

For RDMA, export a fresh target endpoint for each run. Match target and
initiator READ credits (8 below). In a private run directory on the initiator:

```sh
cp "$work/plans.txt" plan.txt &&
"$BIN/rdma_latency_bench" 0 "$INITIATOR_HCA" 1 256 1 "$FIRST" \
  "$work/fixture.bin" plan.txt prequeued "$TARGET_ENDPOINT" 8 > run.log 2> >(tee run.err >&2)
```

While the initiator waits, transfer its `peer.bin` to the SSD host, run
`target/target_ctl connect 0 1 /path/to/peer.bin` there, then press Enter on
the initiator. Summarize with the same command as above. Repeat with a fresh
connection and directory for eager mode. Endpoint files contain live access
keys. Keep them private and exclude them when sharing results. Close each
target session after its initiator exits. After a controller takeover, return
it to its native driver and verify the device and the region according to the
target procedure.

Retain inventory, clock check, input hashes, run log and `samples.csv`. A
successful process publishes the CSV and prints `PASS`. Each row checks per-request NVMe status,
byte-exact GPU destination, untouched slots, guard pages, NVMe page count and
SQ wave count. The RDMA arm also checks payload READ count. For hardware
verification, record SSD read counters before and after each arm and NIC port
counters for the RDMA arm.

## Timing

| Field or mode | Timing interval |
| --- | --- |
| `submit` / `cpu_submit_us` | Synchronize uploads, then time host submit through finish and stream synchronization with a monotonic clock. No HIP events are inserted in this interval. GPU timing fields and `cpu_ready_us` are empty. |
| `gpu_batch_us` | HIP event before issue to event after finish, on the same GPU stream. Includes scheduling, the event between the kernels, and subsequent NVMe waves. |
| `gpu_issue_us` | Same start event to the event after the first issue kernel. |
| `cpu_ready_us` | Host monotonic clock from building request descriptors through stream synchronization. Includes descriptor upload and CPU submission. Reported in eager mode. |
| `eager` | Replays the original host enqueue sequence. A host enqueue gap can contribute to the HIP event interval. |
| `prequeued` | An untimed device delay precedes the start event. After enqueueing the whole timed interval the host checks that the gate event is still pending. A missed gate fails the run. The delay may change GPU power, scheduling and SSD idle state. |

HIP events return milliseconds, multiplied by 1,000 for the CSV. The
standalone clock check reports HIP event time, device wall-clock ticks
converted using the reported kHz, and CPU monotonic time for the same delay
probe. Compare scales across durations. Launch, event and synchronization
overheads can affect shorter probes. The clock check needs a GPU.

Compare timing modes with the same GPU, SSD and plan. Alternate run order and
record SSD working-set size and warmup policy. GPU finish includes polling,
transport and payload transfer. SSD service time and attention consumer wait
require dedicated measurements. Verification and copy-back are outside both
timed intervals. The summary requires a sample for every plan row, excludes
warmups and reports linear-interpolation P50/P99 by default.

### Direct reads with a dependent GPU consumer

Use the same verified fixture, range and plan as for `submit`. In a fresh
directory per run, replace the timing argument with one of these Direct-only
modes and summarize each mode separately with `latency.py summarize ... --floor`.

| Mode | Work submitted to the GPU |
| --- | --- |
| `host-gated` | Issue and finish the reads. The host synchronizes the stream before launching the consumer. |
| `stream` | Queue issue, finish and consumption in order on one nonblocking stream. |
| `graph` | Capture that stream sequence once and replay it with one HIP graph launch per batch. Capture and instantiation happen before the first sample. |

The [consumer](read_chain.hpp) checks the status of each request and copies
one 32-bit word from each successful page to a GPU buffer. The host checks
these words against the fixture after timing. Before each timed launch,
including graph replay, the stream resets the timestamps and fills each
consumer slot with the bitwise complement of its expected word. A skipped
write cannot pass by reusing a previous sample. The host still verifies every page,
guard slot, completion and queue counter. This small probe measures data
availability for a dependent kernel. A model's attention work will have a
different cost.

| Field | Clock and interval |
| --- | --- |
| `gpu_ready_us` | GPU wall clock from a marker ahead of issue to a marker after finish. |
| `gpu_consumed_us` | Same GPU start through the last sampled load and a block barrier. Includes any gap before the consumer starts. |
| `cpu_observed_us` | Host monotonic time after uploads, from just before enqueue to return from synchronization after consumption. |

GPU intervals exclude delays before the first marker executes. Host
observation includes launch and scheduling delays, including time after the
GPU finishes. Keep `submit` as the uninstrumented host timer. The probes
add kernels, so their CPU times include extra work.

For prefetch, keep the read and its dependent work on the same stream, or
use an event and a device-side wait on the consuming stream. Pre-enqueue
the consumer before the host does any blocking work. Graph replay still
needs a host launch. Keep the stream, descriptor addresses, device count,
registered slots and link alive, and reuse each only after its last consumer.
Update request contents and the count before replay. Preserve a status check
before using any returned page. The benchmark waits at the end for validation.


## Comparing benchmark runs

Choose the timer for the question being measured.

| Comparison | Timing and workload |
| --- | --- |
| GPU enqueue timing | Run `eager` and `prequeued` with the same plan. Compare `gpu_batch_us` and `gpu_issue_us`. The `prequeued` mode adds a 4 ms delay before the start event. This can change GPU state and the idle time seen by the SSD and NIC. For an enqueue-only comparison, use a common batch cadence, log the realized gap between batches, and repeat with the mode order reversed. |
| Host submit-to-ready latency | Use `submit` to time with `steady_clock` from completion of descriptor upload, immediately before submit, through HIP stream synchronization. Submit and finish back to back with the GPU timing markers omitted. Use the same LBA range and destination layout for a paired comparison. `cpu_ready_us` starts earlier, at descriptor construction. |
| Upstream direct throughput | Use [direct_bench](direct_bench.cc) on an assigned test configuration to reproduce [PR #9](https://github.com/MiniMax-AI/MFlashKV/pull/9). It times host submit-to-ready and reports IOPS and round latency. It samples its exported block range and writes reads into consecutive GPU slots. Record the queue owner, QID, depth, links, SSD load and GPU-to-SSD PCIe path. |
| Sustained throughput | Use a separate time-based run, and report duration, in-flight batches per stream, IOPS and bandwidth. Community reports include both host and GPU batch percentiles and use a separate timed throughput run. [RoCE example](https://github.com/MiniMax-AI/MFlashKV/pull/11#issuecomment-7574033056) · [Local NVMe example](https://github.com/MiniMax-AI/MFlashKV/pull/21#issuecomment-7580980251) |

For new latency comparisons, warm the launch path and run all planned warmup
batches before formal sampling. Use the same warmup and measurement counts in
both arms. Retain the warmups and compare the first and last halves of each
seed's measured samples for drift. Use the archived row order when reproducing
a historical run. For a new comparison, create a shared warmup-first plan:

```sh
awk '$2 < 0' "$work/plans.txt" > "$work/plans-warmup-first.txt"
awk '$2 >= 0' "$work/plans.txt" >> "$work/plans-warmup-first.txt"
sha256sum "$work/plans-warmup-first.txt"
```

Use that plan for both benchmark arms and for the summary.

Report the percentile method alongside results. The default uses linear
interpolation. Pass `--floor` for P50, P95 and P99 at sorted zero-based
index `floor(q * (N - 1))`. For `submit`, the same option reports
`timed_iops` as measured page commands divided by the sum of measured
seconds. This excludes validation and inter-batch gaps. Use a separate
sustained run for throughput. For GPU event comparisons, retain the
corresponding timing mode and its warmup policy.
