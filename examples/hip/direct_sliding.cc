// Read-only, continuous-QD experiment. Owns one Direct queue until close.
// Never mix this kernel with the batch API on a live link.
#include "direct.hpp"
#include <xio.h>
#include <algorithm>
#include <array>
#include <iostream>
#include <random>
#include <sys/stat.h>
#include <vector>

namespace {
using namespace mflashkv;
using example::check;
namespace io = mflashkv::hip::direct;

constexpr unsigned kPages = (1u << 30) / kBlockBytes;
constexpr unsigned kMeasured = 8192;
constexpr unsigned kMaxReads = kMeasured + 4 * 64;
constexpr unsigned kTile = 512; // 2 MiB per DMA registration
constexpr unsigned kTiles = (kMaxReads + kTile - 1) / kTile;
static_assert(kTiles <= io::kMaxBuffers && kMaxReads < 65535);

struct Request {
    uint64_t dma;
    unsigned page;
};

struct Trace {
    uint64_t issue[kMaxReads], sq[kMaxReads], cq[kMaxReads];
    unsigned order[kMaxReads], seen[kMaxReads];
    unsigned completed, sq_bells, cq_bells, error;
};

// One thread handles both rings. Retire every currently visible completion
// before refilling, with one system-fenced doorbell per nonempty group.
__global__ void sliding(io::DeviceLink* link, const Request* inputs, Trace* trace, unsigned depth) {
    if (threadIdx.x || blockIdx.x)
        return;
    const auto q = link->queue;
    const auto bar = link->doorbell;
    auto& state = link->state;
    if (!depth || depth > 64 || depth >= q.depth || q.block_count != kPages ||
        q.lba_bytes != 512 || !bar.bar0 || bar.use_bridge || state.submit.count ||
        state.fault != io::Fault::None || !link->wall_clock_hz) {
        trace->error = 1;
        return;
    }
    const unsigned n = kMeasured + 4 * depth;
    const auto base = state.nvme.next_cid;
    unsigned head = state.nvme.cq_head, phase = state.nvme.cq_phase, tail = state.nvme.sq_tail;
    unsigned posted = 0, done = 0, sq_bells = 0, cq_bells = 0;
    uint64_t scans = 0;
    const auto begin = wall_clock64();
    while (done < n) {
        const unsigned limit = n < done + depth ? n : done + depth;
        while (posted < limit) {
            const unsigned i = posted++;
            const auto r = inputs[i];
            if (r.page >= q.block_count || !r.dma || (r.dma & (kBlockBytes - 1))) {
                trace->error = 2;
                return;
            }
            nvme::Command cmd{};
            nvme::fill_rw(cmd, nvme::kRead, nvme::advance_cid(base, i), q.nsid, r.dma,
                          q.first_block + r.page, 8);
            trace->issue[i] = wall_clock64();
            xio::XioComEnqueue<sizeof(cmd)>(&cmd, &q.sq[tail]);
            trace->sq[i] = wall_clock64();
            if (++tail == q.depth)
                tail = 0;
            if (posted == limit) {
                xio::ringDoorbell(bar.bar0, bar.sq_offset, tail);
                ++sq_bells;
            }
        }
        const auto previous = done;
        while (done < posted) {
            nvme::Completion c{};
            xio::XioComDequeue<sizeof(c)>(&q.cq[head], &c);
            ++scans;
            if ((c.status & 1u) != phase) {
                if (!(scans & 4095) && uint64_t(wall_clock64() - begin) > 5 * link->wall_clock_hz) {
                    state.fault = io::Fault::Timeout;
                    trace->error = 3;
                    return;
                }
                break;
            }
            const auto found = wall_clock64();
            const unsigned i = nvme::cid_slot(c.cid, base);
            if (c.sq_id != q.qid || c.sq_head >= q.depth || i >= posted ||
                trace->seen[i] || (c.status >> 1)) {
                state.rejected = c;
                state.fault = io::Fault::InvalidCompletion;
                trace->error = 4;
                return;
            }
            trace->seen[i] = 1;
            trace->cq[i] = found;
            trace->order[i] = done++;
            if (++head == q.depth) {
                head = 0;
                phase ^= 1;
            }
        }
        if (done != previous) {
            xio::ringDoorbell(bar.bar0, bar.cq_offset, head);
            ++cq_bells;
        }
    }
    state.nvme = {tail, head, phase, nvme::advance_cid(base, n)};
    link->statistics.nvme_submitted += n;
    link->statistics.cq_polls += scans;
    link->statistics.sq_doorbells += sq_bells;
    link->statistics.cq_doorbells += cq_bells;
    trace->completed = done;
    trace->sq_bells = sq_bells;
    trace->cq_bells = cq_bells;
}

void require(bool ok, const char* message) {
    if (!ok)
        throw std::runtime_error(message);
}

uint64_t number(const char* arg, uint64_t max) {
    uint64_t value;
    auto end = arg + std::strlen(arg);
    auto result = std::from_chars(arg, end, value);
    require(result.ec == std::errc{} && result.ptr == end && value <= max, "bad numeric argument");
    return value;
}

struct Run {
    io::IoContext* context = nullptr;
    io::IoLink link;
    std::array<io::IoBuffer, kTiles> buffers{};
    std::array<uint8_t*, kTiles> tiles{};
    Request* device_inputs = nullptr;
    Trace* device_trace = nullptr;

