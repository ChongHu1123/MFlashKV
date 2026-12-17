"""A controlled compute budget. Do not report as serving throughput or as device RTT."""

import ctypes
import random
import statistics

import torch

from transport import Clock, N, first, safe, save, tracing


def _reference(q, device):
    data = q.gold
    if data is None:
        if first:
            raise ValueError("real reads require the verified seed")
        # A standalone shadow replay can start before the first prefill.
        data = random.Random(321).randbytes(N * 4096)
    return (
        torch.frombuffer(bytearray(data), dtype=torch.uint8)
        .reshape(4, 192, 4096)
        .to(device)
    )


@torch.inference_mode()
def bench(q, session):
    q.record = False
    main, side = torch.cuda.Stream(), torch.cuda.Stream()
    x = torch.randn((1024, 2048), device="cuda", dtype=torch.bfloat16)
    w = torch.randn((2048, 2048), device=x.device, dtype=x.dtype)
    y = torch.empty_like(x)
    window = session.window
    assert window.queue is q
    out = window.out
    assert out.shape[0] == 4 and out.shape[1] >= 192
    gold = _reference(q, x.device)
    session.reset(4)
    window.publish(gold)
    plan = torch.full((4, 192), -1, dtype=torch.int32, device=x.device)
    errors = window.errors
    reps = 8 if tracing and first else 1200 if first else 16
    clock = Clock(max(256, reps + 64))
    mark = clock.mark
    if tracing:
        roctx = ctypes.CDLL("librocprofiler-sdk-roctx.so")

    def work(n):
        for _ in range(n):
            torch.mm(x, w, out=y)

    def graph(kind, n):
        g = torch.cuda.CUDAGraph()
        torch.cuda.synchronize()
        with torch.cuda.graph(g, stream=main):
            mark(1)  # release
            side.wait_stream(main)
            with torch.cuda.stream(side):
                mark(2)
                if kind != "base":
                    session.state[:, 0].add_(1)
                    session.prefetch(plan)
                mark(3)  # submitted
            mark(4)  # main first MM
            split = n if kind == "need" else round(n * 0.80)
            work(split)
            # Delay *launch* of the polling kernel. No GPU timer loop.
            if kind != "immediate":
                side.wait_stream(main)
            with torch.cuda.stream(side):
                mark(5)
                if kind != "base":
                    window.finish(session.ticket)
                    session.ticket = session.pending = None
                mark(6)  # ready
            work(n - split)
            mark(7)  # main needs data
            main.wait_stream(side)
            mark(8)  # joined
        return g

    def batch(g, k, label=""):
        safe()
        clock.data.zero_()
        session.state.zero_()
        window.tags.zero_()
        window.stats.zero_()
        torch.cuda.synchronize()
        if tracing and label:
            roctx.roctxProfilerResume(0)
            roctx.roctxMarkA((label + "_start").encode())
        for _ in range(k):
            g.replay()
        torch.cuda.synchronize()
        if tracing and label:
            roctx.roctxMarkA((label + "_end").encode())
            roctx.roctxProfilerPause(0)
        rows = clock.rows()
        assert len(rows) == k and not errors.item()
        return rows

    with torch.cuda.stream(main):
        main.wait_stream(torch.cuda.default_stream())
        work(100)
    torch.cuda.synchronize()
    n = 35
    for _ in range(4):
        g = graph("base", n)
        values = batch(g, 40)[8:]
        med = statistics.median(1000 * (r[7] - r[1]) / clock.khz for r in values)
        n = min(200, max(2, round(n * 600 / med)))
    print("controlled GEMMs", n, "last budget", med, flush=True)
    gs = {kind: graph(kind, n) for kind in ("base", "immediate", "late", "need")}
    # Each block of replays has a new random layout. Every paired mode
    # receives the same ordered plan. Interleave to reduce thermal bias.
    rng = random.Random(87)
    group = min(reps, 60)
    plans = []
    for pages in (150, 192, 256, 320, 384, 448, 512, 640):
        results = {kind: [] for kind in gs}

        for j in range(reps // group):
            ids = rng.sample(range(N), N)
            slots = [[] for _ in range(4)]
            for key in ids[:pages]:
                slots[key // 192].append(key % 192)
            plan.copy_(
                torch.tensor(
                    [row + [-1] * (192 - len(row)) for row in slots], dtype=torch.int32
                )
            )
            ref = torch.full_like(out, 165)
            rr, cc = zip(*(divmod(i, 192) for i in ids[:pages]))
            ref[list(rr), list(cc)] = gold[list(rr), list(cc)]
            order = list(gs)
            rng.shuffle(order)
            plans.append([pages, j, ids[:pages], order])
            for kind in order:
                io = kind != "base"
                out.fill_(165)
                warm = 12 if j == 0 else 0
                if warm:
                    batch(gs[kind], warm)
                stamps = batch(gs[kind], group, f"CONTROL_{kind}_{pages}")
                if io:
                    q.expected += (group + warm) * pages
                    assert torch.equal(out, ref)
                    assert (
                        window.stats.sum().item() == group * pages
                        and not window.stats[:, 1].sum().item()
                    )
                results[kind].extend(stamps)
        for kind, rows in results.items():
            assert len(rows) == reps
            save(
                f"ctrl_{pages}_{kind}.json",
                {"pages": pages, "gemms": n, "khz": clock.khz, "stamps": rows},
            )
    assert torch.isfinite(y).all().item()
    save("plans.json", plans)
    print("controlled pass", reps, flush=True)
