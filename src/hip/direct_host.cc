#include "mflashkv/hip_direct.hpp"
#include <hip/hip_runtime.h>
// rocm-xio's nvme-ep: its kernel module creates the queue pair and translates
// GPU memory to the bus addresses the SSD uses.
#include <nvme-ep.h>
#include <xio.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <new>
#include <string>
#include <unistd.h>
#include <vector>

namespace mflashkv::hip::direct::detail {
struct LinkResources {
    IoContext* context = nullptr;
    uint64_t id = 0;
    LinkLifecycle lifecycle = LinkLifecycle::Empty;
    DeviceLink* device = nullptr;
    uint16_t qid = 0;
    bool queue_created = false;
    nvme_queue_info queue{};
};
struct BufferResources {
    uint32_t slot = 0;
    bool registered = false;
};
} // namespace mflashkv::hip::direct::detail

namespace mflashkv::hip::direct {
struct IoContext {
    ContextOptions options{};
    std::string controller, kernel_module;
    uint32_t bdf = 0;
    bool emulated = false;
    Doorbell doorbell{};
    uint32_t lba_bytes = 0;
    uint64_t ns_lbas = 0, wall_clock_hz = 0;
    uint16_t next_qid = 0;
    int nvme_fd = -1;
    BufferMap* buffer_table = nullptr; // device array of kMaxBuffers entries
    bool slots[kMaxBuffers]{};
    bool closing = false;
    uint64_t next_link_id = 1;
    std::vector<std::unique_ptr<detail::LinkResources>> links;
    std::vector<std::unique_ptr<detail::BufferResources>> buffers;
};
} // namespace mflashkv::hip::direct

