# Color TV-Game for Analogue Pocket: native FPGA core.
#
#   make sim        Verilator tests against the Color TV-Game Simulator (C++ reference)
#   make savestate  regenerate the save-state chains after changing a module's registers
#   make bitstream  FPGA bitstream (Quartus Prime Lite 21.1.1 in Docker)
#   make package    SD card layout in build/sdcard/ and a zip in build/
#
# Tools run in pinned Docker images; nothing is installed on the host.

AUTHOR      ?= groucho
# The core's shortname: shown in the Pocket's recently played list, and part of
# the core folder name (Cores/<AUTHOR>.<CORE_NAME>). Keep it to letters and
# digits: "1977. Color TV-Game" was tried and misbehaved on the Pocket.
CORE_NAME   ?= ColorTVGame
CORE_ID      = $(AUTHOR).$(CORE_NAME)
PLATFORM_ID  = colortvgame
VERSION     ?= 0.2.0

UPSTREAM        = third_party/color-tv-game-simulator
UPSTREAM_SRC    = $(UPSTREAM)/src
QUARTUS_IMAGE   = ghcr.io/drizzt/quartus@sha256:b5b0f0b7af271a0b9e9adc0cad59ff773d8690742a1426500fd71056d2c09787
VERILATOR_IMAGE = verilator/verilator@sha256:da7845c38c2ab84133661a1b1e2d717d028fe0bc629cc06c77bb80571e610448

