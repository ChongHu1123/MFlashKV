#ifdef LATENCY_RDMA
#include "common.hpp"
namespace io = mflashkv::hip;
#else
#include "read_chain.hpp"
namespace io = mflashkv::hip::direct;
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <exception>
#include <iomanip>
#include <iostream>
#include <limits>
#include <sstream>
#include <sys/stat.h>
#include <vector>

namespace {
using namespace mflashkv;
using example::check;
using Clock = std::chrono::steady_clock;

void require(bool ok, const char* message) {
    if (!ok)
        throw std::runtime_error(message);
}

uint64_t number(const char* arg, uint64_t max = UINT32_MAX) {
    uint64_t value = 0;
    const auto* end = arg + std::strlen(arg);
    const auto parsed = std::from_chars(arg, end, value);
    require(parsed.ec == std::errc{} && parsed.ptr == end && value <= max, "invalid numeric argument");
    return value;
}

double elapsed_us(hipEvent_t start, hipEvent_t stop) {
    float ms = 0;
    check(hipEventElapsedTime(&ms, start, stop));
    return 1000.0 * ms;
}

double host_us(Clock::time_point start) {
    return std::chrono::duration<double, std::micro>(Clock::now() - start).count();
}

// wall_clock64 is the fixed-rate device timer, in ticks at the reported kHz.
__global__ void clock_delay(uint64_t ticks, uint64_t* measured = nullptr) {
    const auto start = wall_clock64();
    uint64_t delta;
    do {
        __builtin_amdgcn_s_sleep(1);
        delta = wall_clock64() - start;
    } while (delta < ticks);
    if (measured)
        *measured = delta;
}

struct Timeline {
    hipStream_t stream = nullptr;
    hipEvent_t gate = nullptr, start = nullptr, issued = nullptr, done = nullptr;
    int khz = 0;

    explicit Timeline(int gpu) {
        check(hipSetDevice(gpu));
        check(hipDeviceGetAttribute(&khz, hipDeviceAttributeWallClockRate, gpu));
        require(khz > 0, "invalid GPU wall clock rate");
        check(hipStreamCreateWithFlags(&stream, hipStreamNonBlocking));
        check(hipEventCreateWithFlags(&gate, hipEventDisableTiming));
        check(hipEventCreate(&start));
        check(hipEventCreate(&issued));
        check(hipEventCreate(&done));
    }

    ~Timeline() {
        (void)hipStreamDestroy(stream);
        (void)hipEventDestroy(gate);
        (void)hipEventDestroy(start);
        (void)hipEventDestroy(issued);
        (void)hipEventDestroy(done);
    }

