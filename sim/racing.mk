# Racing 112 (content ID 15): hardware logic + renderer vs a session of the
# simulator's Racing (the game), Demo (the preview), ctg::Audio and core.cpp's
# glue: full state, both objects' configurations and engines, audio coupling and
# Renderer::render's racing pixels per frame.
# Optional: make sim-racing RACING_RACES=<n> RACING_SAMPLE=<k> RACING_SESSIONS=<m>.
# Defaults: 250 races (12 with every pixel of every frame, 3 seeds that hit
# uniform_int_distribution's retry, all 192 option combinations, then random;
# after the first 12, pixels are compared every 32nd frame and on every start,
# crash, bonus and finish frame), then 40 random sessions (menus with the
# preview and option changes, starts, pauses, restarts, exits, result screens).
RACING_RACES ?= 250
RACING_SAMPLE ?= 32
RACING_SESSIONS ?= 40
sim-racing:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module racing_test_top \
	     sim/racing_test_top.sv rtl/racing_logic.sv rtl/racing_render.sv sim/racing_test.cpp \
	     $(REFERENCE_SOURCES) /work/$(UPSTREAM_SRC)/demo.cpp \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vracing_test_top $(RACING_RACES) $(RACING_SAMPLE) $(RACING_SESSIONS)"

SIM_TARGETS += sim-racing
.PHONY: sim-racing