namespace mflashkv::hip::direct::detail {
static bool known_link(const IoContext* c, const LinkResources* r) {
    return c && r &&
           std::any_of(c->links.begin(), c->links.end(), [r](const auto& p) { return p.get() == r; });
}
static bool known_buffer(const IoContext* c, const BufferResources* r) {
    return c && r &&
           std::any_of(c->buffers.begin(), c->buffers.end(), [r](const auto& p) { return p.get() == r; });
}
static int hip_failure(hipError_t e) {
    if (e == hipSuccess)
        return 0;
    fprintf(stderr, "mflashkv HIP: %s\n", hipGetErrorString(e));
    return e == hipErrorOutOfMemory ? -ENOMEM : -EIO;
}
static int negative(int rc) {
    return rc < 0 ? rc : -EIO;
}
static int upload_slot(IoContext* c, uint32_t slot, const BufferMap& entry) {
    return hip_failure(hipMemcpy(c->buffer_table + slot, &entry, sizeof(entry), hipMemcpyHostToDevice));
}
// Each successful step commits immediately, so a failed release can be retried.
static int release_buffer(IoContext* c, BufferResources* r) {
    if (r->registered) {
        // rocm-xio ends its kernel registration when exportRegVramBuf returns and
        // keeps the DMA mapping for the process, so only the table entry goes.
        if (int rc = upload_slot(c, r->slot, BufferMap{}))
            return rc;
        r->registered = false;
        c->slots[r->slot] = false;
    }
    // Borrowed GPU allocations are never freed here.
    return 0;
}
static int release_link(IoContext* c, LinkResources* r) {
    if (r->queue_created) {
        // The SSD stops using the queue memory here; rocm-xio keeps that
        // memory mapped until the process exits.
        if (int rc = xio::nvme_ep::deleteQueue(c->nvme_fd, r->qid))
            return negative(rc);
        r->queue_created = false;
    }
    if (r->device) {
        if (int rc = hip_failure(hipFree(r->device)))
            return rc;
        r->device = nullptr;
    }
    return 0;
}
static int release_context(IoContext* c) {
    while (!c->links.empty()) {
        if (int rc = release_link(c, c->links.back().get()))
            return rc;
        c->links.pop_back();
    }
    while (!c->buffers.empty()) {
        if (int rc = release_buffer(c, c->buffers.back().get()))
            return rc;
        c->buffers.pop_back();
    }
    if (c->buffer_table) {
        if (int rc = hip_failure(hipFree(c->buffer_table)))
            return rc;
        c->buffer_table = nullptr;
    }
    if (c->nvme_fd >= 0)
        close(c->nvme_fd);
    c->nvme_fd = -1;
    // rocm-xio has no unmap for BAR0 or the bridge buffer; they last for the process.
    return 0;
}
static int open_doorbells(IoContext* c) {
    auto& d = c->doorbell;
    d.bdf = c->bdf;
    const auto path = c->options.doorbells;
    d.use_bridge = path == DoorbellPath::MmioBridge || (path == DoorbellPath::Auto && c->emulated);
    if (d.use_bridge) {
        uint32_t bridge_bdf = 0;
        void* shadow = nullptr;
        if (int rc = xio::detectPciMmioBridgeBdf(&bridge_bdf))
            return negative(rc);
        if (int rc = xio::mapMmioBridgeShadowBuffer(bridge_bdf, &shadow))
            return negative(rc);
        if (int rc = xio::registerMmioBridgeShadowBufferForGpu(shadow, 8192, &d.bridge))
            return negative(rc);
        return d.bridge ? 0 : -EIO;
    }
    void* cpu = nullptr;
    if (int rc = xio::mapPciBar(c->bdf, 0, &cpu, &d.bar0, 8192))
        return negative(rc);
    if (!cpu || !d.bar0)
        return -EIO;
    // CAP.MQES, zero based. A controller given a deeper queue than it supports
    // never completes a command on it.
    const uint32_t entries = uint32_t(*static_cast<const volatile uint64_t*>(cpu) & 0xffff) + 1;
    if (c->options.queue_depth > entries) {
        fprintf(stderr, "mflashkv: queue depth %u exceeds the controller's limit of %u\n",
                c->options.queue_depth, entries);
        return -EINVAL;
    }
    return 0;
}
static int open_controller(IoContext* c) {
    if (!xio::checkKernelModuleLoaded())
        return -ENODEV;
    xio::NvmeDevicePath resolved{};
    if (int rc = xio::resolveNvmeDevicePath(c->controller.c_str(), c->options.nsid, &resolved))
        return negative(rc);
    if (!resolved.controllerPath.empty())
        c->controller = resolved.controllerPath;
    const char* path = c->controller.c_str();
    if (int rc = xio::detectBdfFromDevice(path, &c->bdf))
        return negative(rc);
    if (int rc = xio::detectEmulatedNvme(path, &c->emulated))
        return negative(rc);
    unsigned lba = 0;
    if (int rc = xio::nvme_ep::queryLbaSize(path, c->options.nsid, &lba))
        return negative(rc);
    if (lba != 512 && lba != 1024 && lba != 2048 && lba != 4096)
        return -ENOTSUP;
    c->lba_bytes = lba;
    if (int rc = xio::nvme_ep::queryNamespaceCapacity(path, c->options.nsid, &c->ns_lbas))
        return negative(rc);
    if (c->ns_lbas < kBlockBytes / c->lba_bytes)
        return -ENOTSUP;
    uint16_t top = uint16_t(c->options.queue_id);
    if (!top)
        if (int rc = xio::nvme_ep::queryMaxQueueId(path, &top))
            return negative(rc);
    if (!top)
        return -ENOTSUP;
    c->next_qid = top;
    c->nvme_fd = open(path, O_RDWR | O_CLOEXEC);
    if (c->nvme_fd < 0)
        return -errno;
    return open_doorbells(c);
}
} // namespace mflashkv::hip::direct::detail