    void delay(unsigned ms, uint64_t* measured = nullptr) const {
        clock_delay<<<1, 1, 0, stream>>>(uint64_t(khz) * ms, measured);
        check(hipGetLastError());
    }
};

void clock_check(int gpu) {
    Timeline time(gpu);
    uint64_t* measured = nullptr;
    check(hipMalloc(&measured, sizeof(*measured)));
    time.delay(1, measured);
    check(hipStreamSynchronize(time.stream));
    std::cout << "requested_us,wall_clock_khz,device_ticks,device_us,hip_event_us,host_us\n";
    for (unsigned ms : {1, 4, 16}) {
        for (int rep = 0; rep < 5; ++rep) {
            const auto host_start = Clock::now();
            check(hipEventRecord(time.start, time.stream));
            time.delay(ms, measured);
            check(hipEventRecord(time.done, time.stream));
            check(hipStreamSynchronize(time.stream));
            const double cpu = host_us(host_start);
            const double event = elapsed_us(time.start, time.done);
            uint64_t ticks = 0;
            check(hipMemcpy(&ticks, measured, sizeof(ticks), hipMemcpyDeviceToHost));
            std::cout << ms * 1000 << ',' << time.khz << ',' << ticks << ','
                      << double(ticks) * 1000.0 / time.khz << ',' << event << ',' << cpu << '\n';
        }
    }
    check(hipFree(measured));
}

struct Batch {
    int seed = 0, rep = 0;
    std::vector<unsigned> source, destination;
};

std::vector<Batch> load_plan(const char* path, unsigned source_pages) {
    std::ifstream input(path);
    require(bool(input), "cannot open plan");
    std::vector<Batch> batches;
    std::string line;
    while (std::getline(input, line)) {
        std::istringstream row(line);
        Batch batch;
        unsigned pages;
        require(bool(row >> batch.seed >> batch.rep >> pages) && pages && pages <= source_pages,
                "invalid plan row or batch size");
        batch.source.resize(pages);
        batch.destination.resize(pages);
        std::vector<bool> seen_source(source_pages), seen_destination(2 * pages);
        for (auto& src : batch.source) {
            require(bool(row >> src) && src < source_pages && !seen_source[src], "invalid source page");
            seen_source[src] = true;
        }
        for (auto& dst : batch.destination) {
            require(bool(row >> dst) && dst < 2 * pages && !seen_destination[dst], "invalid destination slot");
            seen_destination[dst] = true;
        }
        require((row >> std::ws).eof(), "extra columns in plan row");
        batches.push_back(std::move(batch));
    }
    require(input.eof() && !batches.empty(), "empty or unreadable plan");
    return batches;
}

std::vector<uint8_t> load_fixture(const char* path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    const auto size = input.tellg();
    require(size > 0 && size <= 65536 * kBlockBytes && size % kBlockBytes == 0,
            "fixture must contain 1 to 65536 complete 4 KiB pages");
    std::vector<uint8_t> bytes(static_cast<size_t>(size));
    input.seekg(0);
    require(bool(input.read(reinterpret_cast<char*>(bytes.data()), bytes.size())), "fixture read failed");
    return bytes;
}

bool probe_mode(const std::string& mode) {
#ifndef LATENCY_RDMA
    return mode == "host-gated" || mode == "stream" || mode == "graph";
#else
    (void)mode;
    return false;
#endif
}

struct Sweep {
#ifndef LATENCY_RDMA
    example::ReadChain chain;
#endif
    Timeline time;
    io::IoContext* context = nullptr;
    io::IoLink link{};
    io::IoBuffer buffer{};
    uint8_t* allocation = nullptr;
    uint8_t* destination = nullptr;
    IoRequest* requests = nullptr;
    IoRequest* host_requests = nullptr;
    IoStatus* status = nullptr;
    uint32_t* count = nullptr;
    uint32_t* host_count = nullptr;
    IoBatch* descriptor = nullptr;
    io::LinkStatistics previous{};
    const std::vector<uint8_t>& fixture;
    std::vector<uint8_t> expected;
    uint8_t* received = nullptr;
    std::vector<IoStatus> statuses;
    unsigned depth;

    Sweep(int gpu, const std::vector<uint8_t>& fixture_data, unsigned max_pages, unsigned qd)
        : time(gpu), fixture(fixture_data), expected((2 * max_pages + 2) * kBlockBytes),
          statuses(max_pages), depth(qd) {}

    ~Sweep() {
        // A partially submitted batch may still reference the registered buffer.
        // Leave allocations to process teardown if the transport cannot close.
        (void)hipStreamSynchronize(time.stream);
        if (context && io::close_context(&context) != 0) {
            std::fputs("close_context failed\n", stderr);
            if (std::uncaught_exceptions() == 0)
                std::exit(3);
            return;
        }
        if (allocation) (void)hipFree(allocation);
        if (requests) (void)hipFree(requests);
        if (status) (void)hipFree(status);
        if (count) (void)hipFree(count);
        if (descriptor) (void)hipFree(descriptor);
        if (host_requests) (void)hipHostFree(host_requests);
        if (host_count) (void)hipHostFree(host_count);
        if (received) (void)hipHostFree(received);
    }

