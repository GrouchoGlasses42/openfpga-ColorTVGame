# Rally games (content IDs 0-13). Included by the Makefile.
#
#   sim-tennis (Makefile)  rtl/tennis_logic.sv vs TennisB, all IDs/options/opponent modes
#   sim-render (Makefile)  rtl/rally_scene.sv + rtl/rally_render.sv vs Renderer::render_tennis
#                          (plus the scene's arithmetic for every input value)
#   sim-rally              rtl/rally_game.sv (rally_opponent + tennis_logic) vs the core.cpp
#                          rally glue: Opponent, RallyDifficulty and TennisB
#   sim-rally-demo         rtl/rally_game.sv previews vs ctg::Demo (demo.cpp), interleaved
#                          with real matches on the same instance
#   sim-rally-math         the division-free arithmetic of tennis_logic / rally_opponent /
#                          rally_scene, exhaustively: the RTL functions themselves (extracted
#                          from the sources between "pure arithmetic" markers) and the
#                          generated hockey_x / hockey_y thresholds
SIM_TARGETS += sim-rally sim-rally-demo sim-rally-math

sim-rally:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module rally_game \
	     rtl/rally_game.sv rtl/rally_opponent.sv rtl/tennis_logic.sv sim/tennis_test.cpp /work/$(UPSTREAM_SRC)/tennis_b.cpp \
	     -CFLAGS '-std=c++17 -O2 -DRALLY_GAME -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vrally_game"

RALLY_DEMO_SOURCES = $(addprefix /work/$(UPSTREAM_SRC)/,demo.cpp opponent.cpp tennis_b.cpp shooting.cpp racing.cpp block_kuzushi.cpp)

sim-rally-demo:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module rally_game \
	     rtl/rally_game.sv rtl/rally_opponent.sv rtl/tennis_logic.sv sim/rally_demo_test.cpp $(RALLY_DEMO_SOURCES) \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vrally_game $(RALLY_DEMO_ARGS)"

.PHONY: sim-rally sim-rally-demo sim-rally-math

# The "pure arithmetic" sections of the RTL become include files for sim/rally_math_top.sv.
RALLY_MATH_SECTION = '/pure arithmetic: sim-rally-math/,/end of pure arithmetic/p'

sim-rally-math:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "mkdir -p /tmp/inc && sed -n $(RALLY_MATH_SECTION) rtl/tennis_logic.sv > /tmp/inc/rally_math_tennis.svh && \
	     sed -n $(RALLY_MATH_SECTION) rtl/rally_scene.sv > /tmp/inc/rally_math_scene.svh && \
	     verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj -I/tmp/inc --top-module rally_math_top \
	     sim/rally_math_top.sv sim/rally_math_test.cpp \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vrally_math_top"
