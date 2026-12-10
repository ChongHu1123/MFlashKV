#!/usr/bin/env python3
"""Generate paired latency workloads, summarize samples, and record test hardware."""

import argparse
from collections import Counter, defaultdict
import csv
import hashlib
import math
from pathlib import Path
import random
import re
import statistics
import struct
import subprocess
import sys


def generate(args):
    if not 1 <= max(args.pages) <= args.source_pages <= 65536 or min(args.pages) < 1:
        raise ValueError("require 1 <= batch pages <= source pages <= 65536")
    if len(set(args.pages)) != len(args.pages) or len(set(args.seeds)) != len(args.seeds):
        raise ValueError("batch sizes and seeds must be unique")
    if args.warmup < 0 or args.samples < 1:
        raise ValueError("require nonnegative warmups and positive sample count")
    sizes = args.pages.copy()
    with args.output.open("x", encoding="ascii", newline="\n") as out:
        for seed in args.seeds:
            rng = random.Random(seed)
            # Preserve the RNG sequence of the original paired sweep.
            order = list(range(12))
            for rep in range(-args.warmup, args.samples):
                rng.shuffle(sizes)
                for n in sizes:
                    src = rng.sample(range(args.source_pages), n)
                    dst = rng.sample(range(2 * n), n)
                    rng.shuffle(order)
                    print(seed, rep, n, *src, *dst, file=out)
    print(hashlib.sha256(args.output.read_bytes()).hexdigest(), args.output, file=sys.stderr)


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


def summarize(args):
    plan_keys = Counter()
    with args.plan.open() as plan:
        for row in plan:
            seed, rep, pages = map(int, row.split()[:3])
            plan_keys[seed, rep, pages] += 1
    if not plan_keys or any(count != 1 for count in plan_keys.values()):
        raise ValueError("expected a nonempty plan with unique (seed, rep, pages) keys")

    metrics = ("gpu_batch_us", "gpu_issue_us", "cpu_ready_us")
    seen = Counter()
    values = defaultdict(list)
    timing = set()
    with args.samples.open(newline="") as stream:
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
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(("pages", "timing", "metric", "samples", "p50_us", "p99_us"))
    for (pages, metric), samples in sorted(values.items()):
        writer.writerow((pages, next(iter(timing)), metric, len(samples),
                         f"{statistics.median(samples):.3f}", f"{p99(samples):.3f}"))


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

    fixture = commands.add_parser("fixture", help="generate reference bytes in a new regular file")
    fixture.add_argument("output", type=Path)
    fixture.add_argument("--pages", type=int, default=256)
    fixture.set_defaults(run=make_fixture)

    summary = commands.add_parser("summarize", help="validate and summarize one complete run")
    summary.add_argument("plan", type=Path)
    summary.add_argument("samples", type=Path)
    summary.set_defaults(run=summarize)

    hardware = commands.add_parser("inventory", help="record PCIe tree and NVMe models")
    hardware.add_argument("--nvme", nargs="+", default=[], help="NVMe controllers/namespaces on this host")
    hardware.add_argument("--xio", type=Path, help="rocm-xio checkout used to build the benchmark")
    hardware.set_defaults(run=inventory)

    args = parser.parse_args()
    try:
        args.run(args)
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
