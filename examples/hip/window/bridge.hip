// Read-only single-flight example. Real I/O requires a private, site-specific
// configuration header and a separately validated exclusive queue and extent.
#include <strings.h>
#ifdef MFLASHKV_GRAPH_SITE
#include MFLASHKV_GRAPH_SITE
#else
#define GRAPH_GPU_BDF ""
#define GRAPH_NVME_BDF 0
#define GRAPH_NAMESPACE_LBAS 0ULL
#endif
#include "direct.hpp"
#include <cerrno>
#include <unistd.h>
#include <set>
namespace direct = mflashkv::hip::direct;
using namespace mflashkv;
#define HIP_TRY(expr) do { auto result=(expr); if(result!=hipSuccess){fprintf(stderr,"%s: %s\n",#expr,hipGetErrorString(result));return -EIO;} } while(0)

static constexpr int N = 768;
struct Binding {
    direct::IoContext* context{};
    direct::IoLink link{};
    direct::IoBuffer registration{};
    uint8_t *payload{};
    uint32_t *map{}, *count{};
    IoRequest *items{};
    IoStatus *status{};
    IoBatch *batch{};
    bool real=false, issued=false;
};
static Binding ctx;
__global__ void build_read_list(const int *ids,const int *size,const uint32_t *map,
                                uint8_t *base,IoRequest *items,IoStatus *status,
                                uint32_t *count, bool real) {
    int i=blockIdx.x*blockDim.x+threadIdx.x;
    // Oversize is a poison count. direct_issue gates submission on capacity.
    if(!i)*count=unsigned(*size)<=N ? unsigned(*size) : N+1;
    if(*size<=0 || *size>N || i>=*size)return;
    unsigned id=ids[i];
    if(id>=N){
        items[i]={262144,nullptr,0};
        status[i]={IoCode::TransportError,0,0,0};
        return;
    }
    items[i]={map[id],base+4096*id,0};
    status[i]={real?IoCode::NotCompleted:IoCode::Success,0,0,0};
}