RTL          = $(wildcard rtl/*.sv)
FPGA_SOURCES = $(wildcard fpga/*.qsf fpga/*.qpf fpga/apf/* fpga/core/*.v fpga/core/*.qip fpga/core/*.sdc fpga/core/mf_pllbase/*)

# ---------------------------------------------------------------- simulation
# Verilator builds inside the container's own filesystem (writing its output to
# the bind-mounted repository fails on Docker Desktop for macOS) and runs there.
VERILATOR_FLAGS = --cc --exe --build -j 8 -O3 -Wall -Wno-fatal -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY
REFERENCE_SOURCES = $(addprefix /work/$(UPSTREAM_SRC)/,renderer.cpp graphics.cpp tennis_b.cpp shooting.cpp racing.cpp block_kuzushi.cpp audio.cpp opponent.cpp)

# Each sim/*.mk adds its own sim-<name> targets and appends them to SIM_TARGETS.
SIM_TARGETS = savestate-check sim-render sim-tennis sim-core
-include $(wildcard sim/*.mk)

# ---------------------------------------------------------------- save states
# tools/gen_savestate.py writes the save-state register chains into the RTL,
# from the register lists of the elaborated design (Verilator --json-only on a
# copy of the RTL without the generated code).
SS_DIR = build/savestate
define SAVESTATE_RUN
	rm -rf $(SS_DIR) && mkdir -p $(SS_DIR)
	python3 -I tools/gen_savestate.py strip rtl $(SS_DIR)/rtl
	docker run --rm -v "$(CURDIR)":/work:ro -v "$(CURDIR)/$(SS_DIR)":/out -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator --json-only -Wno-fatal --top-module ctvg_core $(SS_DIR)/rtl/*.sv --json-only-output /out/core.json -Mdir /tmp/obj > /out/verilator.log 2>&1" \
	    || (cat $(SS_DIR)/verilator.log; exit 1)
	python3 -I tools/gen_savestate.py apply $(SS_DIR)/core.json $(SS_DIR)/rtl rtl $(1)
endef

savestate:
	$(call SAVESTATE_RUN,)

savestate-check:
	$(call SAVESTATE_RUN,--check)

# Two lanes: the end-to-end test (sim-core, whose sessions run in parallel)
# next to the module tests one after another. Each target's output goes to
# build/sim-out/<target>.log; a summary follows. sim-core runs its sessions at
# CORE_SCALE percent of their length (25 by default, one save each; make
# sim-full: 100, two saves each).
SIM_LANE = $(filter-out sim-core,$(SIM_TARGETS))
sim:
	@mkdir -p build/sim-out
	@($(MAKE) --no-print-directory sim-core > build/sim-out/sim-core.log 2>&1; echo $$? > build/sim-out/sim-core.rc) & \
	for t in $(SIM_LANE); do \
	    $(MAKE) --no-print-directory $$t > build/sim-out/$$t.log 2>&1; echo $$? > build/sim-out/$$t.rc; \
	done; \
	wait; fail=0; \
	for t in $(SIM_TARGETS); do \
	    if [ "$$(cat build/sim-out/$$t.rc)" = 0 ]; then echo "ok      $$t"; \
	    else echo "FAILED  $$t (build/sim-out/$$t.log)"; tail -15 build/sim-out/$$t.log; fail=1; fi; \
	done; \
	exit $$fail

# The release check: sim with the end-to-end sessions at full length (about an hour).
sim-full:
	$(MAKE) sim CORE_SCALE=100

# Hardware renderer vs Renderer::render_tennis, pixel for pixel.
sim-render:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module render_test_top \
	     sim/render_test_top.sv rtl/rally_scene.sv rtl/rally_render.sv sim/render_test.cpp $(REFERENCE_SOURCES) \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vrender_test_top"

# Hardware Tennis logic vs TennisB::step, full state after every frame.
sim-tennis:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module tennis_logic \
	     rtl/tennis_logic.sv sim/tennis_test.cpp /work/$(UPSTREAM_SRC)/tennis_b.cpp \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vtennis_logic"

# Whole core, clock by clock, against the real libretro core (core.cpp and
# everything it uses) with patches/ applied to a copy of the simulator sources
# in build/sim-upstream: every video frame and audio sample of scripted
# sessions. make sim-core CORE_FILTER=<name part> CORE_SCALE=<percent of frames>
PATCHED_SRC = build/sim-upstream/src
CORE_SOURCES = $(addprefix /work/$(PATCHED_SRC)/,renderer.cpp graphics.cpp tennis_b.cpp shooting.cpp racing.cpp \
    block_kuzushi.cpp audio.cpp opponent.cpp demo.cpp controls.cpp content.cpp generator.cpp preferences.cpp)
CORE_FILTER ?= all
CORE_SCALE ?= 25

$(PATCHED_SRC)/core.cpp: $(wildcard $(UPSTREAM_SRC)/*) $(wildcard patches/*.patch)
	rm -rf build/sim-upstream
	mkdir -p build/sim-upstream
	cp -R $(UPSTREAM_SRC) build/sim-upstream/src
	for p in patches/*.patch; do patch -s -d build/sim-upstream -p1 < $$p || exit 1; done

sim-core: $(PATCHED_SRC)/core.cpp
	mkdir -p build/sim-out
	docker run --rm -v "$(CURDIR)":/work:ro -v "$(CURDIR)/build/sim-out":/out -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module ctvg_core \
	     $(RTL) sim/core_test.cpp $(CORE_SOURCES) \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(PATCHED_SRC) -I/work/$(UPSTREAM)/third_party/libretro' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vctvg_core '$(CORE_FILTER)' $(CORE_SCALE) $(CORE_EXTRA)"

# ---------------------------------------------------------------- bitstream
FPGA_DIR = build/fpga

bitstream: $(FPGA_DIR)/colortvgame.rev

$(FPGA_DIR)/results/ap_core.rbf: $(RTL) $(FPGA_SOURCES) fpga/build.sh
	@mkdir -p $(FPGA_DIR)
	docker run --rm --platform linux/amd64 --cpus 4 --memory 6g \
	    --mount type=bind,source=$(CURDIR),target=/source,readonly \
	    --mount type=bind,source=$(CURDIR)/$(FPGA_DIR),target=/build \
	    $(QUARTUS_IMAGE) bash /source/fpga/build.sh

$(FPGA_DIR)/colortvgame.rev: $(FPGA_DIR)/results/ap_core.rbf
	python3 -I tools/rbf_to_rev.py $< $@

# ---------------------------------------------------------------- packaging
SDCARD   = build/sdcard
CORE_DIR = $(SDCARD)/Cores/$(CORE_ID)

package: $(FPGA_DIR)/colortvgame.rev
	rm -rf $(SDCARD)
	mkdir -p "$(CORE_DIR)" $(SDCARD)/Platforms/_images
	cp pkg/Cores/core/*.json pkg/Cores/core/info.txt pkg/Cores/core/icon.bin "$(CORE_DIR)"/
	sed -i '' -e 's/@AUTHOR@/$(AUTHOR)/g' -e 's/@SHORTNAME@/$(CORE_NAME)/g' -e 's/@VERSION@/$(VERSION)/g' \
	    -e "s/@DATE@/$$(date +%Y-%m-%d)/g" "$(CORE_DIR)"/core.json
	cp $(FPGA_DIR)/colortvgame.rev "$(CORE_DIR)"/colortvgame.rev
	cp pkg/THIRD_PARTY_NOTICES.md "$(CORE_DIR)"/
	cp $(UPSTREAM)/LICENSE "$(CORE_DIR)"/LICENSE-color-tv-game-simulator.txt
	# Game files for the Pocket's file browser: one per sport (7, the simulator's
	# CTG1 files), named "YEAR. TITLE.ctg".
	mkdir -p $(SDCARD)/Assets/$(PLATFORM_ID)/common
	python3 -I tools/name_games.py $(UPSTREAM)/content $(SDCARD)/Assets/$(PLATFORM_ID)/common
	cp pkg/Platforms/$(PLATFORM_ID).json $(SDCARD)/Platforms/
	cp pkg/Platforms/_images/$(PLATFORM_ID).bin $(SDCARD)/Platforms/_images/
	cd $(SDCARD) && rm -f "../$(CORE_ID)_$(VERSION).zip" && zip -qr "../$(CORE_ID)_$(VERSION).zip" .
	@echo "SD card layout in $(SDCARD); zip in build/$(CORE_ID)_$(VERSION).zip"

clean:
	rm -rf build/fpga build/sdcard

.PHONY: sim sim-full savestate savestate-check sim-render sim-tennis sim-core bitstream package clean
