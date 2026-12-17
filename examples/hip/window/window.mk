# Run from src/hip with -f ../../examples/hip/window/window.mk window.
include Makefile
.PHONY: window
window: $(BUILD)/libgraph.so

$(BUILD)/graph.o: $(ROOT)/examples/hip/window/bridge.hip Makefile $(ROOT)/examples/hip/window/window.mk $(COMPILE_CONFIG) | $(BUILD)
	$(HIPCC) $(CPPFLAGS) -I$(ROOT)/examples/hip $(HIPFLAGS) -c $< -o $@

$(BUILD)/libgraph.so: $(BUILD)/graph.o $(BUILD)/libmflashkv_hip.a $(XIO_LIB) $(LINK_CONFIG)
	$(HIPCC) --hip-link -fgpu-rdc $(addprefix --offload-arch=,$(ARCH)) $(LDFLAGS) -shared -fPIC $(filter-out $(LINK_CONFIG),$^) $(XIO_LIBS) $(LDLIBS) -o $@