    void open(unsigned gpu, const char* device, unsigned qid, unsigned nsid, uint64_t first,
              const char* endpoint, unsigned credits) {
        io::ContextOptions options{};
        options.gpu = gpu;
        io::LinkOptions range{};
        range.first_block = first;
        range.block_count = fixture.size() / kBlockBytes;
        require(first <= UINT64_MAX - range.block_count, "block range overflows");
#ifdef LATENCY_RDMA
        options.hca = device;
        options.rd_atomic = credits;
        std::ifstream file(endpoint, std::ios::binary);
        require(bool(file.read(reinterpret_cast<char*>(&range.endpoint), sizeof(range.endpoint))) &&
                file.peek() == EOF, "invalid RDMA target endpoint file");
        require(range.endpoint.qid == qid && range.endpoint.depth == depth && range.endpoint.nsid == nsid,
                "RDMA endpoint geometry differs from requested queue");
        check(io::create_context(options, &context), "create RDMA context");
        mflashkv_endpoint peer{};
        check(io::prepare_link(context, range, &link, &peer), "prepare RDMA link");
        example::save("peer.bin", &peer, sizeof(peer));
        std::fputs("Connect peer.bin on the target, then press Enter.\n", stderr);
        require(std::getchar() != EOF, "missing target connection acknowledgement");
        check(io::activate_link(&link), "activate RDMA link");
        const auto& queue = link.remote.nvme;
#else
        (void)endpoint;
        (void)credits;
        example::select_controller(options, device);
        options.nsid = nsid;
        options.queue_id = qid;
        options.queue_depth = depth;
        check(io::create_context(options, &context), "create direct context");
        check(io::prepare_link(context, range, &link), "prepare direct link");
        check(io::activate_link(&link), "activate direct link");
        const auto& queue = link.queue;
#endif
        require(queue.qid == qid && queue.depth == depth && queue.nsid == nsid &&
                queue.block_count == range.block_count && queue.first_block == first, "active queue geometry differs");

        const auto capacity = statuses.size();
        check(hipMalloc(&allocation, expected.size() + kBlockBytes - 1));
        const auto addr = reinterpret_cast<uintptr_t>(allocation);
        destination = reinterpret_cast<uint8_t*>((addr + kBlockBytes - 1) & ~uintptr_t(kBlockBytes - 1));
        check(io::register_buffer(context, destination, expected.size(), &buffer), "register GPU slots");
        check(hipMalloc(&requests, capacity * sizeof(*requests)));
        check(hipHostMalloc(&host_requests, capacity * sizeof(*host_requests)));
        check(hipHostMalloc(&host_count, sizeof(*host_count)));
        // Reuse one pinned D2H verification buffer for all batches, including guard slots.
        check(hipHostMalloc(&received, expected.size()));
        check(hipMalloc(&status, capacity * sizeof(*status)));
        check(hipMalloc(&count, sizeof(*count)));
        check(hipMalloc(&descriptor, sizeof(*descriptor)));
        const IoBatch batch{link.device, {requests, count, static_cast<uint32_t>(capacity)}, status};
        check(hipMemcpy(descriptor, &batch, sizeof(batch), hipMemcpyHostToDevice));
        // Warm the launch path outside the replay. An empty batch submits no NVMe commands.
        check(hipMemsetAsync(count, 0, sizeof(*count), time.stream));
        time.delay(1);
        check(hipEventRecord(time.start, time.stream));
        check(io::submit_batches(descriptor, 1, time.stream, Operation::Read), "warm up submit");
        check(hipEventRecord(time.issued, time.stream));
        check(io::finish_batches(descriptor, 1, time.stream), "warm up finish");
        check(hipEventRecord(time.done, time.stream));
        check(hipStreamSynchronize(time.stream));
    }

