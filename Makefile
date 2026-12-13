# Color TV-Game for Analogue Pocket (openfpga-litex RISC-V platform)
#
#   make host       desktop build of the Pocket frontend, for headless testing
#   make test       run the host build and dump a few frames to build/frames/
#   make pocket     RISC-V program: build/pocket/boot.bin
#   make bitstream  FPGA bitstream from openfpga-litex source (Quartus in Docker)
#   make package    SD card layout: build/sdcard/ (and build/<core>.zip)
#
# VIDEO_MODE=320 (default) reprograms the SoC's video timing for native 320x240.
# VIDEO_MODE=266 keeps the SoC's default 266x240 timing and resamples horizontally.

AUTHOR      ?= groucho
# The core's shortname: shown in the Pocket's recently played list, and part of
# the core folder name (Cores/<AUTHOR>.<CORE_NAME>). It contains spaces, so
# every path built from it is quoted below.
CORE_NAME   ?= 1977. Color TV-Game
CORE_ID      = $(AUTHOR).$(CORE_NAME)
PLATFORM_ID  = colortvgame
VERSION     ?= 0.1.0
VIDEO_MODE  ?= 320

UPSTREAM     = third_party/color-tv-game-simulator
# The simulator is compiled from a copy of its src/ with patches/*.patch applied
# in order; the submodule itself stays unmodified.
PATCHES      = $(sort $(wildcard patches/*.patch))
PATCHED_DIR  = build/upstream
UPSTREAM_SRC = $(PATCHED_DIR)/src
UPSTREAM_VERSION := $(shell grep -m1 -o 'ColorTVGameSimulator VERSION [0-9][0-9.]*' $(UPSTREAM)/CMakeLists.txt | cut -d' ' -f3)

CORE_SOURCES = core.cpp content.cpp generator.cpp preferences.cpp \
               tennis_b.cpp shooting.cpp opponent.cpp racing.cpp block_kuzushi.cpp \
               audio.cpp controls.cpp demo.cpp graphics.cpp renderer.cpp
FRONTEND_SOURCES = main.cpp settings.cpp

COMMON_FLAGS = -std=c++17 -O2 -Wall -I$(UPSTREAM_SRC) -I$(UPSTREAM)/third_party/libretro -Ipocket/src \
               -DCORE_VERSION='"$(UPSTREAM_VERSION)"' -DCTVG_FB_WIDTH=$(VIDEO_MODE)

$(PATCHED_DIR)/.stamp: $(PATCHES) $(wildcard $(UPSTREAM)/src/*)
	rm -rf $(PATCHED_DIR)
	mkdir -p $(PATCHED_DIR)
	cp -R $(UPSTREAM)/src $(PATCHED_DIR)/
	for p in $(PATCHES); do echo "applying $$p"; patch -d $(PATCHED_DIR) -p1 --forward --batch --quiet < $$p || exit 1; done
	touch $@

$(CORE_SOURCES:%=$(UPSTREAM_SRC)/%): $(PATCHED_DIR)/.stamp
	@true

patched: $(PATCHED_DIR)/.stamp

# ---------------------------------------------------------------- host build
HOST_CXX ?= c++
HOST_DIR  = build/host
HOST_OBJS = $(CORE_SOURCES:%.cpp=$(HOST_DIR)/core/%.o) $(FRONTEND_SOURCES:%.cpp=$(HOST_DIR)/%.o) $(HOST_DIR)/hw_host.o

host: $(HOST_DIR)/ctvg-host

$(HOST_DIR)/ctvg-host: $(HOST_OBJS)
	$(HOST_CXX) -o $@ $^

$(HOST_DIR)/core/%.o: $(UPSTREAM_SRC)/%.cpp $(PATCHED_DIR)/.stamp
	@mkdir -p $(dir $@)
	$(HOST_CXX) $(COMMON_FLAGS) -MMD -c $< -o $@

$(HOST_DIR)/%.o: pocket/src/%.cpp
	@mkdir -p $(dir $@)
	$(HOST_CXX) $(COMMON_FLAGS) -MMD -c $< -o $@

# Selector idle -> demo; then open Tennis and start a match with player 2 moving.
test: host
	@mkdir -p build/frames
	$(HOST_DIR)/ctvg-host --frames 900 --out build/frames --dump 30,700,900 \
	    --press 120:a --press 160:a --press 300:p2.down:120

# ---------------------------------------------------------------- Pocket build
TOOLCHAIN_DIR ?= $(firstword $(wildcard .toolchain/xpack-riscv-none-elf-gcc-*/bin))
CROSS   ?= $(if $(TOOLCHAIN_DIR),$(TOOLCHAIN_DIR)/,)riscv-none-elf-
RV_CXX   = $(CROSS)g++
RV_CC    = $(CROSS)gcc
OBJCOPY  = $(CROSS)objcopy
SIZE     = $(CROSS)size
RV_ARCH  = -march=rv32imafdc_zicsr_zifencei -mabi=ilp32d
# -funroll-loops: on this CPU each loop iteration costs ~10 cycles (measured), so
# the core's per-pixel fill and copy loops gain a lot from unrolling.
RV_FLAGS = $(RV_ARCH) -funroll-loops -ffunction-sections -fdata-sections
RV_DIR   = build/pocket
RV_OBJS  = $(CORE_SOURCES:%.cpp=$(RV_DIR)/core/%.o) $(FRONTEND_SOURCES:%.cpp=$(RV_DIR)/%.o) \
           $(RV_DIR)/hw_pocket.o $(RV_DIR)/syscalls.o $(RV_DIR)/start.o

