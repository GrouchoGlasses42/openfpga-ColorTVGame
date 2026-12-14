# Hardware Block Kuzushi (rtl/block_logic.sv + rtl/block_render.sv) vs the
# simulator's BlockKuzushi::step, ctg::Demo (menu previews on the same
# instance) and Renderer::render_block: full state and every pixel after every
# frame.
sim-block:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module block_test_top \
	     sim/block_test_top.sv rtl/block_logic.sv rtl/block_render.sv sim/block_test.cpp $(REFERENCE_SOURCES) \
	     /work/$(UPSTREAM_SRC)/demo.cpp \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vblock_test_top $(BLOCK_ARGS)"

SIM_TARGETS += sim-block
.PHONY: sim-block
