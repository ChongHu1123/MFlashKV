"""Offline tests for the sliding trace and fio replay boundary."""
import unittest

from sliding import iolog, summarize


def trace(qd):
    n = 8192 + 4 * qd
    # One issue per microsecond, with intentionally slower warmup at QD1.
    rows = []
    for i in range(n):
        sq = 100 + i * 100
        rows.append(dict(index=i, block=32 + i % 17, qd=qd, hz=100000000,
                         issue_tick=sq - 1, sq_tick=sq, cq_tick=sq + (90 if i < 4 * qd else 50),
                         completion=i, sq_bells=n, cq_bells=n))
    return rows


class SlidingTest(unittest.TestCase):
    def test_bounds(self):
        for qd in (1, 16, 64):
            rows = trace(qd)
            out = summarize(rows, 32)
            self.assertEqual(out["p99_us"], .5)
            self.assertEqual(out["mean_gap_us"], 1)
            self.assertEqual(out["mean_enqueue_ns"], 10)
            self.assertAlmostEqual(out["kiops"], 8192000 / 8191.5)
            self.assertAlmostEqual(out["mean_outstanding"], 4096 / 8191.5)
            log = iolog(rows, "/dev/test").splitlines()
            self.assertEqual(len(log), out["total"] + 3)
            self.assertEqual(log[3:], [f"/dev/test read {x['block'] * 4096} 4096" for x in rows])

    def test_reordering(self):
        rows = trace(16)
        rows[-2]["completion"], rows[-1]["completion"] = len(rows) - 1, len(rows) - 2
        rows[-2]["cq_tick"] = rows[-1]["cq_tick"] + 1
        self.assertEqual(summarize(rows, 32)["measured"], 8192)

    def test_out_of_order_credit(self):
        rows = trace(16)
        # Request 0 may still be pending when request 16 uses the credit
        # released by request 1. Each request owns a different destination.
        for i in range(1, 17):
            rows[i]["completion"] = i - 1
        rows[0].update(completion=16, cq_tick=rows[16]["cq_tick"] + 1)
        self.assertEqual(summarize(rows, 32)["qd"], 16)
        # The 17th issue must wait for *some* completion.
        for i in range(1, 16):
            rows[i]["cq_tick"] = rows[16]["sq_tick"]
        with self.assertRaisesRegex(ValueError, "QD exceeded"):
            summarize(rows, 32)

    def test_reject(self):
        for key, value in [("block", 32 + 262144), ("completion", 2), ("issue_tick", 0),
                           ("cq_tick", 200), ("hz", 10), ("sq_bells", 0)]:
            rows = trace(1)
            rows[0][key] = value
            with self.assertRaises(ValueError, msg=key):
                summarize(rows, 32)
        with self.assertRaises(ValueError):
            summarize(trace(64)[:-1], 32)
        with self.assertRaises(ValueError):
            iolog(trace(16), "/dev/test\nx")


if __name__ == "__main__":
    unittest.main()
