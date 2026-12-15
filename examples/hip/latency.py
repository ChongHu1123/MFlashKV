#!/usr/bin/env python3
"""Generate paired latency workloads, summarize samples, and record test hardware."""

import argparse
from collections import Counter, defaultdict
import csv
import hashlib
import json
import math
from pathlib import Path
import random
import re
import statistics
import struct
import subprocess
import sys


def batches(sizes, seeds, warmup, samples, population, *, reset_sizes=False):
    initial = list(sizes)
    sizes = initial.copy()
    for seed in seeds:
        rng = random.Random(seed)
        # Preserve the RNG sequence of the original paired sweep.
        order = list(range(12))
        if reset_sizes:
            sizes = initial.copy()
        for rep in range(-warmup, samples):
            rng.shuffle(sizes)
            for n in sizes:
                src = rng.sample(range(population), n)
                dst = rng.sample(range(2 * n), n)
                rng.shuffle(order)
                yield seed, rep, src, dst


def generate(args):
    if not 1 <= max(args.pages) <= args.source_pages <= 65536 or min(args.pages) < 1:
        raise ValueError("require 1 <= batch pages <= source pages <= 65536")
    if len(set(args.pages)) != len(args.pages) or len(set(args.seeds)) != len(args.seeds):
        raise ValueError("batch sizes and seeds must be unique")
    if args.warmup < 0 or args.samples < 1:
        raise ValueError("require nonnegative warmups and positive sample count")
    with args.output.open("x", encoding="ascii", newline="\n") as out:
        for seed, rep, src, dst in batches(args.pages, args.seeds, args.warmup, args.samples, args.source_pages):
            print(seed, rep, len(src), *src, *dst, file=out)
    print(hashlib.sha256(args.output.read_bytes()).hexdigest(), args.output, file=sys.stderr)


def dispersed_offsets(seed):
    # Preserve each ID's offset within a 2 MiB region. Assign one page per
    # 128 KiB bin, covering both endpoints without a fixed 128 KiB stride.
    rng = random.Random(seed)
    offsets = []
    for group in range(16):
        regions = list(range(32))
        rng.shuffle(regions)
        if group in (0, 15):
            end = 0 if group == 0 else 31
            j = regions.index(end)
            regions[j], regions[end] = regions[end], regions[j]
        offsets.extend(512 * region + 32 * group + i for i, region in enumerate(regions))
    return offsets


def candidate_bytes(page):
    # SplitMix64 on (one-based page ID, word index), shared by both placements.
    mask = (1 << 64) - 1
    words = []
    for word in range(512):
        x = (((page + 1) << 32) | word) + 0x9e3779b97f4a7c15
        x = ((x ^ (x >> 30)) * 0xbf58476d1ce4e5b9) & mask
        x = ((x ^ (x >> 27)) * 0x94d049bb133111eb) & mask
        words.append(x ^ (x >> 31))
    return struct.pack("<512Q", *words)


def paired(args):
    if args.warmup < 0 or args.samples < 1:
        raise ValueError("require nonnegative warmups and positive sample count")
    work = args.directory
    work.mkdir(mode=0o700)
    spread = dispersed_offsets(args.layout_seed)
    pages = [1, 64, 150]
    seeds = [3351, 6789]
    rows = list(batches(pages, seeds, args.warmup, args.samples, 512, reset_sizes=True))
    rows.sort(key=lambda row: row[1] >= 0)  # Stable warmup-first partition across seeds.
    for name, mapping in (("compact", range(512)), ("spread", spread)):
        with (work / (name + ".txt")).open("x", encoding="ascii", newline="\n") as out:
            for seed, rep, src, dst in rows:
                print(seed, rep, len(src), *(mapping[i] for i in src), *dst, file=out)

    # A single, fully initialized 64 MiB reference. The 16 shared locations
    # hold the same ID in both maps. Unused pages get distinct filler bytes.
    data = [candidate_bytes(i) for i in range(512)]
    selected = set(spread)
    with (work / "fixture.bin").open("xb") as out:
        for page in range(16384):
            if page < 512 or page in selected:
                payload = data[page % 512]
            else:
                payload = hashlib.shake_256(struct.pack("<I", page)).digest(4096)
            if args.address_tags:
                payload = struct.pack("<I", page) + payload[4:]
            out.write(payload)

    files = ("compact.txt", "spread.txt", "fixture.bin")
    manifest = dict(page_bytes=4096, candidates=512, window_pages=16384, pages=pages,
                    seeds=seeds, layout_seed=args.layout_seed, spread_offsets=spread,
                    warmup=args.warmup, samples=args.samples, address_tags=args.address_tags,
                    sha256={name: hashlib.sha256((work / name).read_bytes()).hexdigest() for name in files})
    with (work / "manifest.json").open("x", encoding="ascii", newline="\n") as out:
        json.dump(manifest, out, indent=2)
        print(file=out)


