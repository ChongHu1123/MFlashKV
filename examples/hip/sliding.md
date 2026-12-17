# Direct sliding 4 KiB reads

This standalone HIP benchmark measures continuous queue refill. The existing
[latency benchmark](latency.md) measures whole batches. Neither its batch API
nor its graph or consumer path is used here. This is an independent workload,
not a reproduction of an unpublished direct_latency binary.

Build as in [latency.md](latency.md). Use a dedicated MFlashKV target queue
with BAR0, NSID 1, 512-byte LBAs and 256 entries. One GPU thread owns both
rings. It drains the ready CQ prefix, replenishes credits up to QD and uses
one system-fenced doorbell per nonempty group on each ring. It actively
polls. Do not share the link. When waiting for a CQE, the kernel samples
a five-second run deadline every 4096 scans. This is a stall guard, not a
hard wall-time bound. On any error discard the trace and close the entire
link. Queue cursors are committed only after successful drain. Never resume
a partially advanced queue. If close fails, stop the target and confirm DMA
is quiescent before reusing the device.

Use only a reserved, initialized, contiguous 1 GiB region. FIRST is its
absolute first 4 KiB block. REF is an independent local copy of the exact
bytes in physical order. Confirm the mapping and device ownership before
each run. Never replay an old mapping after its file has been removed.
Run each combination in a fresh private directory.

```sh
# BIN and EX are absolute paths to the build and examples/hip directories.
# This invocation assumes the authorized target is already active.
"$BIN/direct_sliding" 0 /dev/mflashkv_target 1 "$FIRST" 64 42 "$REF"
python3 "$EX/sliding.py" sliding.csv "$FIRST"
```

Run QD 1, 16 and 64 with seeds 42–44, optionally 45–46 at QD 64.
Each seed selects 4 × QD warmup and 8192 measured pages uniformly with
replacement (mt19937_64, uniform_int_distribution). Each read has a unique
registered destination, even for repeated blocks. The benchmark checks
completion ID, status, timing and all 4096 bytes of every read before
publishing the trace. The Python tool validates the trace and reports

- P50/P99 from immediately after enqueue (before the grouped SQ doorbell)
  to the first observation of the corresponding CQE, in microseconds.
  Use index floor(p × (N−1)) in sorted order.
- kIOPS from the first measured SQ timestamp through the last measured
  completion, including the drain. Warmup is excluded by submission index.
- Mean gap between measured SQ timestamps, mean observed outstanding
  requests (sum of measured latencies divided by that window), mean time
  around enqueue, and commands per doorbell including warmup.

## Same-offset fio 3.38 replay

Return the controller to Linux first. Reconfirm that DEV is the same
namespace and the reserved physical range is unchanged and offline. The
generated read-only iolog includes the warmup and has no trailing close.
The commands below use bash. Run each case in a fresh directory and keep
the original trace. For the default case leave extra empty.

```sh
python3 "$EX/sliding.py" "$TRACE" "$FIRST" --fio "$DEV" ops > summary.json
qd=$(python3 -c 'import json; print(json.load(open("summary.json"))["qd"])')
extra=()
# For batched submission use the following instead
# extra=(--iodepth_batch_submit=8 --iodepth_batch_complete_min=1 --iodepth_batch_complete_max=8)
fio --readonly --name=sliding --ioengine=io_uring --direct=1 --numjobs=1 \
    --rw=read --bs=4096 --iodepth="$qd" --replay_no_stall=1 --read_iolog=ops \
    --allow_file_create=0 --number_ios="$((8192 + 4 * qd))" "${extra[@]}" \
    --write_lat_log=sample --log_offset=1 --log_avg_msec=0 --output-format=json --output=job.json
```

Require zero job errors, short reads, drops, writes and trims. Check the read
count and bytes against total and io_bytes, slat offsets in submission order
and clat offsets as a multiset. Repeat without tracing to quantify logging
cost. fio read.iops includes warmup, fill and drain. Its clat_ns percentiles
are completion latency buckets and have different boundaries from GPU ticks.
