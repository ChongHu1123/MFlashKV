"""Worker side. Only the guard can supply a device and the verified extent."""

import ctypes as C
import json
import os
import random
from pathlib import Path

import torch

if not __debug__:
    raise RuntimeError("This example requires Python assertions")
root = Path("/out")
first = int(os.environ.get("FIRST", "0"))
if not 0 <= first <= (1 << 64) - 262145:
    raise ValueError("invalid extent")
tracing = os.environ.get("TRACE_POC", "0") == "1"
N = 768
lib = C.CDLL("/poc/libgraph.so")
ptr = C.c_void_p
lib.open_graph_queue.argtypes = [C.c_uint64, ptr]
lib.seed_shadow.argtypes = [ptr]
lib.post_read.argtypes = [ptr, ptr, ptr]
lib.complete_read.argtypes = [ptr, ptr, C.c_uint, ptr]
lib.close_graph_queue.argtypes = [ptr]
lib.stamp.argtypes = [ptr, C.c_int, C.c_int, ptr]


def check(rc):
    if rc:
        raise RuntimeError(f"transport rc={rc}")


def safe():
    if (root / "cancel").exists():
        raise RuntimeError("maintenance window closed")


def save(name, obj):
    (root / name).write_text(json.dumps(obj) + "\n")


def stream():
    return torch.cuda.current_stream().cuda_stream


class Clock:
    def __init__(self, n=512):
        self.data = torch.zeros((n + 1, 16), dtype=torch.int64, device="cuda")
        self.khz = lib.khz()
        assert self.khz > 0

    def mark(self, i):
        check(lib.stamp(self.data.data_ptr(), i, len(self.data), stream()))

    def rows(self):
        torch.cuda.synchronize()
        n = self.data[0, 0].item()
        assert 0 < n < len(self.data)
        return self.data[1 : n + 1].tolist()


class Queue:
    capacity = N

    def __init__(self):
        safe()
        self.clock = Clock()
        self.device = self.clock.data.device
        self.expected = 0
        self.gold = None
        self.closed = False
        self.bound = False
        self.record = True
        self.offsets = random.Random(321).sample(range(262144), N)
        if first:
            assert json.loads(Path("/seed/map.json").read_text()) == self.offsets
            self.offsets = json.loads(Path("/seed/device_map.json").read_text())
            assert (
                len(set(self.offsets)) == len(self.offsets) == N
                and min(self.offsets) >= 0
                and max(self.offsets) < 262144
            )
            assert all(type(p) is int for p in self.offsets)
            self.gold = Path("/seed/seed.bin").read_bytes()
            assert len(self.gold) == N * 4096
        check(lib.open_graph_queue(first, (C.c_uint32 * N)(*self.offsets)))

    def bind(self, out, history):
        from mori.umbp_sparse.mflash_window import MFlashWindow

        if self.bound or self.closed or history != 192 or len(out) != 4:
            raise ValueError("requires a dedicated four-row history")
        self.bound = True
        return MFlashWindow(out, history, self)

    def publish(self, blocks):
        safe()
        if not self.bound or tuple(blocks.shape) != (4, 192, 4096):
            raise ValueError("publication does not match the registered history")
        data = blocks.cpu().contiguous().numpy().tobytes()
        if self.gold is None:
            assert not first
            self.gold = data
            # Never persist a user's prompt by default.
            if os.environ.get("EXPORT_SYNTHETIC_SEED") == "1":
                with (root / "map.json").open("x") as f:
                    json.dump(self.offsets, f)
                with (root / "seed.bin").open("xb") as f:
                    f.write(data)

            check(lib.seed_shadow(C.c_char_p(data)))
        if data != self.gold:
            raise ValueError("immutable KV changed between prefills")
        self.clock.data.zero_()

    def issue(self, ids, count):
        if (
            ids.numel() != N
            or count.numel() != 1
            or ids.dtype != torch.int32
            or count.dtype != torch.int32
            or not ids.is_contiguous()
            or ids.device != self.device
            or count.device != self.device
        ):
            raise ValueError("invalid device read plan")
        if self.record:
            self.clock.mark(1)
        check(lib.post_read(ids.data_ptr(), count.data_ptr(), stream()))
        if self.record:
            self.clock.mark(2)

    def finish(self, out, errors):
        if (
            out.device != self.device
            or out.dtype != torch.uint8
            or out.ndim != 3
            or len(out) != 4
            or out.shape[1] < 192
            or out.shape[2] != 4096
            or not out.is_contiguous()
            or out.shape[1] > 512
            or out.data_ptr() % 16
            or errors.device != self.device
            or errors.dtype != torch.int32
            or errors.numel() != 1
        ):
            raise ValueError("invalid read destination")
        if self.record:
            self.clock.mark(3)
        check(
            lib.complete_read(out.data_ptr(), errors.data_ptr(), out.shape[1], stream())
        )
        if self.record:
            self.clock.mark(4)

    def close(self):
        if self.closed:
            return
        counts = (C.c_uint64 * 6)()
        check(lib.close_graph_queue(counts))
        self.closed = True
        obj = {
            "real": bool(first),
            "expected": self.expected,
            "submitted": counts[0],
            "sq": counts[1],
            "cq": counts[2],
            "polls": counts[3],
            "failures": counts[4],
            "qid": counts[5],
        }
        save("transport.json", obj)
        print("COUNTERS", obj, flush=True)
        assert not counts[4] and counts[0] == (self.expected if first else 0)
