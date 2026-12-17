#!/usr/bin/env python3
"""Check a Direct sliding trace and optionally export the identical fio v2 reads."""

import argparse
import csv
import json
from pathlib import Path


def require(ok, message):
    if not ok:
        raise ValueError(message)


def summarize(rows, first):
    require(rows and 0 <= first <= (2**64 - 1) // 8 - 262144, "missing trace or invalid first block")
    qd = rows[0]["qd"]
    hz = rows[0]["hz"]
    warm = 4 * qd
    n = warm + 8192
    require(qd in (1, 16, 64) and hz > 0 and len(rows) == n, "bad geometry")
    for key in ("hz", "qd", "sq_bells", "cq_bells"):
        require(all(row[key] == rows[0][key] for row in rows), "inconsistent " + key)
    for key in ("sq_bells", "cq_bells"):
        require(0 < rows[0][key] <= n, "invalid " + key)
    require(sorted(x["completion"] for x in rows) == list(range(n)), "bad completion order")
    completed = sorted(rows, key=lambda x: x["completion"])
    require(all(a["cq_tick"] <= b["cq_tick"] for a, b in zip(completed, completed[1:])),
            "unordered CQ ticks")
    previous = 1
    for i, row in enumerate(rows):
        require(row["index"] == i and first <= row["block"] < first + 262144, "index or range")
        require(previous <= row["issue_tick"] <= row["sq_tick"] < row["cq_tick"], "bad timestamp")
        if i >= qd:
            require(completed[i - qd]["cq_tick"] <= row["issue_tick"], "QD exceeded")
        previous = row["sq_tick"]

    measured = rows[warm:]
    duration = max(row["cq_tick"] for row in measured) - measured[0]["sq_tick"]
    latency = sorted(row["cq_tick"] - row["sq_tick"] for row in measured)
    gap = measured[-1]["sq_tick"] - measured[0]["sq_tick"]
    us = 1e6 / hz
    return dict(qd=qd, warmup=warm, measured=len(measured), total=n, io_bytes=n * 4096,
                kiops=len(measured) * hz / duration / 1000,
                p50_us=latency[int(.50 * (len(latency) - 1))] * us,
                p99_us=latency[int(.99 * (len(latency) - 1))] * us,
                mean_gap_us=gap * us / (len(measured) - 1),
                mean_outstanding=sum(latency) / duration,
                mean_enqueue_ns=sum(x["sq_tick"] - x["issue_tick"] for x in measured)
                * 1e9 / hz / len(measured),
                sq_per_bell=n / rows[0]["sq_bells"], cq_per_bell=n / rows[0]["cq_bells"])


def iolog(rows, device):
    require(device.startswith("/") and not any(c.isspace() for c in device), "bad device name")
    # Bound replay with --number_ios=total. A trailing close can interfere with draining.
    return (f"fio version 2 iolog\n{device} add\n{device} open\n"
            + "".join(f"{device} read {row['block'] * 4096} 4096\n" for row in rows))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path)
    parser.add_argument("first_block", type=int)
    parser.add_argument("--fio", nargs=2, metavar=("DEVICE", "IOLOG"))
    args = parser.parse_args()
    with args.trace.open(newline="") as f:
        rows = [{k: int(v) for k, v in row.items()} for row in csv.DictReader(f)]
    summary = summarize(rows, args.first_block)
    if args.fio:
        device, path = args.fio
        log = iolog(rows, device)
        with Path(path).open("x") as f:
            f.write(log)
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