    void sample(std::ostream& csv, const Batch& batch, const std::string& mode, unsigned credits) {
        const bool prequeued = mode == "prequeued";
        const bool probe = probe_mode(mode);
        const bool submit_only = mode == "submit" || probe;
        const unsigned pages = batch.source.size();
        const auto slots = 2 * pages + 2;
        const auto bytes = slots * kBlockBytes;
        std::memset(expected.data(), 0xa5, bytes);
        for (unsigned i = 0; i < pages; ++i) {
            std::memcpy(expected.data() + (batch.destination[i] + 1) * kBlockBytes,
                        fixture.data() + batch.source[i] * kBlockBytes, kBlockBytes);
        }
        check(hipMemsetAsync(destination, 0xa5, bytes, time.stream));
        check(hipMemsetAsync(status, 0xff, pages * sizeof(*status), time.stream));
        check(hipStreamSynchronize(time.stream));

        const auto cpu_start = Clock::now();
        for (unsigned i = 0; i < pages; ++i)
            host_requests[i] = {batch.source[i], destination + (batch.destination[i] + 1) * kBlockBytes,
                                buffer.view.lkey};
        *host_count = pages;
        check(hipMemcpyAsync(requests, host_requests, pages * sizeof(*requests), hipMemcpyHostToDevice, time.stream));
        check(hipMemcpyAsync(count, host_count, sizeof(*count), hipMemcpyHostToDevice, time.stream));
#ifndef LATENCY_RDMA
        if (probe)
            chain.reset(time.stream, host_requests, pages, fixture.data());
#endif
        if (prequeued) {
            time.delay(4);
            check(hipEventRecord(time.gate, time.stream));
        }
        // The host submit-to-ready interval excludes the async uploads and
        // has no HIP event between the two launches.
        if (submit_only)
            check(hipStreamSynchronize(time.stream));
        else
            check(hipEventRecord(time.start, time.stream));
        const auto submit_start = submit_only ? Clock::now() : cpu_start;
        bool gate_held = false;
#ifndef LATENCY_RDMA
        if (probe) {
            chain.launch(time.stream, descriptor, mode == "host-gated");
        } else
#endif
        {
            check(io::submit_batches(descriptor, 1, time.stream, Operation::Read), "submit");
            if (!submit_only)
                check(hipEventRecord(time.issued, time.stream));
            check(io::finish_batches(descriptor, 1, time.stream), "finish");
            if (!submit_only)
                check(hipEventRecord(time.done, time.stream));
            if (prequeued) {
                const auto result = hipEventQuery(time.gate);
                gate_held = result == hipErrorNotReady;
                if (!gate_held)
                    check(result);
            }
        }
        check(hipStreamSynchronize(time.stream));
        const double wall = host_us(submit_start);

        const double gpu = submit_only ? 0 : elapsed_us(time.start, time.done);
        const double issue = submit_only ? 0 : elapsed_us(time.start, time.issued);
        check(hipMemcpy(statuses.data(), status, pages * sizeof(*status), hipMemcpyDeviceToHost));
        check(hipMemcpy(received, destination, bytes, hipMemcpyDeviceToHost));
        unsigned page_errors = 0, status_errors = 0;
        for (unsigned i = 0; i < slots; ++i) {
            page_errors += std::memcmp(received + i * kBlockBytes,
                                       expected.data() + i * kBlockBytes, kBlockBytes) != 0;
        }
        for (unsigned i = 0; i < pages; ++i) {
            const auto& result = statuses[i];
            status_errors += result.code != IoCode::Success || result.nvme_sct || result.nvme_sc;
        }
        io::DeviceLink snapshot{};
        check(hipMemcpy(&snapshot, link.device, sizeof(snapshot), hipMemcpyDeviceToHost));
        const auto& stats = snapshot.statistics;
        const auto submitted = stats.nvme_submitted - previous.nvme_submitted;
        const auto waves = stats.sq_doorbells - previous.sq_doorbells;
        const auto cq = stats.cq_doorbells - previous.cq_doorbells;
        const auto failures = stats.failures - previous.failures;
        uint64_t payload = 0, rdma = 0, polls;
#ifdef LATENCY_RDMA
        payload = stats.data_reads - previous.data_reads;
        rdma = stats.rdma_ops - previous.rdma_ops;
        polls = stats.cq_reads - previous.cq_reads;
#else
        (void)credits;
        polls = stats.cq_polls - previous.cq_polls;
#endif
        previous = stats;
        csv << batch.seed << ',' << batch.rep << ',' << pages << ',';
        if (submit_only)
            csv << ",,";
        else
            csv << gpu << ',' << issue << ',';
        if (mode == "eager")
            csv << wall;
        csv << ',' << submitted << ',' << waves << ',' << cq << ',' << polls << ',' << payload << ','
            << rdma << ',' << failures << ',' << page_errors << ',' << status_errors
            << ',' << mode << ',';
        if (prequeued)
            csv << gate_held;
#ifndef LATENCY_RDMA
        if (probe) {
            const auto t = chain.verify(host_requests, pages, fixture.data());
            const double us_per_tick = 1000.0 / time.khz;
            csv << ',' << (t.ready - t.begin) * us_per_tick
                << ',' << (t.consumed - t.begin) * us_per_tick << ',' << wall;
        } else
#endif
        if (submit_only)
            csv << ',' << wall;
        csv << '\n';
        require(!page_errors && !status_errors && !failures, "GPU bytes or NVMe status mismatch");
        require(submitted == pages && waves == (pages + depth - 2) / (depth - 1) &&
                snapshot.state.submit.count == 0, "NVMe counters or wave mismatch");
#ifdef LATENCY_RDMA
        require(payload == pages && cq == waves && snapshot.rd_atomic == credits, "RDMA counter mismatch");
#else
        require(cq >= waves && cq <= pages, "direct CQ doorbell counter mismatch");
#endif
        require(std::isfinite(issue) && std::isfinite(gpu) && issue >= 0 && issue <= gpu && gpu <= wall,
                "inconsistent timing intervals");
        require(!prequeued || gate_held, "GPU timing gate completed before host finished enqueueing");
    }
};
} // namespace

