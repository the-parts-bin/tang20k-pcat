#!/usr/bin/env bash
# Downloads SingleStepTests' 80386 real-mode suite (pinned) into
# $PC_CACHE/singlestep/80386 (default cache/): about 600 MB.
set -euo pipefail
cd "$(dirname "$0")/.."
SHA=96d4dca7dca4111928391204e0bec7b15ebae757
dir=${PC_CACHE:-cache}/singlestep/80386
url=https://raw.githubusercontent.com/SingleStepTests/80386/$SHA
mkdir -p "$dir/v1"
for f in 80386.csv revocation_list.txt; do
    [ -f "$dir/$f" ] || curl -sf -o "$dir/$f" "$url/$f"
done
curl -sf "https://api.github.com/repos/SingleStepTests/80386/contents/v1_ex_real_mode?ref=$SHA" |
    python3 -I -c "import json,sys; [print(e['name']) for e in json.load(sys.stdin)]" > "$dir/files.txt"
xargs -P 8 -I{} sh -c "[ -f '$dir/v1/{}' ] || { curl -sf -o '$dir/v1/{}.part' '$url/v1_ex_real_mode/{}' && mv '$dir/v1/{}.part' '$dir/v1/{}'; }" < "$dir/files.txt"
echo "$(ls "$dir/v1" | wc -l) files in $dir/v1"
