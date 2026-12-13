#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Check the host collector without a running container or syz-manager.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
box="$work/test box"
mkdir -p "$box/scripts/tools" "$work/unpacked" "$work/expected"
cp "$root"/{collect-artefacts.sh,project.env} "$box/"
cp "$root/scripts/tools/collect-artefacts.sh" "$box/scripts/tools/"
collect="$box/collect-artefacts.sh"
results="$box/volume/unit-tests"

if "$collect" --unit-tests 2>/dev/null; then exit 1; fi
mkdir -p "$results"/{usb-gadget-tests,kselftests}/reports/html
echo summary > "$results/summary.txt"
echo boot > "$results/vm_boot.log"
for dir in "$results"/*/reports; do
    echo test > "$dir/tests.log"
    touch "$dir"/{report.pdf,build.log,summary.txt,coverage-summary.txt}
    echo html > "$dir/html/index.html"
    ln -s ./index.html "$dir/html/link"
done
cp -a "$results" "$work/expected/"
for dir in "$results"/*/reports; do
    mkdir -p "$dir/../src"
    echo source > "$dir/../src/file.c"
    echo trace > "$dir/coverage.info"
done
cp -a "$results" "$work/original"

if "$collect" --unit-tests --trim-crashes 2>/dev/null; then exit 1; fi
"$collect" --unit-tests
archives=("$box"/volume/*.tar.xz)
[[ ${#archives[@]} == 1 && -s ${archives[0]} ]]
xz -t "${archives[0]}"
tar -xJf "${archives[0]}" -C "$work/unpacked"
diff -r --no-dereference "$work/expected" "$work/unpacked"
diff -r "$work/original" "$results"

"$collect" --unit-tests
archives=("$box"/volume/*.tar.xz)
[[ ${#archives[@]} == 2 ]]
for archive in "${archives[@]}"; do
    if tar -tJf "$archive" | grep '\.tar\.xz$'; then exit 1; fi
done
echo 'PASS: unit-test artefacts'