int main(int argc, char** argv) try {
    umask(0077);
    if (argc == 3 && std::string(argv[1]) == "--clock-check") {
        clock_check(number(argv[2], INT32_MAX));
        return 0;
    }
    constexpr int base_args = 10;
#ifdef LATENCY_RDMA
    constexpr bool rdma = true;
#else
    constexpr bool rdma = false;
#endif
    if (argc != base_args + (rdma ? 2 : 0)) {
        std::cerr << "usage: " << argv[0] << " --clock-check GPU\n"
                  << "       " << argv[0] << " GPU " << (rdma ? "HCA" : "CONTROLLER_OR_TARGET")
                  << " QID QD NSID FIRST_4K_BLOCK FIXTURE PLAN eager|prequeued|submit"
                  << (rdma ? " TARGET_ENDPOINT RD_ATOMIC" : "|host-gated|stream|graph") << '\n';
        return 2;
    }
    const unsigned gpu = number(argv[1], INT32_MAX);
    const unsigned qid = number(argv[3], UINT16_MAX);
    const unsigned depth = number(argv[4], MFLASHKV_IO_DEPTH);
    const unsigned nsid = number(argv[5]);
    const uint64_t first_block = number(argv[6], UINT64_MAX);
    const std::string mode = argv[9];
    const unsigned credits = rdma ? number(argv[11], 16) : 0;
    require(qid && nsid && depth >= 2 && (!rdma || credits), "invalid queue geometry or read credits");
    require(mode == "eager" || mode == "prequeued" || mode == "submit" || probe_mode(mode),
            "unsupported timing mode for this backend");
    require(!std::ifstream("samples.csv") && !std::ifstream("samples.partial.csv"),
            "sample output exists, use a fresh run directory");
    require(!rdma || !std::ifstream("peer.bin"), "peer.bin exists, use a fresh run directory");
    const auto fixture = load_fixture(argv[7]);
    const auto plan = load_plan(argv[8], fixture.size() / kBlockBytes);
    size_t max_pages = 0;
    for (const auto& batch : plan)
        max_pages = std::max(max_pages, batch.source.size());

    {
        Sweep sweep(gpu, fixture, max_pages, depth);
        sweep.open(gpu, argv[2], qid, nsid, first_block, rdma ? argv[10] : nullptr, credits);
#ifndef LATENCY_RDMA
        if (probe_mode(mode))
            sweep.chain.open(sweep.time.stream, sweep.descriptor, max_pages, mode == "graph");
#endif
        char bdf[20]{};
        check(hipDeviceGetPCIBusId(bdf, sizeof(bdf), gpu));
        std::cout << "gpu_bdf=" << bdf << " wall_clock_khz=" << sweep.time.khz
                  << " qid=" << qid << " depth=" << depth << " nsid=" << nsid
                  << " first_block=" << first_block << " source_pages=" << fixture.size() / kBlockBytes
                  << " rd_atomic=" << credits << " timing=" << mode << '\n';
        std::ofstream csv("samples.partial.csv");
        require(bool(csv), "cannot create samples.partial.csv");
        csv << "seed,rep,pages,gpu_batch_us,gpu_issue_us,cpu_ready_us,nvme_pages,sq_waves,cq_doorbells,cq_polls,"
               "rdma_payload_reads,rdma_ops,link_failures,page_errors,status_errors,timing,gate_held";
        if (probe_mode(mode))
            csv << ",gpu_ready_us,gpu_consumed_us,cpu_observed_us";
        else if (mode == "submit")
            csv << ",cpu_submit_us";
        csv << '\n' << std::setprecision(9);
        for (const auto& batch : plan)
            sweep.sample(csv, batch, mode, credits);
        csv.close();
        require(bool(csv), "sample output failed");
    }
    require(std::rename("samples.partial.csv", "samples.csv") == 0, "cannot publish validated samples");
    std::cout << "PASS batches=" << plan.size() << '\n';
    return 0;
} catch (const std::exception& error) {
    std::cerr << "ERROR: " << error.what() << '\n';
    return 1;
}