    ~Run() {
        // release_link deletes the queue before the DMA mappings are retired.
        if (io::close_context(&context)) {
            std::fputs("close_context failed\n", stderr);
            std::exit(3);
        }
        for (auto tile : tiles)
            if (tile)
                (void)hipFree(tile);
        if (device_inputs)
            (void)hipFree(device_inputs);
        if (device_trace)
            (void)hipFree(device_trace);
    }

    io::DeviceLink snapshot() const {
        io::DeviceLink result{};
        check(hipMemcpy(&result, link.device, sizeof(result), hipMemcpyDeviceToHost));
        return result;
    }

    void replay(unsigned gpu, const char* target, unsigned qid, uint64_t first, unsigned depth,
                uint64_t seed, const char* fixture) {
        std::ifstream ref(fixture, std::ios::binary | std::ios::ate);
        require(ref.tellg() == (1ll << 30), "expected an exact 1 GiB physical-order reference");
        check(hipSetDevice(gpu));
        io::ContextOptions options;
        options.gpu = gpu;
        options.queue_id = qid;
        options.target = target;
        options.queue_depth = 256;
        check(io::create_context(options, &context), "create_context");
        io::LinkOptions range{};
        range.first_block = first;
        range.block_count = kPages;
        check(io::prepare_link(context, range, &link), "prepare_link");
        check(io::activate_link(&link), "activate_link");
        const auto state = snapshot();
        const auto& q = state.queue;
        require(q.qid == qid && q.depth == 256 && q.nsid == 1 && q.lba_bytes == 512 &&
                    q.first_block == first && q.block_count == kPages && first + kPages <= q.ns_lbas / 8 &&
                    state.doorbell.bar0 && !state.doorbell.use_bridge && state.wall_clock_hz,
                "expected a bounded Direct BAR0 queue");
        const unsigned n = kMeasured + 4 * depth;
        std::vector<Request> inputs(n);
        std::mt19937_64 rng(seed);
        std::uniform_int_distribution<uint64_t> pick(0, kPages - 1);
        constexpr size_t bytes = kTile * kBlockBytes;
        std::array<uint64_t, kTiles> starts{};
        for (unsigned t = 0; t < kTiles; ++t) {
            check(hipMalloc(&tiles[t], bytes));
            check(hipMemset(tiles[t], 0xa5, bytes));
            check(io::register_buffer(context, tiles[t], bytes, &buffers[t]), "register tile");
            const auto slot = buffers[t].view.lkey;
            require(slot < io::kMaxBuffers, "invalid registration");
            io::BufferMap map{};
            check(hipMemcpy(&map, state.buffers + slot, sizeof(map), hipMemcpyDeviceToHost));
            require(map.base == tiles[t] && map.bytes == bytes && map.dma &&
                        map.dma <= UINT64_MAX - bytes && !(map.dma % kBlockBytes), "invalid DMA range");
            for (unsigned j = 0; j < t; ++j)
                require(starts[j] + bytes <= map.dma || map.dma + bytes <= starts[j], "overlapping DMA");
            starts[t] = map.dma;
            for (unsigned i = t * kTile; i < std::min(n, (t + 1) * kTile); ++i)
                inputs[i] = {map.dma + (i % kTile) * kBlockBytes, unsigned(pick(rng))};
        }
        check(hipMalloc(&device_inputs, n * sizeof(Request)));
        check(hipMemcpy(device_inputs, inputs.data(), n * sizeof(Request), hipMemcpyHostToDevice));
        check(hipMalloc(&device_trace, sizeof(Trace)));
        check(hipMemset(device_trace, 0, sizeof(Trace)));
        sliding<<<1, 1>>>(link.device, device_inputs, device_trace, depth);
        check(hipGetLastError());
        check(hipDeviceSynchronize());
        Trace trace{};
        check(hipMemcpy(&trace, device_trace, sizeof(trace), hipMemcpyDeviceToHost));
        const auto end = snapshot();
        if (trace.error)
            std::cerr << "kernel error=" << trace.error << " status=" << end.state.rejected.status << '\n';
        require(!trace.error && trace.completed == n && trace.sq_bells && trace.cq_bells &&
                    end.statistics.nvme_submitted == n && end.statistics.sq_doorbells == trace.sq_bells &&
                    end.statistics.cq_doorbells == trace.cq_bells && !end.statistics.failures &&
                    end.state.fault == io::Fault::None, "invalid completion or timeout");

        // All requests have distinct storage, including warmup and repeated LBAs.
        std::vector<uint8_t> data(bytes), expected(kBlockBytes);
        std::vector<bool> seen(n);
        std::ofstream csv("sliding.partial.csv");
        require(bool(csv), "cannot open output");
        csv << "index,block,completion,issue_tick,sq_tick,cq_tick,hz,qd,sq_bells,cq_bells\n";
        for (unsigned i = 0; i < n; ++i) {
            if (!(i % kTile))
                check(hipMemcpy(data.data(), tiles[i / kTile], bytes, hipMemcpyDeviceToHost));
            ref.seekg(uint64_t(inputs[i].page) * kBlockBytes);
            require(bool(ref.read(reinterpret_cast<char*>(expected.data()), kBlockBytes)) &&
                        !std::memcmp(expected.data(), data.data() + (i % kTile) * kBlockBytes, kBlockBytes),
                    "page content mismatch");
            require(trace.seen[i] && trace.order[i] < n && !seen[trace.order[i]] &&
                        trace.issue[i] && trace.issue[i] <= trace.sq[i] && trace.sq[i] < trace.cq[i],
                    "invalid trace");
            seen[trace.order[i]] = true;
            csv << i << ',' << first + inputs[i].page << ',' << trace.order[i] << ',' << trace.issue[i]
                << ',' << trace.sq[i] << ',' << trace.cq[i] << ',' << state.wall_clock_hz << ','
                << depth << ',' << trace.sq_bells << ',' << trace.cq_bells << '\n';
        }
        csv.close();
        require(bool(csv), "trace write failed");
        char bdf[32]{};
        check(hipDeviceGetPCIBusId(bdf, sizeof(bdf), gpu));
        std::cout << "gpu=" << bdf << " qid=" << q.qid << " depth=" << q.depth
                  << " BAR=" << state.doorbell.bdf << " verified=" << n << " bytes=" << uint64_t(n) * kBlockBytes
                  << " seed=" << seed << '\n';
    }
};
} // namespace

int main(int argc, char** argv) try {
    umask(0077);
    if (argc != 8) {
        std::cerr << "usage: direct_sliding GPU TARGET QID FIRST_4K_BLOCK QD SEED FIXTURE\n";
        return 2;
    }
    const unsigned gpu = number(argv[1], INT32_MAX);
    const unsigned qid = number(argv[3], UINT16_MAX);
    const auto first = number(argv[4], UINT64_MAX / 8 - kPages);
    const unsigned depth = number(argv[5], 64);
    const auto seed = number(argv[6], UINT64_MAX);
    require(qid && (depth == 1 || depth == 16 || depth == 64), "invalid queue ID or QD");
    require(!std::ifstream("sliding.csv") && !std::ifstream("sliding.partial.csv"), "use a fresh directory");
    Run{}.replay(gpu, argv[2], qid, first, depth, seed, argv[7]);
    require(!std::rename("sliding.partial.csv", "sliding.csv"), "cannot publish trace");
    return 0;
} catch (const std::exception& e) {
    std::cerr << "ERROR: " << e.what() << '\n';
    return 1;
}