pocket: $(RV_DIR)/boot.bin

$(RV_DIR)/boot.bin: $(RV_DIR)/boot.elf
	$(OBJCOPY) -O binary $< $@
	$(SIZE) $<

$(RV_DIR)/boot.elf: $(RV_OBJS) pocket/linker.ld
	$(RV_CXX) $(RV_ARCH) -nostartfiles -T pocket/linker.ld -Wl,--gc-sections -Wl,-Map,$@.map \
	    -Wl,--no-warn-rwx-segments -o $@ $(RV_OBJS) -lstdc++ -lm -lc -lgcc

$(RV_DIR)/core/%.o: $(UPSTREAM_SRC)/%.cpp $(PATCHED_DIR)/.stamp
	@mkdir -p $(dir $@)
	$(RV_CXX) $(COMMON_FLAGS) $(RV_FLAGS) -MMD -c $< -o $@

$(RV_DIR)/%.o: pocket/src/%.cpp
	@mkdir -p $(dir $@)
	$(RV_CXX) $(COMMON_FLAGS) $(RV_FLAGS) -MMD -c $< -o $@

$(RV_DIR)/%.o: pocket/src/%.c
	@mkdir -p $(dir $@)
	$(RV_CC) -O2 -Wall $(RV_FLAGS) -MMD -c $< -o $@

$(RV_DIR)/%.o: pocket/src/%.S
	@mkdir -p $(dir $@)
	$(RV_CC) $(RV_ARCH) -c $< -o $@

# ---------------------------------------------------------------- FPGA bitstream
# BITSTREAM=source (default): openfpga-litex master built locally with Quartus
#   (`make bitstream`), which includes the registered video output fix c21570d.
# BITSTREAM=release: agg23's prebuilt 0.1.0, which garbles fine detail on screen.
BITSTREAM     ?= source
QUARTUS_IMAGE  = ghcr.io/drizzt/quartus@sha256:b5b0f0b7af271a0b9e9adc0cad59ff773d8690742a1426500fd71056d2c09787
GATEWARE_DIR   = build/gateware

bitstream: $(GATEWARE_DIR)/colortvgame.rev

$(GATEWARE_DIR)/results/riscv.rbf: gateware/build.sh
	@mkdir -p $(GATEWARE_DIR)
	docker run --rm --platform linux/amd64 --cpus 4 --memory 6g \
	    --mount type=bind,source=$(CURDIR)/third_party/openfpga-litex,target=/source,readonly \
	    --mount type=bind,source=$(CURDIR)/gateware,target=/tools,readonly \
	    --mount type=bind,source=$(CURDIR)/$(GATEWARE_DIR),target=/build \
	    $(QUARTUS_IMAGE) bash /tools/build.sh

