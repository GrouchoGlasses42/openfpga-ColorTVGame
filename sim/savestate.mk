# Save states, Pocket side: rtl/savestate_apf.sv (APF save / load handshake and
# the dual-clock blob buffer) with both clocks. The core side (savestate_ctrl
# and the register chains) is checked end to end in sim-core.
SIM_TARGETS += sim-savestate-apf

sim-savestate-apf:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Wno-MULTIDRIVEN -Mdir /tmp/obj --top-module savestate_apf \
	     rtl/savestate_apf.sv sim/savestate_apf_test.cpp 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vsavestate_apf"

.PHONY: sim-savestate-apf
