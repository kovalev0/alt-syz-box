#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Exercise the single-object path with GCC and lcov, without QEMU or root.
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
           'a/b.h' 'a/b.gcda' 'a/b.c.orig' "a/b'c.c" 'a/$(cmd).c'; do
    if gcov_check_file_name "$bad" 2>/dev/null; then fail "accepted '$bad'"; fi
done

# Both objects have the same basename. Inline header code must not appear
# in the result even though gcov associates it with the requested object.
for dir in drivers/a drivers/b; do
    mkdir -p "$src/$dir" "$build/$dir" "$GCOV_DEBUGFS$build/$dir"
    echo 'static inline int value(void) { return 7; }' > "$src/$dir/shared.h"
    printf '%s\n' '#include "shared.h"' 'int main(void) { return value() != 7; }' > "$src/$dir/sample.c"
    gcc --coverage -O0 -c "$src/$dir/sample.c" -o "$build/$dir/sample.o"
    gcc --coverage "$build/$dir/sample.o" -o "$work/program"
    "$work/program"
    mv "$build/$dir/sample.gcda" "$GCOV_DEBUGFS$build/$dir/"
done

gcov_check_kernel_file "$file" "$src" "$build"
counter="$GCOV_DEBUGFS$build/drivers/a/sample.gcda"
vm_ssh() {
    [[ $1 == "cat < '$counter'" ]] || fail "unexpected guest command: $1"
    printf 'read\n' >> "$work/reads"
    cat < "$counter"
}

report() { gcov_report_kernel_file "$file" "$src" "$build" "$out" sample; }
report
[[ $(wc -l < "$work/reads") -eq 1 ]] || fail "wrong number of counter reads"
[[ $(grep '^SF:' "$out/coverage.info") == "SF:$src/$file" ]] || fail "wrong source"
grep -q '^DA:2,1' "$out/coverage.info" || fail "missing executed line"
[ -s "$out/coverage-summary.txt" ] || fail "missing summary"

: > "$counter"
if report >/dev/null 2>&1; then fail "accepted empty .gcda"; fi
[ ! -e "$out/coverage.info" ] || fail "stale trace"
rm "$counter"
if report >/dev/null 2>&1; then fail "accepted missing .gcda"; fi
rm "$build/drivers/a/sample.gcno"
if gcov_check_kernel_file "$file" "$src" "$build" 2>/dev/null; then fail "accepted missing notes"; fi
ln -s "$build/drivers/b/sample.gcno" "$build/drivers/a/sample.gcno"
if gcov_check_kernel_file "$file" "$src" "$build" 2>/dev/null; then fail "accepted aliased notes"; fi
echo 'PASS: single-file kernel coverage'