def make_fixture(args):
    if not 1 <= args.pages <= 65536:
        raise ValueError("fixture must contain 1 to 65536 pages")
    # Per-line address tags and a deterministic payload catch stale/wrong-page DMA.
    with args.output.open("xb") as out:
        for page in range(args.pages):
            for line in range(64):
                tag = struct.pack("<II", page, line)
                out.write(tag + hashlib.shake_256(tag).digest(56))


def p99(values):
    if len(values) == 1:
        return values[0]
    return statistics.quantiles(values, n=100, method="inclusive")[98]


def read_samples(path, plan_keys, timing, values):
    metrics = ("gpu_batch_us", "gpu_issue_us", "cpu_ready_us")
    seen = Counter()
    with path.open(newline="") as stream:
        for row in csv.DictReader(stream):
            key = tuple(int(row[field]) for field in ("seed", "rep", "pages"))
            seen[key] += 1
            _, rep, pages = key
            mode = row.get("timing", "eager")
            timing.add(mode)
            if any(int(row[k]) for k in ("link_failures", "page_errors", "status_errors")):
                raise ValueError(f"I/O verification failed for {key}")
            if int(row["nvme_pages"]) != pages:
                raise ValueError(f"NVMe page count differs for {key}")
            submit = row.get("cpu_submit_us", "")
            probe = ("gpu_ready_us", "gpu_consumed_us", "cpu_observed_us")
            if mode in ("host-gated", "stream", "graph"):
                if any(row[m] for m in metrics) or row.get("gate_held") or submit:
                    raise ValueError(f"mixed probe and legacy timing for {key}")
                ready, consumed, observed = (float(row[m]) for m in probe)
                if not (0 < ready <= consumed < math.inf and 0 < observed < math.inf):
                    raise ValueError(f"invalid read chain timing for {key}")
                if rep >= 0:
                    for metric, value in zip(probe, (ready, consumed, observed)):
                        values[pages, metric].append(value)
                continue
            if any(row.get(m) for m in probe):
                raise ValueError(f"unexpected read chain timing for {key}")
            if mode == "submit":
                if any(row[m] for m in metrics) or row.get("gate_held") or not 0 < float(submit) < math.inf:
                    raise ValueError(f"invalid submit timing for {key}")
                if rep >= 0:
                    values[pages, "cpu_submit_us"].append(float(submit))
                continue
            if submit:
                raise ValueError(f"unexpected submit timing for {key}")
            gpu, issue = (float(row[m]) for m in metrics[:2])
            if not 0 <= issue <= gpu < math.inf:
                raise ValueError(f"invalid GPU timing for {key}")
            cpu = row["cpu_ready_us"]
            if mode == "eager":
                if not gpu <= float(cpu) < math.inf:
                    raise ValueError(f"inconsistent CPU and GPU timing for {key}")
            elif mode != "prequeued" or cpu or row.get("gate_held") != "1":
                raise ValueError(f"unverified prequeued timing for {key}")
            if rep >= 0:
                for metric, value in zip(metrics, (gpu, issue, cpu)):
                    if value != "":
                        values[pages, metric].append(float(value))
    if seen != plan_keys or len(timing) != 1 or not values:
        raise ValueError("samples do not match the complete plan or mix timing modes")


