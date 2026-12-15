#pragma once
#include "direct.hpp"

// Opt-in Direct replay paths. Inputs and registrations stay live and at stable
// addresses across launches. Only the descriptor contents change between reads.
namespace example {
struct ProbeTimes {
    uint64_t begin, ready, consumed;
};

__global__ void stamp_read(uint64_t* tick) {
    *tick = wall_clock64();
}

// Consume real HBM data in stream order. A failed read must never be consumed.
// Full payload, guard pages and every completion are independently checked later.
__global__ void sample_pages(const IoBatch* batch, uint32_t* words, uint64_t* consumed) {
    const auto b = *batch;
    const auto n = *b.requests.count;
    for (unsigned i = threadIdx.x; i < n && i < b.requests.capacity; i += blockDim.x) {
        const auto& status = b.results[i];
        if (status.code == IoCode::Success && !status.nvme_sct && !status.nvme_sc)
            words[i] = *reinterpret_cast<const uint32_t*>(b.requests.items[i].address);
    }
    __syncthreads();
    if (!threadIdx.x)
        *consumed = wall_clock64();
}

class ReadChain {
    ProbeTimes* ticks = nullptr;
    ProbeTimes* host_ticks = nullptr;
    uint32_t* words = nullptr;
    uint32_t* host_words = nullptr;
    hipGraphExec_t exec = nullptr;

    void enqueue(hipStream_t stream, const IoBatch* batch, bool host_gate) {
        stamp_read<<<1, 1, 0, stream>>>(&ticks->begin);
        check(hipGetLastError());
        check(io::submit_batches(batch, 1, stream, Operation::Read), "submit read");
        check(io::finish_batches(batch, 1, stream), "finish read");
        stamp_read<<<1, 1, 0, stream>>>(&ticks->ready);
        check(hipGetLastError());
        if (host_gate)
            check(hipStreamSynchronize(stream));
        sample_pages<<<1, 256, 0, stream>>>(batch, words, &ticks->consumed);
        check(hipGetLastError());
    }

public:
    ReadChain() = default;
    ReadChain(const ReadChain&) = delete;
    ReadChain& operator=(const ReadChain&) = delete;

    // The owner drains the stream before destroying the graph and its buffers.
    ~ReadChain() {
        if (exec) (void)hipGraphExecDestroy(exec);
        if (ticks) (void)hipFree(ticks);
        if (words) (void)hipFree(words);
        if (host_ticks) (void)hipHostFree(host_ticks);
        if (host_words) (void)hipHostFree(host_words);
    }

    void open(hipStream_t stream, const IoBatch* batch, size_t capacity, bool graph) {
        check(hipMalloc(&ticks, sizeof(*ticks)));
        check(hipMalloc(&words, capacity * sizeof(*words)));
        check(hipHostMalloc(&host_ticks, sizeof(*ticks)));
        check(hipHostMalloc(&host_words, capacity * sizeof(*words)));
        if (!graph)
            return;
        hipGraph_t topology = nullptr;
        check(hipStreamBeginCapture(stream, hipStreamCaptureModeThreadLocal));
        try {
            enqueue(stream, batch, false);
        } catch (...) {
            (void)hipStreamEndCapture(stream, &topology);
            if (topology) (void)hipGraphDestroy(topology);
            throw;
        }
        check(hipStreamEndCapture(stream, &topology));
        const auto result = hipGraphInstantiate(&exec, topology, nullptr, nullptr, 0);
        (void)hipGraphDestroy(topology);
        check(result);
    }

    // Poison the previous sample before timing, even when replaying an
    // identical plan. No constant sentinel is safe for arbitrary fixtures.
    void reset(hipStream_t stream, const IoRequest* requests, size_t pages, const uint8_t* fixture) {
        for (size_t i = 0; i < pages; ++i) {
            const auto* expected = fixture + requests[i].block_id * kBlockBytes;
            std::memcpy(host_words + i, expected, sizeof(*words));
            host_words[i] = ~host_words[i];
        }
        check(hipMemcpyAsync(words, host_words, pages * sizeof(*words), hipMemcpyHostToDevice, stream));
        check(hipMemsetAsync(ticks, 0, sizeof(*ticks), stream));
    }

    // No CPU completion wait before the consumer in stream or graph mode.
    void launch(hipStream_t stream, const IoBatch* batch, bool host_gate) {
        if (exec)
            check(hipGraphLaunch(exec, stream));
        else
            enqueue(stream, batch, host_gate);
    }

    ProbeTimes verify(const IoRequest* requests, size_t pages, const uint8_t* fixture) {
        check(hipMemcpy(host_ticks, ticks, sizeof(*ticks), hipMemcpyDeviceToHost));
        check(hipMemcpy(host_words, words, pages * sizeof(*words), hipMemcpyDeviceToHost));
        for (size_t i = 0; i < pages; ++i) {
            const auto* expected = fixture + requests[i].block_id * kBlockBytes;
            if (std::memcmp(host_words + i, expected, sizeof(*words)))
                throw std::runtime_error("GPU consumer observed incorrect page");
        }
        if (!host_ticks->begin ||
            !(host_ticks->begin < host_ticks->ready && host_ticks->ready <= host_ticks->consumed))
            throw std::runtime_error("invalid GPU read timestamps");
        return *host_ticks;
    }
};
} // namespace example
