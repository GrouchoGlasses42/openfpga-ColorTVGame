# .ctg loader vs the simulator's content rules, using its shipped .ctg files.
sim-loader:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module ctg_loader \
	     rtl/ctg_loader.sv sim/loader_test.cpp -CFLAGS '-std=c++17 -O2' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vctg_loader"

SIM_TARGETS += sim-loader
.PHONY: sim-loader
