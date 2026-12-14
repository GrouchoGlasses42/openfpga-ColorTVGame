# Shooting Game (content ID 14): the core's two hardware logic instances (real
# match and menu preview) + renderer vs the simulator's Shooting class, the
# core.cpp glue, ctg::Demo and Renderer::render_shooting, every frame.
SHOOTING_REFERENCE = $(REFERENCE_SOURCES) /work/$(UPSTREAM_SRC)/demo.cpp

sim-shooting:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module shooting_test_top \
	     sim/shooting_test_top.sv rtl/shooting_logic.sv rtl/shooting_mt19937.sv rtl/shooting_render.sv \
	     sim/shooting_test.cpp $(SHOOTING_REFERENCE) \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vshooting_test_top $(SHOOTING_ARGS)"

SIM_TARGETS += sim-shooting
.PHONY: sim-shooting
