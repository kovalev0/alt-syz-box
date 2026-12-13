#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Exercise kernel source and directory coverage with GCC and lcov, without QEMU or root.
set -euo pipefail

scripts=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../lib/gcov-lib.sh
source "$scripts/lib/gcov-lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
work=$(realpath "$work")
src="$work/linux"
build="$work/build"
out="$work/reports"
GCOV_DEBUGFS="$work/debug/gcov"
file=drivers/a/sample.c

fail() { echo "FAIL: $*" >&2; exit 1; }
for bad in '' '/test.c' 'a/../test.c' 'a/./test.c' 'a//test.c' 'a/*.c' \
           '.' '..' 'a/' 'a/../b' '--keep-vm' "a/b'c.c" 'a/$(cmd).c'; do
    if gcov_check_path_name "$bad" 2>/dev/null; then fail "accepted '$bad'"; fi
done

# All objects have the same basename. Inline header code must not appear
# in the result even though gcov associates it with the requested object.
mkdir -p "$src"
echo 'static inline int value(void) { return 7; }' > "$src/shared.h"
for dir in drivers/a drivers/a/nested drivers/a-next; do
    mkdir -p "$src/$dir" "$build/$dir" "$GCOV_DEBUGFS$build/$dir"
    printf '%s\n' '#include "shared.h"' 'int main(void) { return value() != 7; }' > "$src/$dir/sample.c"
    gcc --coverage -O0 -I"$src" -c "$src/$dir/sample.c" -o "$build/$dir/sample.o"
    gcc --coverage "$build/$dir/sample.o" -o "$work/program"
    "$work/program"
    mv "$build/$dir/sample.gcda" "$GCOV_DEBUGFS$build/$dir/"
done

gcov_check_kernel_path "$file" "$src" "$build"
for bad in drivers/a/other.h drivers/a/other.gcda drivers/a/other.c.orig; do
    touch "$src/$bad"
    if gcov_check_kernel_path "$bad" "$src" "$build" 2>/dev/null; then fail "accepted '$bad'"; fi
done
counter="$GCOV_DEBUGFS$build/drivers/a/sample.gcda"
vm_ssh() {
    [[ $1 == "cat < '$counter'" ]] || fail "unexpected guest command: $1"
    printf 'read\n' >> "$work/reads"
    cat < "$counter"
}

report() { gcov_report_kernel_path "$file" "$src" "$build" "$out" sample; }
report
[[ $(wc -l < "$work/reads") -eq 1 ]] || fail "wrong number of counter reads"
[[ $(grep '^SF:' "$out/coverage.info") == "SF:$src/$file" ]] || fail "wrong source"
grep -q '^DA:2,1' "$out/coverage.info" || fail "missing executed line"
[ -s "$out/coverage-summary.txt" ] || fail "missing summary"

# Run the actual guest snippets in a local shell against the fake debugfs.
dir=drivers/a
nested="$GCOV_DEBUGFS$build/$dir/nested/sample.gcda"
sibling="$GCOV_DEBUGFS$build/drivers/a-next/sample.gcda"
cp "$counter" "$work/top"
cp "$nested" "$work/nested"
cp "$sibling" "$work/sibling"
vm_ssh() { sh -c "$1"; }
gcov_check_kernel_path "$dir" "$src" "$build"
vm_ssh "$(gcov_guest_dir_cmd "$GCOV_DEBUGFS$build/$dir" reset)"
[[ $(cat "$counter") == 1 && $(cat "$nested") == 1 ]] || fail "incomplete reset"
cmp "$sibling" "$work/sibling" || fail "reset outside the requested directory"
cp "$work/top" "$counter"
cp "$work/nested" "$nested"
report_dir() { gcov_report_kernel_path "$dir" "$src" "$build" "$out" sample; }
report_dir
printf 'SF:%s\n' "$src/$dir/sample.c" "$src/$dir/nested/sample.c" | sort > "$work/expected"
grep '^SF:' "$out/coverage.info" | sort > "$work/actual"
cmp "$work/expected" "$work/actual" || fail "unexpected sources in directory report"
[[ $(grep -c '^DA:2,1' "$out/coverage.info") == 2 ]] || fail "missing nested counts"

: > "$nested"
if report_dir >/dev/null 2>&1; then fail "accepted empty nested data"; fi
[ ! -e "$out/coverage.info" ] || fail "stale directory trace"
cp "$work/nested" "$nested"
rm "$build/$dir/nested/sample.gcno"
if report_dir >/dev/null 2>&1; then fail "accepted unmatched nested data"; fi
ln -s "$build/drivers/a-next/sample.gcno" "$build/$dir/nested/sample.gcno"
if report_dir >/dev/null 2>&1; then fail "accepted aliased nested notes"; fi
ln -s "$src/$dir" "$src/alias"
mkdir "$build/alias"
cp "$build/$dir/sample.gcno" "$build/alias/"
if gcov_check_kernel_path alias "$src" "$build" 2>/dev/null; then fail "accepted alias"; fi
mkdir "$src/empty" "$build/empty"
if gcov_check_kernel_path empty "$src" "$build" 2>/dev/null; then fail "accepted empty directory"; fi
rm "$nested" "$counter"
if vm_ssh "$(gcov_guest_dir_cmd "$GCOV_DEBUGFS$build/$dir" reset)" 2>/dev/null; then fail "reset empty tree"; fi
if report_dir >/dev/null 2>&1; then fail "collected empty tree"; fi
echo 'PASS: directory kernel coverage'

: > "$counter"
if report >/dev/null 2>&1; then fail "accepted empty .gcda"; fi
[ ! -e "$out/coverage.info" ] || fail "stale trace"
rm "$counter"
if report >/dev/null 2>&1; then fail "accepted missing .gcda"; fi
rm "$build/drivers/a/sample.gcno"
if gcov_check_kernel_path "$file" "$src" "$build" 2>/dev/null; then fail "accepted missing notes"; fi
ln -s "$build/drivers/a-next/sample.gcno" "$build/drivers/a/sample.gcno"
if gcov_check_kernel_path "$file" "$src" "$build" 2>/dev/null; then fail "accepted aliased notes"; fi
echo 'PASS: single-file kernel coverage'
