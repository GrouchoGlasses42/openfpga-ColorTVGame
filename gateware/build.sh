#!/bin/bash
# Builds the openfpga-litex RISC-V bitstream inside the Quartus container
# (ghcr.io/drizzt/quartus, Quartus Prime Lite 21.1.1, same image as the NES core).
#   /source  third_party/openfpga-litex (read-only)
#   /build   scratch + results
# Source is openfpga-litex master: 0.1.0 plus c21570d, which registers the
# video output (0.1.0 drives video_rgb combinationally, which garbles fine
# horizontal detail on the Pocket screen). The committed LiteX output
# (litex/build/litex/gateware) is the same as 0.1.0's, so CSR addresses match.
set -euo pipefail
project=openFPGA-RISC-V_pocket
mkdir -p /build/source /build/results
rm -rf /build/source/* /build/results/*
cp -a /source/. /build/source/
cd /build/source

# Release build: no SignalTap logic analyzer.
sed -i 's/^set_global_assignment -name ENABLE_SIGNALTAP ON/set_global_assignment -name ENABLE_SIGNALTAP OFF/' projects/$project.qsf
grep -q 'ENABLE_SIGNALTAP OFF' projects/$project.qsf

# litex.v loads its ROM/RAM images with bare file names; make them visible from
# the project directory as well so the BIOS cannot silently end up empty.
cp litex/build/litex/gateware/*.init projects/
# The PRE_FLOW script writes platform/pocket/build_id.mif, but mf_datatable.v
# loads ./apf/build_id.mif relative to the project directory.
ln -s ../platform/pocket projects/apf

find rtl target platform projects litex/build/litex/gateware -type f \
    ! -path 'projects/db/*' ! -path 'projects/incremental_db/*' ! -path 'projects/output_files/*' \
    -exec sha256sum '{}' \; | sort -k2 > /build/results/source-sha256.txt
printf 'Started: %s\n' "$(date -u --iso-8601=seconds)" > /build/results/status.txt

set +e
(cd projects && quartus_sh --flow compile $project) > /build/results/build.log 2>&1
result=$?
set -e

find projects/output_files -maxdepth 1 -type f \( -name '*.rpt' -o -name '*.summary' -o -name '*.smsg' \) -exec cp '{}' /build/results/ \;
# Missing files or memory initialisation problems fail the build, except the
# known, harmless ones: the unused psram sources listed in core.qip, and
# litex_sram.init, which is empty in the repository by design.
if grep -E 'Critical Warning|Warning \(12019\)|Warning \(10850\)' /build/results/build.log \
    | grep -vE 'analogue-pocket-utils/ip/mem/(dual_)?psram\.sv is missing' \
    | grep -vE 'litex\.v\(10370\): number of words \(0\)' \
    | grep -vE 'Critical Warning \(127005\): Memory depth \(64\).*differs from memory depth \(47\)' \
    > /build/results/unexpected-warnings.txt; then
    echo "unexpected warnings, see unexpected-warnings.txt" >> /build/results/status.txt
    result=1
fi
if grep -q 'Slack : -' projects/output_files/*.sta.summary; then
    echo "timing not met" >> /build/results/status.txt
    result=1
fi
if [ "$result" -eq 0 ]; then
    cp projects/output_files/$project.rbf /build/results/riscv.rbf
fi
printf 'Exit: %s\nFinished: %s\n' "$result" "$(date -u --iso-8601=seconds)" >> /build/results/status.txt
tail -30 /build/results/build.log
exit "$result"