$(GATEWARE_DIR)/colortvgame.rev: $(GATEWARE_DIR)/results/riscv.rbf
	python3 -I gateware/rbf_to_rev.py $< $@

# ---------------------------------------------------------------- packaging
RISCV_RELEASE_URL    = https://github.com/agg23/openfpga-litex/releases/download/0.1.0/agg23.RISCV_0.1.0-2023-12-03.zip
RISCV_RELEASE_SHA256 = e2918d320ec5f64777cd390bb2a689bb064355442fd19fcef8f90924f2cec0fa
RISCV_ZIP            = build/download/agg23.RISCV_0.1.0.zip
SDCARD               = build/sdcard

$(RISCV_ZIP):
	@mkdir -p $(dir $@)
	curl -fL -o $@.tmp $(RISCV_RELEASE_URL)
	echo "$(RISCV_RELEASE_SHA256)  $@.tmp" | shasum -a 256 -c -
	mv $@.tmp $@

ifeq ($(BITSTREAM),release)
CORE_REV = $(RISCV_ZIP)
else
CORE_REV = $(GATEWARE_DIR)/colortvgame.rev
endif

package: $(RV_DIR)/boot.bin $(CORE_REV)
	rm -rf $(SDCARD)
	mkdir -p "$(SDCARD)/Cores/$(CORE_ID)" $(SDCARD)/Platforms $(SDCARD)/Assets/$(PLATFORM_ID)/common
	cp pkg/Cores/core/*.json pkg/Cores/core/info.txt "$(SDCARD)/Cores/$(CORE_ID)"/
	cp pkg/Cores/core/video-$(VIDEO_MODE).json "$(SDCARD)/Cores/$(CORE_ID)"/video.json
	rm -f "$(SDCARD)/Cores/$(CORE_ID)"/video-*.json
	sed -i '' -e 's/@AUTHOR@/$(AUTHOR)/g' -e 's/@SHORTNAME@/$(CORE_NAME)/g' -e 's/@VERSION@/$(VERSION)/g' \
	    -e "s/@DATE@/$$(date +%Y-%m-%d)/g" "$(SDCARD)/Cores/$(CORE_ID)"/core.json
ifeq ($(BITSTREAM),release)
	unzip -p $(RISCV_ZIP) Cores/agg23.RISCV/riscv.rev > "$(SDCARD)/Cores/$(CORE_ID)"/colortvgame.rev
else
	cp $(GATEWARE_DIR)/colortvgame.rev "$(SDCARD)/Cores/$(CORE_ID)"/colortvgame.rev
endif
	cp pkg/Cores/core/icon.bin "$(SDCARD)/Cores/$(CORE_ID)"/icon.bin
	mkdir -p $(SDCARD)/Platforms/_images
	cp pkg/Platforms/$(PLATFORM_ID).json $(SDCARD)/Platforms/
	cp pkg/Platforms/_images/$(PLATFORM_ID).bin $(SDCARD)/Platforms/_images/
	cp $(RV_DIR)/boot.bin $(SDCARD)/Assets/$(PLATFORM_ID)/common/boot.bin
	cp pkg/THIRD_PARTY_NOTICES.md "$(SDCARD)/Cores/$(CORE_ID)"/
	cp $(UPSTREAM)/LICENSE "$(SDCARD)/Cores/$(CORE_ID)"/LICENSE-color-tv-game-simulator.txt
	cp third_party/openfpga-litex/LICENSE "$(SDCARD)/Cores/$(CORE_ID)"/LICENSE-openfpga-litex.txt
	cd $(SDCARD) && rm -f "../$(CORE_ID)_$(VERSION).zip" && zip -qr "../$(CORE_ID)_$(VERSION).zip" .
	@echo "SD card layout in $(SDCARD); zip in build/$(CORE_ID)_$(VERSION).zip"

clean:
	rm -rf build/host build/pocket build/frames build/sdcard $(PATCHED_DIR)

.PHONY: patched host test pocket bitstream package clean
-include $(HOST_OBJS:.o=.d) $(RV_OBJS:.o=.d)
