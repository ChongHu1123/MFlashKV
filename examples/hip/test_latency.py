#!/usr/bin/env python3
"""CPU-only regression tests. Run with python3 examples/hip/test_latency.py."""

import csv
import hashlib
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest


UTIL = Path(__file__).with_name("latency.py")


class LatencyTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def cli(self, *args, fail=False):
        result = subprocess.run([sys.executable, str(UTIL), *map(str, args)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, int(fail), result.stderr)
        return result.stdout

    def test_plan_still_carries_order_between_seeds(self):
        plan = self.root / "legacy.txt"
        self.cli("plan", plan, "--source-pages", 512, "--samples", 300, "--pages", 1, 64, 150)
        self.assertEqual(hashlib.sha256(plan.read_bytes()).hexdigest(),
                         "ebabd2b4494b203bc4401dfcd89b87b56945dadc670d2b6d6cd6cd19f2db1b45")

    def test_paired_fixture(self):
        work = self.root / "paired"
        self.cli("paired", work)
        manifest = json.loads((work / "manifest.json").read_text())
        self.assertFalse(manifest["address_tags"])
        for name, expected in manifest["sha256"].items():
            self.assertEqual(hashlib.sha256((work / name).read_bytes()).hexdigest(), expected)
        self.assertEqual(manifest["sha256"]["spread.txt"],
                         "7196db3cc247c28561cf19666830fa1a6b459de3aad1d2d42839a9218bb1ba1b")
        offsets = manifest["spread_offsets"]
        self.assertEqual(len(set(offsets)), 512)
        self.assertEqual((min(offsets), max(offsets)), (0, 16383))
        self.assertEqual([x % 512 for x in offsets], list(range(512)))
        self.assertEqual(sorted(x // 32 for x in offsets), list(range(512)))
        fixture = (work / "fixture.bin").read_bytes()
        self.assertEqual(len(fixture), 64 << 20)
        self.assertEqual(fixture[:8], struct.pack("<Q", 0xc42c5a1aa3820138))
        for i, x in enumerate(offsets):
            self.assertEqual(fixture[4096 * i:4096 * (i + 1)], fixture[4096 * x:4096 * (x + 1)])
        self.assertEqual(len({fixture[4096 * i:4096 * (i + 1)] for i in range(512)}), 512)

        compact = (work / "compact.txt").read_text().splitlines()
        spread = (work / "spread.txt").read_text().splitlines()
        self.assertEqual(len(compact), 1980)
        self.assertEqual(len(compact), len(spread))
        keys = set()
        for j, (a, b) in enumerate(zip(compact, spread)):
            seed, rep, n, *values = map(int, a.split())
            self.assertEqual(j < 180, rep < 0)
            self.assertEqual(len(values), 2 * n)
            self.assertEqual(len(set(values[:n])), n)
            self.assertEqual(len(set(values[n:])), n)
            self.assertTrue(all(0 <= d < 2 * n for d in values[n:]))
            self.assertEqual(list(map(int, b.split())),
                             [seed, rep, n, *(offsets[i] for i in values[:n]), *values[n:]])
            keys.add((seed, rep, n))
        self.assertEqual(keys, {(s, r, n) for s in (3351, 6789)
                                for r in range(-30, 300) for n in (1, 64, 150)})
        self.cli("paired", work, fail=True)
        self.cli("paired", self.root / "invalid", "--samples", 0, fail=True)

    def test_address_tags_distinguish_copies_without_changing_plans(self):
        work = self.root / "tagged"
        self.cli("paired", work, "--address-tags")
        manifest = json.loads((work / "manifest.json").read_text())
        self.assertTrue(manifest["address_tags"])
        self.assertEqual(hashlib.sha256((work / "spread.txt").read_bytes()).hexdigest(),
                         "7196db3cc247c28561cf19666830fa1a6b459de3aad1d2d42839a9218bb1ba1b")
        with (work / "fixture.bin").open("rb") as fixture:
            for i, page in enumerate(manifest["spread_offsets"]):
                fixture.seek(i * 4096)
                compact = fixture.read(4096)
                fixture.seek(page * 4096)
                spread = fixture.read(4096)
                self.assertEqual(compact[:4], struct.pack("<I", i))
                self.assertEqual(spread[:4], struct.pack("<I", page))
                self.assertEqual(compact[4:], spread[4:])

    def test_submit_summary(self):
        plan = self.root / "plan.txt"
        self.cli("plan", plan, "--pages", 1, "--seeds", 7, "--warmup", 1, "--samples", 4)
        samples = self.root / "samples.csv"
        header = ("seed,rep,pages,gpu_batch_us,gpu_issue_us,cpu_ready_us,nvme_pages,"
                  "link_failures,page_errors,status_errors,timing,gate_held,cpu_submit_us\n")
        rows = [f"7,{r},1,,,,1,0,0,0,submit,,{us}\n" for r, us in enumerate((1000, 4, 3, 2, 1), -1)]
        samples.write_text(header + "".join(rows))
        out = self.cli("summarize", plan, samples, "--floor")
        self.assertEqual(out.splitlines()[1], "1,submit,cpu_submit_us,4,2.000,3.000,3.000,400000,floor")
        out = self.cli("summarize", plan, samples)
        self.assertEqual(out.splitlines()[1], "1,submit,cpu_submit_us,4,2.500,3.970")
        for bad in ("", rows[0], rows[-1].replace(",,1\n", ",,nan\n"),
                    rows[-1].replace("submit", "eager"), rows[-1].replace("0,submit", "1,submit")):
            samples.write_text(header + "".join(rows[:-1]) + bad)
            self.cli("summarize", plan, samples, "--floor", fail=True)

    def test_pool_requires_complete_runs_of_one_plan(self):
        runs = []
        for i in (1, 2):
            directory = self.root / str(i)
            directory.mkdir()
            (directory / "plan.txt").write_text("7 0 1 0 0\n")
            sample = directory / "samples.csv"
            sample.write_text("seed,rep,pages,gpu_batch_us,gpu_issue_us,cpu_ready_us,nvme_pages,"
                              "link_failures,page_errors,status_errors,timing,gate_held,cpu_submit_us\n"
                              f"7,0,1,,,,1,0,0,0,submit,,{i}\n")
            runs.append(sample)
        plan = runs[0].with_name("plan.txt")
        self.assertIn("1,submit,cpu_submit_us,2,1.500", self.cli("summarize", plan, *runs))
        self.cli("summarize", plan, runs[0], runs[0], fail=True)
        runs[1].with_name("plan.txt").write_text("7 0 1 3 0\n")
        # A single compact run mislabeled as spread has identical batch keys.
        self.cli("summarize", plan, runs[1], fail=True)
        self.cli("summarize", plan, runs[1], "--allow-unarchived", fail=True)
        self.cli("summarize", plan, *runs, fail=True)

    def test_missing_archive_requires_explicit_single_run_opt_out(self):
        plan = self.root / "spread.txt"
        plan.write_text("7 0 1 3 0\n")
        samples = self.root / "samples.csv"
        samples.write_text("seed,rep,pages,gpu_batch_us,gpu_issue_us,cpu_ready_us,nvme_pages,"
                           "link_failures,page_errors,status_errors,timing,gate_held,cpu_submit_us\n"
                           "7,0,1,,,,1,0,0,0,submit,,2\n")
        self.cli("summarize", plan, samples, fail=True)
        result = subprocess.run([sys.executable, str(UTIL), "summarize", str(plan),
                                 str(samples), "--allow-unarchived"],
                                capture_output=True, text=True, check=True)
        self.assertIn("unverified", result.stderr)
        self.assertIn("1,submit,cpu_submit_us,1,2.000", result.stdout)
        other = self.root / "other.csv"
        other.write_bytes(samples.read_bytes())
        self.cli("summarize", plan, samples, other, "--allow-unarchived", fail=True)

    def test_read_chain(self):
        plan = self.root / "plan.txt"
        plan.write_text("7 -1 1 0 0\n7 0 1 0 0\n")
        path = self.root / "samples.csv"
        header = ("seed,rep,pages,gpu_batch_us,gpu_issue_us,cpu_ready_us,nvme_pages,"
                  "link_failures,page_errors,status_errors,timing,gate_held,"
                  "gpu_ready_us,gpu_consumed_us,cpu_observed_us\n")
        for mode in ("host-gated", "stream", "graph"):
            warm = f"7,-1,1,,,,1,0,0,0,{mode},,8,10,15\n"
            row = f"7,0,1,,,,1,0,0,0,{mode},,350,354,2050\n"
            path.write_text(header + warm + row)
            out = self.cli("summarize", plan, path, "--floor")
            for metric, value in (("gpu_ready", 350), ("gpu_consumed", 354), ("cpu_observed", 2050)):
                self.assertIn(f"1,{mode},{metric}_us,1,{value}.000,{value}.000,{value}.000,,floor", out)
            for bad in (row.replace("354", "349"), row.replace("2050", "nan"),
                        row.replace("350", "0"), row.replace(mode, "submit"),
                        row.replace(",,,,1", ",1,,,1"), row.replace(",0,0,0,", ",0,0,1,")):
                path.write_text(header + warm + bad)
                self.cli("summarize", plan, path, "--floor", fail=True)

    def test_event_modes(self):
        plan = self.root / "plan.txt"
        plan.write_text("7 0 1 0 0\n")
        samples = self.root / "samples.csv"
        header = ("seed,rep,pages,gpu_batch_us,gpu_issue_us,cpu_ready_us,nvme_pages,"
                  "link_failures,page_errors,status_errors,timing,gate_held\n")
        for mode, cpu, gate in [("eager", "12", ""), ("prequeued", "", "1")]:
            samples.write_text(header + f"7,0,1,10,2,{cpu},1,0,0,0,{mode},{gate}\n")
            result = list(csv.DictReader(io.StringIO(self.cli("summarize", plan, samples))))
            self.assertEqual(len(result), 3 if cpu else 2)
            self.assertEqual({r["timing"] for r in result}, {mode})


if __name__ == "__main__":
    unittest.main()
