ROOT := ../..
HIPCC ?= hipcc
# A built ROCm/rocm-xio tree: its rdma-ep provides the GPU-resident queue pair
# and its nvme-ep the queue pair on a local SSD.
XIO ?= $(HOME)/rocm-xio
XIO_BUILD ?= $(XIO)/build
XIO_LIB ?= $(XIO_BUILD)/librocm-xio.a
# rocm-xio's queue pair layout depends on the RDMA providers it was built
# with, so this build takes the same provider defines from its CMake cache.
XIO_DEFS ?= $(shell sed -n -e 's/^\(GDA_[A-Z0-9]*\):BOOL=ON$$/-D\1/p' \
	-e 's/^\(IONIC_FW_VERSION\):STRING=\(.*\)$$/-D\1=\2/p' $(XIO_BUILD)/CMakeCache.txt 2>/dev/null)
XIO_INCLUDES ?= -I$(XIO)/src/include -I$(XIO)/src/common -I$(XIO)/src/endpoints/rdma-ep -I$(XIO)/src/endpoints/nvme-ep \
	$(if $(wildcard $(XIO_BUILD)/_deps/rdma-core/install/include),-I$(XIO_BUILD)/_deps/rdma-core/install/include)
XIO_LIBS ?= -lhsa-runtime64 -lhsakmt -ldl -lpthread
# GPU architectures to generate code for, space separated.
ARCH ?= native
# Largest queue depth a link may use (storage sizing); each link runs at the
# depth its endpoint reports (256, 512, 1024 or 2048, at most DEPTH).
DEPTH ?= 2048
empty :=
space := $(empty) $(empty)
BUILD ?= $(ROOT)/build/hip/$(subst $(space),+,$(strip $(ARCH)))/d$(DEPTH)
# Keep the public layout and SDK headers in sync with every caller.
override CPPFLAGS += -I$(ROOT)/include $(XIO_INCLUDES) $(XIO_DEFS) -DMFLASHKV_IO_DEPTH=$(DEPTH)
# rocm-xio's device code is linked into the kernels at the final link (-fgpu-rdc).
HIPFLAGS := -x hip -std=c++17 -O2 -Wall -Wextra -fPIC -fgpu-rdc $(addprefix --offload-arch=,$(ARCH)) -MMD -MP
OBJECTS := $(addprefix $(BUILD)/,host.o batch_kernels.o direct_host.o direct_kernels.o)

EXAMPLES := $(addprefix $(BUILD)/,read write direct_read direct_write direct_bench direct_sliding direct_latency_bench rdma_latency_bench)

.PHONY: all
all: $(BUILD)/libmflashkv_hip.a $(EXAMPLES)
$(BUILD):
	mkdir -p $@

# Record the effective configuration even with a caller-supplied BUILD.
# A single stamp per phase also handles A -> B -> A in the same directory.
# Compiler-generated .d files track edits to headers within a checkout.
COMPILE_CONFIG := $(BUILD)/.compile-config
LINK_CONFIG := $(BUILD)/.link-config
quote = '$(subst ','"'"',$(1))'
compiler := $(shell command -v $(firstword $(HIPCC)))
# Also detect replacement of the enqueue header and archive with preserved mtimes.
digest = $(firstword $(shell sha256sum $(call quote,$(1)) 2>/dev/null))
compile_inputs := $(HIPCC) $(realpath $(compiler)) $(realpath $(XIO)) $(realpath $(XIO_BUILD)) \
	$(call digest,$(XIO)/src/include/xio.h) $(CPPFLAGS) $(HIPFLAGS)
link_inputs := $(HIPCC) $(LDFLAGS) $(XIO_LIB) $(realpath $(XIO_LIB)) $(call digest,$(XIO_LIB)) $(XIO_LIBS) $(LDLIBS)
.PHONY: FORCE
FORCE:
$(COMPILE_CONFIG): private inputs := $(compile_inputs)
$(LINK_CONFIG): private inputs := $(link_inputs)
$(COMPILE_CONFIG) $(LINK_CONFIG): FORCE | $(BUILD)
	@set -e; tmp="$@.$$$$"; trap 'rm -f "$$tmp"' EXIT; \
	printf '%s\n' $(call quote,$(inputs)) > "$$tmp"; \
	cmp -s "$$tmp" "$@" || mv -f "$$tmp" "$@"

$(BUILD)/%.o: %.cc Makefile $(COMPILE_CONFIG) | $(BUILD)
	$(HIPCC) $(CPPFLAGS) $(HIPFLAGS) -c $< -o $@
$(BUILD)/%.o: %.hip Makefile $(COMPILE_CONFIG) | $(BUILD)
	$(HIPCC) $(CPPFLAGS) $(HIPFLAGS) -c $< -o $@
$(BUILD)/%.o: $(ROOT)/examples/hip/%.cc Makefile $(COMPILE_CONFIG) | $(BUILD)
	$(HIPCC) $(CPPFLAGS) $(HIPFLAGS) -c $< -o $@
$(BUILD)/libmflashkv_hip.a: $(OBJECTS)
	$(RM) $@
	$(AR) rcs $@ $^

$(BUILD)/direct_latency_bench.o $(BUILD)/rdma_latency_bench.o: $(ROOT)/examples/hip/latency_bench.hip Makefile $(COMPILE_CONFIG) | $(BUILD)
	$(HIPCC) $(CPPFLAGS) $(HIPFLAGS) $(if $(filter $(BUILD)/rdma_latency_bench.o,$@),-DLATENCY_RDMA) -c $< -o $@

$(EXAMPLES): $(BUILD)/%: $(BUILD)/%.o $(BUILD)/libmflashkv_hip.a $(XIO_LIB) $(LINK_CONFIG)
	$(HIPCC) --hip-link -fgpu-rdc $(addprefix --offload-arch=,$(ARCH)) $(LDFLAGS) $(filter-out $(LINK_CONFIG),$^) $(XIO_LIBS) $(LDLIBS) -o $@

-include $(wildcard $(BUILD)/*.d)
