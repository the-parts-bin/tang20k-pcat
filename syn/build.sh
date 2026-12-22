#!/usr/bin/env bash
# Place and route the cpu386 core alone (syn/cpu_top.sv) for its size and
# speed. Prints the resources and the clock it meets.
set -euo pipefail
cd "$(dirname "$0")/.."
make -s -C sim ucode
mkdir -p build/syn
# The ROM images are read relative to the directory gw_sh runs in
cp build/ucode/ucode0.hex build/ucode/ucode1.hex build/ucode/optab.hex .
rm -rf impl
tools/gw_sh.sh syn/cpu.tcl > build/syn/build.log 2>&1 || true
rm -f ucode0.hex ucode1.hex optab.hex
if grep -qE "^ERROR " build/syn/build.log; then grep -E "^ERROR " build/syn/build.log >&2; exit 1; fi
sed -n '/3. Resource Usage Summary/,/4. I\/O Bank Usage Summary/p' impl/pnr/cpu.rpt.txt | grep -E "Logic  |LUT|ALU|Register  |CLS|BSRAM  |DSP  |SSRAM"
python3 -I - <<'PY'
import html, re
t = html.unescape(re.sub(r"<[^>]*>", " ", open("impl/pnr/cpu_tr_content.html", errors="ignore").read()))
m = re.search(r"Max Frequency Summary:(.*?)(?:No timing paths|Total Negative Slack)", t, re.S)
for name, want, got in re.findall(r"\d+\s+(\S+)\s+([\d.]+)\(MHz\)\s+([\d.]+)\(MHz\)", m.group(1) if m else ""):
    print(f"  clock {name}: {got} MHz (constraint {want})")
PY