__global__ void commit_pages(const IoRequest *req,const IoStatus *status,
                             const uint32_t *count,const uint8_t *payload,
                             uint8_t *out,int *errors,unsigned stride) {
    unsigned i=blockIdx.x;
    if(*count>N){
        if(!i && !threadIdx.x)atomicAdd(errors,1);
        return;
    }
    if(i>=*count)return;
    const auto *addr=req[i].address;
    if(addr==nullptr || addr<payload || addr>=payload+N*4096){
        if(!threadIdx.x)atomicAdd(errors,1);
        return;
    }
    bool valid=status[i].code==IoCode::Success;
    if(!valid && !threadIdx.x)atomicAdd(errors,1);
    unsigned key = (addr-payload)/4096;
    unsigned dst = (key/192)*stride + key%192;
    reinterpret_cast<uint4*>(out+4096*dst)[threadIdx.x]=
        valid ? reinterpret_cast<const uint4*>(addr)[threadIdx.x] : uint4{};
}
extern "C" int open_graph_queue(uint64_t first,const uint32_t *map) {
    auto &c=ctx;
    static bool opened=false;
    if(opened || !map || first>UINT64_MAX-262144)return -EINVAL;
    opened=true;  // The queue handle must never be reopened or copied.
    char bdf[32]={};
    int devices=0;
    HIP_TRY(hipGetDeviceCount(&devices));
    HIP_TRY(hipDeviceGetPCIBusId(bdf,sizeof(bdf),0));
    if(devices!=1)return -EXDEV;
    if(first && (!GRAPH_GPU_BDF[0] || !GRAPH_NAMESPACE_LBAS ||
                 strcasecmp(bdf,GRAPH_GPU_BDF)))return -EXDEV;
    std::set<uint32_t> seen;
    for(int i=0;i<N;i++)if(map[i]>=262144 || !seen.insert(map[i]).second)return -EINVAL;
    HIP_TRY(hipMalloc(&c.payload,N*4096));
    HIP_TRY(hipMemset(c.payload,0xa5,N*4096));
    HIP_TRY(hipMalloc(&c.map,sizeof(uint32_t)*N));
    HIP_TRY(hipMemcpy(c.map,map,sizeof(uint32_t)*N,hipMemcpyHostToDevice));
    HIP_TRY(hipMalloc(&c.items,sizeof(IoRequest)*N));
    HIP_TRY(hipMalloc(&c.status,sizeof(IoStatus)*N));
    HIP_TRY(hipMalloc(&c.count,sizeof(uint32_t)));
    HIP_TRY(hipMalloc(&c.batch,sizeof(IoBatch)));
    c.real=first!=0;
    if(c.real){
        direct::ContextOptions opts{};
        opts.target="/dev/mflashkv_target";
        opts.queue_id=1;
        opts.queue_depth=1024;
        direct::LinkOptions range{};
        range.first_block=first;
        range.block_count=262144;
        int rc=direct::create_context(opts,&c.context);
        if(!rc)rc=direct::prepare_link(c.context,range,&c.link);
        if(!rc)rc=direct::activate_link(&c.link);
        if(!rc)rc=direct::register_buffer(c.context,c.payload,N*4096,&c.registration);
        if(rc){int err=direct::close_context(&c.context);return err?err:rc;}
        direct::DeviceLink state{};
        HIP_TRY(hipMemcpy(&state,c.link.device,sizeof(state),hipMemcpyDeviceToHost));
        auto &q=state.queue;
        if(q.first_block!=first||q.block_count!=262144||q.nsid!=1||q.depth!=1024||
           q.lba_bytes!=512||q.qid!=1||q.ns_lbas!=GRAPH_NAMESPACE_LBAS||
           c.registration.view.lkey!=0||state.doorbell.use_bridge||!state.doorbell.bar0||
           state.doorbell.bdf!=GRAPH_NVME_BDF||state.wall_clock_hz!=100000000||
           state.state.nvme.sq_tail||state.state.nvme.cq_head||state.state.nvme.cq_phase!=1)
           return -EXDEV;
    }
    IoBatch desc{c.link.device,{c.items,c.count,N},c.status};
    HIP_TRY(hipMemcpy(c.batch,&desc,sizeof(desc),hipMemcpyHostToDevice));
    return 0;
}
extern "C" int seed_shadow(const void *gold){
    if(ctx.real || !gold || !ctx.payload)return -EINVAL;
    HIP_TRY(hipMemcpy(ctx.payload,gold,N*4096,hipMemcpyHostToDevice));
    return 0;
}
extern "C" int post_read(const int *ids,const int *size,hipStream_t stream){
    auto &c=ctx;
    if(c.issued || !c.payload || !ids || !size)return -EINVAL;
    build_read_list<<<3,256,0,stream>>>(ids,size,c.map,c.payload,c.items,c.status,c.count,c.real);
    HIP_TRY(hipGetLastError());
    c.issued=true;
    return c.real ? direct::submit_batches(c.batch,1,stream,Operation::Read) : 0;
}
extern "C" int complete_read(uint8_t *out,int *errors,unsigned stride,hipStream_t stream){
    auto &c=ctx;
    if(!c.issued || !out || !errors || stride<192 || stride>512)return -EINVAL;
    int rc=c.real?direct::finish_batches(c.batch,1,stream):0;
    if(rc)return rc;
    commit_pages<<<N,256,0,stream>>>(c.items,c.status,c.count,c.payload,out,errors,stride);
    HIP_TRY(hipGetLastError());
    c.issued=false;
    return 0;
}
extern "C" int close_graph_queue(uint64_t *counts) {
    auto &c=ctx;
    if(!counts || !c.payload || c.issued)return -EINVAL;
    HIP_TRY(hipDeviceSynchronize());
    if(c.real){
        direct::DeviceLink state{};
        HIP_TRY(hipMemcpy(&state,c.link.device,sizeof(state),hipMemcpyDeviceToHost));
        auto &s=state.statistics;
        counts[0]=s.nvme_submitted;counts[1]=s.sq_doorbells;counts[2]=s.cq_doorbells;
        counts[3]=s.cq_polls;counts[4]=s.failures;counts[5]=state.queue.qid;
        auto &q=state.state.nvme;
        auto end=s.nvme_submitted;
        if(unsigned(state.state.fault) || state.state.submit.count ||
           q.sq_tail!=end%1024 || q.cq_head!=q.sq_tail ||
           q.cq_phase!=(1^((end/1024)&1)))return -EBUSY;
        int rc=direct::close_context(&c.context);
        if(rc)return rc;
    }

    HIP_TRY(hipFree(c.items));HIP_TRY(hipFree(c.status));HIP_TRY(hipFree(c.count));
    HIP_TRY(hipFree(c.batch));HIP_TRY(hipFree(c.map));HIP_TRY(hipFree(c.payload));
    c.payload=nullptr;
    return 0;
}
__global__ void timepoint(int64_t *data,int col,int n) {
    int64_t tick=wall_clock64();
    int64_t row=data[0];
    if(col==1)data[0]=++row;
    if(row>0 && row<n)data[16*row+col]=tick;
}
extern "C" int stamp(int64_t *data,int col,int n,hipStream_t stream) {
    if(!data || col<1 || col>=16 || n<2)return -EINVAL;
    timepoint<<<1,1,0,stream>>>(data,col,n);
    return hipGetLastError();
}
extern "C" int khz() {
    int k=0;
    HIP_TRY(hipDeviceGetAttribute(&k,hipDeviceAttributeWallClockRate,0));
    return k;
}
