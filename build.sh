#!/usr/bin/env bash
# Builds the bitstream with Gowin EDA (found at $GOWIN_HOME, default
# ~/gowin/IDE; built with V1.9.11.03 Education): impl/pnr/pcat.fs. The log
# goes to build/build.log; the utilisation and timing summaries are printed
# at the end.
#
# Usage: build.sh [--syn]
#   --syn   synthesis only (impl/gwsynthesis)
set -euo pipefail
cd "$(dirname "$0")"

if [ ! -d cache/jtopl ]; then
    scripts/fetch.sh jtopl
fi
make -s -C sim ucode
mkdir -p build
# The microcode's ROM images are read relative to the directory gw_sh runs in
cp build/ucode/ucode0.hex build/ucode/ucode1.hex build/ucode/optab.hex .
trap 'rm -f ucode0.hex ucode1.hex optab.hex' EXIT
if [ "${1-}" = --syn ]; then
    export PC_SYN_ONLY=1
fi
tools/gw_sh.sh build.tcl > build/build.log 2>&1 || true
if grep -qE "^ERROR " build/build.log; then
    grep -E "^ERROR " build/build.log >&2
    echo "Gowin reported errors, see build/build.log" >&2
    exit 1
fi
if [ -n "${PC_SYN_ONLY-}" ]; then
    echo "synthesis done: impl/gwsynthesis/pcat_syn.rpt.html"
    exit 0
fi
if [ ! -e impl/pnr/pcat.fs ]; then
    echo "no bitstream after the build, see build/build.log" >&2
    exit 1
fi
sed -n '/3. Resource Usage Summary/,/4. I\/O Bank Usage Summary/p' impl/pnr/pcat.rpt.txt | grep -E "Logic  |Register  |CLS|BSRAM  |DSP  "
python3 -I - <<'PY'
import html, re
t = html.unescape(re.sub(r"<[^>]*>", " ", open("impl/pnr/pcat_tr_content.html", errors="ignore").read()))
m = re.search(r"Max Frequency Summary:(.*?)(?:No timing paths|Total Negative Slack)", t, re.S)
rows = re.findall(r"\d+\s+(\S+)\s+([\d.]+)\(MHz\)\s+([\d.]+)\(MHz\)", m.group(1)) if m else []
# (clk, clk_mem and clk_cpu are declared above their real 25.2, 100.8 and 50.4
# MHz in top.sdc, for better placement: they must meet the real frequencies)
REAL = {"clk": 25.2, "clk_mem": 100.8, "clk_cpu": 50.4}
bad = False
for name, want, got in rows:
    need = REAL.get(name, float(want))
    ok = float(got) >= need
    bad |= not ok
    asked = f" (asked {want})" if name in REAL else ""
    print(f"  clock {name}: {need} MHz wanted{asked}, {got} MHz met" + ("" if ok else "  ** TIMING NOT MET **"))
raise SystemExit(1 if bad or not rows else 0)
PY
echo "bitstream: impl/pnr/pcat.fs"
