# Sound: rtl/audio_engine.sv vs ctg::Audio, and rtl/i2s_out.sv decoded back.
SIM_TARGETS += sim-audio sim-i2s

# Hardware audio engine vs Audio::render, every sample of every frame plus the
# racing timers and the internal state at each frame boundary.
sim-audio:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) --public-flat-rw -Mdir /tmp/obj --top-module audio_engine \
	     rtl/audio_engine.sv sim/audio_test.cpp /work/$(UPSTREAM_SRC)/audio.cpp \
	     -CFLAGS '-std=c++17 -O2 -I/work/$(UPSTREAM_SRC)' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vaudio_engine"

# audio_engine -> i2s_out: I2S timing checks and the decoded stream vs the engine.
sim-i2s:
	docker run --rm -v "$(CURDIR)":/work:ro -w /work --entrypoint bash $(VERILATOR_IMAGE) -c \
	    "verilator $(VERILATOR_FLAGS) -Mdir /tmp/obj --top-module audio_i2s_top \
	     sim/audio_i2s_top.sv rtl/audio_engine.sv rtl/i2s_out.sv sim/i2s_test.cpp \
	     -CFLAGS '-std=c++17 -O2' 2>&1 | grep -E '^%(Warning|Error)|error:'; \
	     /tmp/obj/Vaudio_i2s_top"

.PHONY: sim-audio sim-i2s