namespace mflashkv::hip::direct {
int create_context(const ContextOptions& options, IoContext** out) {
    if (!out || *out || !options.controller || !*options.controller || !options.kernel_module ||
        !*options.kernel_module || options.gpu < 0 || !options.nsid || !options.timeout_ns ||
        options.timeout_ns > INT64_MAX || !valid_queue_depth(options.queue_depth) || options.queue_id > 65535 ||
        options.doorbells > DoorbellPath::MmioBridge)
        return -EINVAL;
    std::unique_ptr<IoContext> owner;
    try {
        owner = std::make_unique<IoContext>();
        owner->controller = options.controller;
        owner->kernel_module = options.kernel_module;
    } catch (const std::bad_alloc&) {
        return -ENOMEM;
    }
    auto* c = owner.get();
    c->options = options;
    c->options.kernel_module = c->kernel_module.c_str();
    if (hipSetDevice(options.gpu) != hipSuccess)
        return -EINVAL;
    int rate = 0;
    int rc = detail::hip_failure(hipDeviceGetAttribute(&rate, hipDeviceAttributeWallClockRate, options.gpu));
    if (!rc && rate <= 0)
        rc = -ENOTSUP;
    if (!rc) {
        c->wall_clock_hz = uint64_t(rate) * 1000; // HIP reports kHz
        rc = detail::open_controller(c);
    }
    c->options.controller = c->controller.c_str();
    void* table = nullptr;
    if (!rc)
        rc = detail::hip_failure(hipMalloc(&table, kMaxBuffers * sizeof(BufferMap)));
    if (!rc) {
        c->buffer_table = static_cast<BufferMap*>(table);
        rc = detail::hip_failure(hipMemset(table, 0, kMaxBuffers * sizeof(BufferMap)));
    }
    if (rc) {
        (void)detail::release_context(c);
        return rc;
    }
    *out = owner.release();
    return 0;
}

int register_buffer(IoContext* c, void* address, size_t bytes, IoBuffer* buffer) {
    if (!c || !address || !buffer || buffer->context || buffer->resources || bytes < kBlockBytes ||
        reinterpret_cast<uintptr_t>(address) % kBlockBytes)
        return -EINVAL;
    if (c->closing)
        return -ESHUTDOWN;
    const uint32_t slot = uint32_t(std::find(c->slots, c->slots + kMaxBuffers, false) - c->slots);
    if (slot == kMaxBuffers)
        return -ENOSPC;
    if (int rc = detail::hip_failure(hipSetDevice(c->options.gpu)))
        return rc;
    // No kernel reads the table while the caller changes registrations.
    if (int rc = detail::hip_failure(hipDeviceSynchronize()))
        return rc;
    detail::BufferResources* r = nullptr;
    try {
        auto owner = std::make_unique<detail::BufferResources>();
        r = owner.get();
        c->buffers.push_back(std::move(owner));
    } catch (const std::bad_alloc&) {
        return -ENOMEM;
    }
    r->slot = slot;
    uint64_t dma = 0;
    int rc = xio::exportRegVramBuf(address, bytes, c->bdf, c->options.kernel_module, &dma, c->emulated);
    if (rc) {
        c->buffers.pop_back();
        return detail::negative(rc);
    }
    r->registered = true;
    c->slots[slot] = true;
    // The SSD is given whole 4 KiB pages, so the range starts on one for it too.
    if (!dma || dma % kBlockBytes)
        rc = -ENOTSUP;
    if (!rc)
        rc = detail::upload_slot(c, slot, BufferMap{static_cast<uint8_t*>(address), bytes, dma});
    if (rc) {
        if (!detail::release_buffer(c, r))
            c->buffers.pop_back();
        return rc;
    }
    buffer->context = c;
    buffer->resources = r;
    buffer->view = {static_cast<uint8_t*>(address), bytes, slot};
    return 0;
}

int unregister_buffer(IoBuffer* buffer) {
    if (!buffer)
        return -EINVAL;
    if (!buffer->context && !buffer->resources)
        return 0;
    auto* c = buffer->context;
    auto* r = buffer->resources;
    if (!detail::known_buffer(c, r))
        return -EINVAL;
    if (int rc = detail::hip_failure(hipSetDevice(c->options.gpu)))
        return rc;
    if (int rc = detail::hip_failure(hipDeviceSynchronize()))
        return rc;
    if (int rc = detail::release_buffer(c, r))
        return rc;
    c->buffers.erase(
        std::find_if(c->buffers.begin(), c->buffers.end(), [r](const auto& p) { return p.get() == r; }));
    buffer->context = nullptr;
    buffer->resources = nullptr;
    buffer->view = {};
    return 0;
}

int prepare_link(IoContext* c, const LinkOptions& options, IoLink* link) {
    if (!c || !link || link->resources || link->context)
        return -EINVAL;
    if (c->closing)
        return -ESHUTDOWN;
    // LinkOptions counts 4 KiB blocks; the namespace reports logical blocks.
    const uint64_t total = c->ns_lbas / (kBlockBytes / c->lba_bytes);
    if (options.first_block >= total || options.block_count > total - options.first_block)
        return -EINVAL;
    if (!c->next_qid)
        return -ENOSPC;
    if (int rc = detail::hip_failure(hipSetDevice(c->options.gpu)))
        return rc;
    detail::LinkResources* r = nullptr;
    try {
        auto owner = std::make_unique<detail::LinkResources>();
        r = owner.get();
        c->links.push_back(std::move(owner)); // ledger owns every subsequent allocation
    } catch (const std::bad_alloc&) {
        return -ENOMEM;
    }
    r->context = c;
    r->id = c->next_link_id++;
    r->qid = c->next_qid--;
    const auto fail = [&](int rc) {
        if (!detail::release_link(c, r))
            c->links.pop_back();
        return rc;
    };
    // An emulated controller cannot reach GPU memory, so its queues stay in host memory.
    const unsigned memory = c->emulated ? 0 : XIO_MEM_MODE_SQ_DEVICE | XIO_MEM_MODE_CQ_DEVICE;
    if (int rc = xio::nvme_ep::createQueue(c->options.controller, c->options.kernel_module, r->qid,
                                           uint16_t(c->options.queue_depth), c->bdf, memory, &r->queue))
        return fail(detail::negative(rc));
    r->queue_created = true;
    DeviceLink initial{};
    initial.link_id = r->id;
    initial.timeout_ns = c->options.timeout_ns;
    initial.wall_clock_hz = c->wall_clock_hz;
    auto& q = initial.queue;
    q.sq = static_cast<volatile nvme::Command*>(r->queue.sq_gpu ? r->queue.sq_gpu : r->queue.sq_virt);
    q.cq = static_cast<volatile nvme::Completion*>(r->queue.cq_gpu ? r->queue.cq_gpu : r->queue.cq_virt);
    if (!q.sq || !q.cq)
        return fail(-EIO);
    q.ssd_id = options.ssd_id;
    q.nsid = c->options.nsid;
    q.qid = r->qid;
    q.depth = c->options.queue_depth;
    q.lba_bytes = c->lba_bytes;
    q.ns_lbas = c->ns_lbas;
    q.first_block = options.first_block;
    q.block_count = options.block_count ? options.block_count : total - options.first_block;
    initial.doorbell = c->doorbell;
    initial.doorbell.sq_offset = xio::nvme_ep::doorbellBase + 2 * r->qid * xio::nvme_ep::doorBellStride;
    initial.doorbell.cq_offset = initial.doorbell.sq_offset + xio::nvme_ep::doorBellStride;
    initial.buffers = c->buffer_table;
    void* device = nullptr;
    if (int rc = detail::hip_failure(hipMalloc(&device, sizeof(DeviceLink))))
        return fail(rc);
    r->device = static_cast<DeviceLink*>(device);
    if (int rc = detail::hip_failure(hipMemcpy(r->device, &initial, sizeof(initial), hipMemcpyHostToDevice)))
        return fail(rc);
    // The caller can launch the first batch on a nonblocking stream.
    if (int rc = detail::hip_failure(hipDeviceSynchronize()))
        return fail(rc);
    r->lifecycle = LinkLifecycle::Prepared;
    link->context = c;
    link->resources = r;
    link->link_id = r->id;
    link->queue = initial.queue;
    link->device = r->device;
    return 0;
}

int activate_link(IoLink* link) {
    if (!link || !detail::known_link(link->context, link->resources))
        return -EINVAL;
    if (link->context->closing)
        return -ESHUTDOWN;
    if (link->resources->lifecycle != LinkLifecycle::Prepared)
        return -EINVAL;
    link->resources->lifecycle = LinkLifecycle::Ready;
    return 0;
}

int query_link_state(const IoLink* link, LinkLifecycle* out) {
    if (!link || !out)
        return -EINVAL;
    if (!link->context && !link->resources) {
        *out = LinkLifecycle::Empty;
        return 0;
    }
    if (!detail::known_link(link->context, link->resources))
        return -EINVAL;
    *out = link->context->closing ? LinkLifecycle::RecoveryRequired : link->resources->lifecycle;
    return 0;
}

int close_link(IoLink* link) {
    if (!link)
        return -EINVAL;
    if (!link->resources && !link->context)
        return 0;
    auto* c = link->context;
    auto* r = link->resources;
    if (!detail::known_link(c, r))
        return -EINVAL;
    r->lifecycle = LinkLifecycle::Closing;
    if (int rc = detail::hip_failure(hipSetDevice(c->options.gpu)))
        return rc;
    if (int rc = detail::hip_failure(hipDeviceSynchronize()))
        return rc;
    if (int rc = detail::release_link(c, r))
        return rc;
    c->links.erase(
        std::find_if(c->links.begin(), c->links.end(), [r](const auto& p) { return p.get() == r; }));
    link->context = nullptr;
    link->resources = nullptr;
    link->device = nullptr;
    link->queue = {};
    link->link_id = 0;
    return 0;
}

int close_context(IoContext** holder) {
    if (!holder)
        return -EINVAL;
    auto* c = *holder;
    if (!c)
        return 0;
    c->closing = true;
    if (int rc = detail::hip_failure(hipSetDevice(c->options.gpu)))
        return rc;
    if (int rc = detail::hip_failure(hipDeviceSynchronize()))
        return rc;
    if (int rc = detail::release_context(c))
        return rc;
    delete c;
    *holder = nullptr;
    return 0;
}
} // namespace mflashkv::hip::direct
