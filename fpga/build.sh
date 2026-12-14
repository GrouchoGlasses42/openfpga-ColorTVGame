#!/bin/bash
# Builds the bitstream inside the Quartus container (ghcr.io/drizzt/quartus,
# Quartus Prime Lite 21.1.1, same pinned image as the NES core).
#   /source  repository root (read-only)    /build  scratch + results
set -euo pipefail
mkdir -p /build/source /build/results
rm -rf /build/source/* /build/results/*
cp -a /source/fpga /source/rtl /build/source/
cd /build/source/fpga
# Every RTL source, so new modules need no project edits.
for f in ../rtl/*.sv; do
    echo "set_global_assignment -name SYSTEMVERILOG_FILE $f"
done > rtl.qip
printf 'Started: %s\n' "$(date -u --iso-8601=seconds)" > /build/results/status.txt
set +e
quartus_sh --flow compile ap_core > /build/results/build.log 2>&1
result=$?
set -e
find output_files -maxdepth 1 -type f \( -name '*.rpt' -o -name '*.summary' \) -exec cp '{}' /build/results/ \;
if grep -E 'Critical Warning' /build/results/build.log > /build/results/critical-warnings.txt; then
    echo "critical warnings, see critical-warnings.txt" >> /build/results/status.txt
    result=1
fi
if [ "$result" -eq 0 ] && grep -q 'Slack : -' output_files/*.sta.summary; then
    echo "timing not met" >> /build/results/status.txt
    result=1
fi
if [ "$result" -eq 0 ]; then cp output_files/ap_core.rbf /build/results/ap_core.rbf; fi
printf 'Exit: %s\nFinished: %s\n' "$result" "$(date -u --iso-8601=seconds)" >> /build/results/status.txt
tail -20 /build/results/build.log
exit "$result"