def summarize(args):
    plan_keys = Counter()
    with args.plan.open() as plan:
        for row in plan:
            seed, rep, pages = map(int, row.split()[:3])
            plan_keys[seed, rep, pages] += 1
    if not plan_keys or any(count != 1 for count in plan_keys.values()):
        raise ValueError("expected a nonempty plan with unique (seed, rep, pages) keys")

    paths = [path.resolve() for path in args.samples]
    if len(set(paths)) != len(paths):
        raise ValueError("duplicate sample file")
    reference = args.plan.read_bytes()
    timing = set()
    values = defaultdict(list)
    for path in paths:
        # Compact and spread plans have identical row keys.
        archived = path.with_name("plan.txt")
        try:
            actual = archived.read_bytes()
        except FileNotFoundError:
            if len(paths) != 1 or not args.allow_unarchived:
                raise ValueError(f"missing archived plan {archived}") from None
            print(f"warning: unverified plan for {path}, checking batch keys only", file=sys.stderr)
        else:
            if actual != reference:
                raise ValueError(f"plan differs for {path}")
        read_samples(path, plan_keys, timing, values)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    if args.floor:
        writer.writerow(("pages", "timing", "metric", "samples", "p50_us", "p95_us", "p99_us",
                         "timed_iops", "percentile"))
    else:
        writer.writerow(("pages", "timing", "metric", "samples", "p50_us", "p99_us"))
    for (pages, metric), samples in sorted(values.items()):
        prefix = (pages, next(iter(timing)), metric, len(samples))
        if args.floor:
            samples.sort()
            quantiles = [samples[q * (len(samples) - 1) // 100] for q in (50, 95, 99)]
            # Only the submit timer represents the host interval used for this IOPS measure.
            iops = round(1e6 * pages * len(samples) / math.fsum(samples)) if metric == "cpu_submit_us" else ""
            writer.writerow((*prefix, *(f"{x:.3f}" for x in quantiles), iops, "floor"))
        else:
            writer.writerow((*prefix, f"{statistics.median(samples):.3f}", f"{p99(samples):.3f}"))


def record_command(*command, required=False):
    print("\n$", *command, flush=True)
    try:
        subprocess.run(command, check=True, stderr=subprocess.STDOUT)
    except (OSError, subprocess.CalledProcessError) as exc:
        if required:
            raise
        print(f"Unavailable ({exc})")


def inventory(args):
    controllers = []
    for device in args.nvme:
        clean = Path(device).name
        match = re.fullmatch(r"(nvme\d+)(?:n\d+)?", clean)
        if not match:
            raise ValueError(f"expected an NVMe controller or namespace: {device}")
        controllers.append(Path("/sys/class/nvme") / match[1])
    devices = [(ctrl, {field: (ctrl / field).read_text().strip()
                       for field in ("model", "firmware_rev", "address")}) for ctrl in controllers]
    for ctrl, fields in devices:
        print(ctrl.name, *(f"{key}={value}" for key, value in fields.items()))
        for field in ("numa_node", "current_link_speed", "current_link_width",
                      "max_link_speed", "max_link_width"):
            path = ctrl / "device" / field
            if path.is_file():
                print(f"  {field}={path.read_text().strip()}")
    record_command("lspci", "-Dtv", required=True)
    record_command("lspci", "-Dnn", required=True)
    record_command("uname", "-sr")
    record_command("lscpu", "-e=CPU,NODE,SOCKET,CORE")
    record_command("hipcc", "--version")
    if args.xio:
        record_command("git", "-C", str(args.xio), "rev-parse", "HEAD")
        record_command("git", "-C", str(args.xio), "status", "--short")
    repo = str(Path(__file__).resolve().parent)
    record_command("git", "-C", repo, "rev-parse", "HEAD")
    record_command("git", "-C", repo, "status", "--short")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)

    plan = commands.add_parser("plan", help="generate a deterministic replay plan")
    plan.add_argument("output", type=Path)
    plan.add_argument("--source-pages", type=int, default=256)
    plan.add_argument("--pages", nargs="+", type=int, default=[1, 8, 32, 64, 150, 256])
    plan.add_argument("--seeds", nargs="+", type=int, default=[3351, 6789])
    plan.add_argument("--warmup", type=int, default=30)
    plan.add_argument("--samples", type=int, default=200, help="formal samples per seed and size")
    plan.set_defaults(run=generate)

    pair = commands.add_parser("paired", help="build matched 2 MiB and 64 MiB plans for 512 candidate pages")
    pair.add_argument("directory", type=Path, help="new directory for both plans and their shared fixture")
    pair.add_argument("--layout-seed", type=int, default=20261214)
    pair.add_argument("--address-tags", action="store_true",
                      help="tag each page with its relative block number for address verification")
    pair.add_argument("--warmup", type=int, default=30)
    pair.add_argument("--samples", type=int, default=300)
    pair.set_defaults(run=paired)

    fixture = commands.add_parser("fixture", help="generate reference bytes in a new regular file")
    fixture.add_argument("output", type=Path)
    fixture.add_argument("--pages", type=int, default=256)
    fixture.set_defaults(run=make_fixture)

    summary = commands.add_parser("summarize", help="validate and summarize complete runs")
    summary.add_argument("plan", type=Path)
    summary.add_argument("samples", type=Path, nargs="+", help="complete runs of the same plan and timing mode")
    summary.add_argument("--allow-unarchived", action="store_true",
                         help="accept one legacy run missing plan.txt with unverified addresses")
    summary.add_argument("--floor", action="store_true", help="use sorted index floor(q * (N - 1)) and include P95")
    summary.set_defaults(run=summarize)

    hardware = commands.add_parser("inventory", help="record PCIe tree and NVMe models")
    hardware.add_argument("--nvme", nargs="+", default=[], help="NVMe controllers/namespaces on this host")
    hardware.add_argument("--xio", type=Path, help="rocm-xio checkout used to build the benchmark")
    hardware.set_defaults(run=inventory)

    args = parser.parse_args()
    try:
        args.run(args)
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
