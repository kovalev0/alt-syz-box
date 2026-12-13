#!/bin/bash
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Copyright (C) 2026 Vasiliy Kovalev <kovalev@altlinux.org>
#
# gcov-lib.sh — collect kernel gcov data from the guest and render an lcov
# report scoped to a target's sources.
#
# Kernel coverage comes from CONFIG_GCOV_KERNEL: the running kernel and any
# loaded module built against it expose their counters under debugfs at their
# build-time source path. We reset the counters, run the tests, tar the debugfs
# subtree from the guest, then on the host merge those .gcda with the .gcno left
# in the module build directory and hand the pair to lcov/genhtml.
# See Documentation/dev-tools/gcov.rst.

GCOV_DEBUGFS="${GCOV_DEBUGFS:-/sys/kernel/debug/gcov}"

# Staging directory inside the guest for USERSPACE coverage (TARGET_COVERAGE_MODE
# ="userspace"). Unlike kernel/module coverage, an out-of-tree *userspace* tool
# (e.g. the secure_delete srm/sfill/sswap/smem suite) is built with gcc's own
# --coverage: the instrumented binary writes its *.gcda to the filesystem at exit
# via libgcov, not to the kernel's gcov debugfs. The guest driver points libgcov
# here by exporting GCOV_PREFIX=$GCOV_USERSPACE_DIR with GCOV_PREFIX_STRIP large
# enough to flatten the host build path to bare basenames, so the *.gcda land
# directly under this directory and pair cleanly with the host-side *.gcno.
GCOV_USERSPACE_DIR="${GCOV_USERSPACE_DIR:-/root/gcov-out}"

# --- commands intended to run inside the guest (via vm_ssh) ---

# gcov_guest_reset_cmd — shell snippet that zeroes all kernel gcov counters.
gcov_guest_reset_cmd() {
    printf '[ -e %s/reset ] && echo 1 > %s/reset || true' \
        "$GCOV_DEBUGFS" "$GCOV_DEBUGFS"
}

# gcov_guest_tar_cmd BUILD_PREFIX OUT_TGZ — shell snippet (run in the guest)
# that collects the module's .gcda from debugfs into OUT_TGZ.
#
# IMPORTANT: debugfs gcov files report st_size == 0, so `tar`/`cp`, which trust
# the stat size, would archive EMPTY files. We must read their real content with
# `cat < file` (reads to EOF regardless of st_size), stage it as regular files,
# then tar the staging tree. This is the method from Documentation/dev-tools/
# gcov.rst. The .gcno in debugfs are symlinks to the build tree and are not
# needed here (the host side already has the build .gcno). On a miss an empty
# tar is written rather than the whole vmlinux gcov set.
gcov_guest_tar_cmd() {
    local prefix="$1" out="$2"
    local src="${GCOV_DEBUGFS}${prefix}"
    printf '%s' "ST=/tmp/gcov-stage; rm -rf \"\$ST\"; mkdir -p \"\$ST\"; \
find '$src' -name '*.gcda' 2>/dev/null | while IFS= read -r f; do \
r=\"\${f#/}\"; mkdir -p \"\$ST/\${r%/*}\"; cat < \"\$f\" > \"\$ST/\$r\"; done; \
if find \"\$ST\" -name '*.gcda' | grep -q .; then tar czf '$out' -C \"\$ST\" .; \
else tar czf '$out' --files-from /dev/null; fi"
}

# gcov_guest_tar_all_cmd OUT_TGZ — shell snippet (run in the guest) that stages
# EVERY .gcda under the whole gcov debugfs root into OUT_TGZ, preserving the
# debugfs paths. Used for kernel-wide coverage (kselftests): the exact build
# path the kernel recorded under debugfs is not known to the host in advance, so
# instead of guessing a prefix we grab the entire tree and let the host pair each
# .gcda with the .gcno of the matching absolute build path. Same st_size==0
# `cat < file` workaround as gcov_guest_tar_cmd; prints the staged count to
# stderr so the run log shows how much was captured.
gcov_guest_tar_all_cmd() {
    local out="$1" src="$GCOV_DEBUGFS"
    printf '%s' "ST=/tmp/gcov-stage; rm -rf \"\$ST\"; mkdir -p \"\$ST\"; \
find '$src' -name '*.gcda' 2>/dev/null | while IFS= read -r f; do \
r=\"\${f#/}\"; mkdir -p \"\$ST/\${r%/*}\"; cat < \"\$f\" > \"\$ST/\$r\"; done; \
n=\$(find \"\$ST\" -name '*.gcda' 2>/dev/null | wc -l); \
echo \"[guest] staged \$n .gcda from '$src'\" 1>&2; \
if [ \"\$n\" -gt 0 ]; then tar czf '$out' -C \"\$ST\" .; \
else tar czf '$out' --files-from /dev/null; fi"
}

# gcov_guest_tar_userspace_cmd GCDA_DIR OUT_TGZ — shell snippet (run in the
# guest) that collects a USERSPACE target's *.gcda into OUT_TGZ.
#
# These *.gcda were written by libgcov (gcc --coverage) as ordinary files under
# GCDA_DIR (the guest driver's GCOV_PREFIX), so — unlike the debugfs case — their
# st_size is correct and a plain `tar` captures them faithfully; no `cat < file`
# staging is required. We flatten with `-C "$GCDA_DIR" .` so the archive holds
# the bare "./foo.gcda" layout the host-side gcov_report() pairs with the build
# *.gcno of the same basename. On a miss an empty tar is written so the caller's
# extract step has something to open.
gcov_guest_tar_userspace_cmd() {
    local dir="$1" out="$2"
    printf '%s' "if find '$dir' -name '*.gcda' 2>/dev/null | grep -q .; then \
tar czf '$out' -C '$dir' .; else tar czf '$out' --files-from /dev/null; fi"
}

# --- host side ---

# Remove generated results only. Keep the current build and test logs.
gcov_clear_report() {
    local dir="${1:?missing report directory}"
    rm -f -- "$dir"/{coverage.info,coverage.filtered,summary.txt,coverage-summary.txt,report.pdf} &&
        rm -rf -- "$dir/html"
}

# _gcov_render_merged MERGED OUT_DIR COV_PATTERN TITLE — run lcov/genhtml over a
# prepared tree that already holds matching *.gcno and *.gcda side by side, and
# emit coverage.info, summary.txt, coverage-summary.txt, html/ and report.pdf.
# Shared by gcov_report() (per-module) and gcov_report_kernel() (kernel-wide).
_gcov_render_merged() {
    local merged="$1" outdir="$2" pattern="$3" title="${4:-coverage}"
    gcov_clear_report "$outdir" || return 1
    mkdir -p "$outdir/html" || return 1

    # lcov 2.x accepts the richer --ignore-errors set; older lcov does not, so
    # retry with a smaller set and finally with none.
    lcov --capture --directory "$merged" --output-file "$outdir/coverage.info" \
         --rc geninfo_unexecuted_blocks=1 \
         --ignore-errors mismatch,negative,empty,unused,inconsistent,source,gcov 2>/dev/null \
      || lcov --capture --directory "$merged" --output-file "$outdir/coverage.info" \
             --ignore-errors gcov,source,graph 2>/dev/null \
      || lcov --capture --directory "$merged" --output-file "$outdir/coverage.info" 2>/dev/null \
      || { echo "lcov capture failed for $title" >&2; return 1; }

    # Never publish the unfiltered trace if extraction fails or is empty.
    if [ -n "$pattern" ]; then
        local words=() globs=() w
        read -r -a words <<< "${pattern//$'\n'/ }"
        for w in "${words[@]}"; do
            globs+=("*${w}*")
        done
        if [ "${#globs[@]}" -eq 0 ] ||
           ! { lcov --extract "$outdir/coverage.info" "${globs[@]}" \
                    --output-file "$outdir/coverage.filtered" --ignore-errors unused 2>/dev/null ||
               lcov --extract "$outdir/coverage.info" "${globs[@]}" \
                    --output-file "$outdir/coverage.filtered"; } ||
           ! grep -q '^SF:' "$outdir/coverage.filtered"; then
            echo "No coverage matching '$pattern' for $title" >&2
            gcov_clear_report "$outdir"
            return 1
        fi
        mv -f "$outdir/coverage.filtered" "$outdir/coverage.info" || return 1
    fi

    _gcov_render_info "$outdir" "$title"
}

# Shared text, HTML and PDF output for an already scoped tracefile.
_gcov_render_info() {
    local outdir="$1" title="$2"
    if grep -q '^SF:' "$outdir/coverage.info"; then
        lcov --list "$outdir/coverage.info" > "$outdir/summary.txt" 2>/dev/null || true
        lcov --summary "$outdir/coverage.info" > "$outdir/coverage-summary.txt" 2>&1 || return 1
        genhtml "$outdir/coverage.info" --output-directory "$outdir/html" >/dev/null 2>&1 \
            || echo "⚠️  HTML generation failed for $title." >&2

        # report.pdf = the genhtml summary page (index.html) rendered as it looks
        # in a browser. The test log stays separate in tests.log (not embedded).
        local h2p; h2p="$(dirname "${BASH_SOURCE[0]}")/../tools/html-to-pdf.sh"
        if [ -f "$h2p" ] && [ -f "$outdir/html/index.html" ]; then
            bash "$h2p" "$outdir/html/index.html" "$outdir/report.pdf" \
                "$outdir/coverage.info" >/dev/null 2>&1 \
                || echo "⚠️  PDF generation failed for $title." >&2
        fi

        # Surface the line rate on the console.
        local rate
        rate="$(grep -Eo 'lines[^0-9]*[0-9.]+%' "$outdir/coverage-summary.txt" 2>/dev/null \
                 | grep -Eo '[0-9.]+%' | head -1)"
        echo "✅ $title: lines ${rate:-n/a}"
        echo "   text:  $outdir/summary.txt"
        [ -f "$outdir/html/index.html" ] && echo "   HTML:  $outdir/html/index.html"
        [ -f "$outdir/report.pdf" ] && echo "   PDF:   $outdir/report.pdf"
        return 0
    fi

    echo "⚠️  lcov produced no data for $title." >&2
    return 1
}

# Check syntax before the env step. The kernel tree may not exist yet.
gcov_check_path_name() {
    local path="$1"
    if [[ $path == -* || ! $path =~ ^[a-zA-Z0-9_+.-]+(/[a-zA-Z0-9_+.-]+)*$ ||
          /$path/ == */../* || /$path/ == */./* ]]; then
        echo "Expected a relative kernel .c file or directory: $path" >&2
        return 1
    fi
}

# Resolve both trees after the env step. Refuse aliases outside the trees,
# missing notes, and paths that would need quoting in the remote command.
gcov_check_kernel_path() {
    local path="$1" src="$2" build="$3" source_path notes
    gcov_check_path_name "$path" || return 1
    source_path="$src/$path"
    if [[ ! -e $source_path || $(realpath -e -- "$source_path") != "$source_path" ]]; then
        echo "Kernel source unavailable or non-canonical: $source_path" >&2
        return 1
    fi
    if [[ $GCOV_DEBUGFS$build == *"'"* ]]; then
        echo "Unsupported quote in gcov debugfs or build path" >&2
        return 1
    fi
    if [[ -d $source_path ]]; then
        notes="$build/$path"
        if [[ -d $notes && $(realpath -e -- "$notes") == "$notes" &&
              -n $(find "$notes" -type f -name '*.gcno' -size +0c -print -quit) ]]; then
            return 0
        fi
    elif [[ -f $source_path && $path == *.c ]]; then
        notes="$build/${path%.c}.gcno"
        if [[ -s $notes && -f $notes && $(realpath -e -- "$notes") == "$notes" ]]; then
            return 0
        fi
    else
        echo "Expected a kernel .c file or directory: $path" >&2
        return 1
    fi
    echo "No matching gcov notes: $notes. Check Kconfig and rebuild with env." >&2
    return 1
}

# One SSH call per phase. debugfs reports zero sizes, so read each live
# counter to EOF before archiving it. Keep relative paths for nested objects.
gcov_guest_dir_cmd() {
    printf "cd '%s' || exit 1\nmode=%s\n" "$1" "$2"
    cat <<'GUEST'
set -e
stage=${TMPDIR:-/tmp}/gcov-dir.$$
mkdir -m 700 "$stage"
trap 'rm -rf "$stage"' EXIT
find . -type f -name '*.gcda' > "$stage/list"
[ -s "$stage/list" ] || { echo "No live counters under $PWD" >&2; exit 1; }
while IFS= read -r f; do
    if [ "$mode" = reset ]; then
        echo 1 > "$f"
    else
        mkdir -p "$stage/data/${f%/*}"
        cat < "$f" > "$stage/data/$f"
    fi
done < "$stage/list"
if [ "$mode" = collect ]; then tar czf - -C "$stage/data" .; fi
GUEST
}

# Pair only the counters found under the selected debugfs directory with
# build notes at the same relative paths. Never fall back to the full tree.
_gcov_collect_kernel_dir() {
    local dir="$1" tmp="$2" data rel notes count=0
    vm_ssh "$(gcov_guest_dir_cmd "$GCOV_DEBUGFS$dir" collect)" > "$tmp/counters.tgz" ||
        return 1
    tar xzf "$tmp/counters.tgz" -C "$tmp/obj" || return 1
    while IFS= read -r -d '' data; do
        rel=${data#"$tmp/obj/"}
        notes="$dir/${rel%.gcda}.gcno"
        if [[ ! -s $data || ! -f $notes || ! -s $notes ||
              $(realpath -e -- "$notes") != "$notes" ]]; then
            echo "Empty counter or missing build notes for $dir/$rel" >&2
            return 1
        fi
        cp -- "$notes" "${data%.gcda}.gcno" || return 1
        count=$((count + 1))
    done < <(find "$tmp/obj" -type f -name '*.gcda' -print0)
    (( count > 0 )) || { echo "No counters captured for $dir" >&2; return 1; }
    echo "  -> paired $count kernel counters under $dir"
}

gcov_report_kernel_path() (
    local path="$1" src="$2" build="$3" outdir="$4" title="$5"
    local stem="${path%.c}" tmp include="$src/$path" tree=0
    gcov_clear_report "$outdir" || return 1
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    mkdir -p "$tmp/obj" "$outdir/html" || return 1
    if [[ -d $src/$path ]]; then
        _gcov_collect_kernel_dir "$build/$path" "$tmp" || return 1
        include="$src/$path/*"
        tree=1
    else
        cp -- "$build/$stem.gcno" "$tmp/obj/${stem##*/}.gcno" || return 1
        local data="$tmp/obj/${stem##*/}.gcda"
        if ! vm_ssh "cat < '$GCOV_DEBUGFS$build/$stem.gcda'" > "$data" || [ ! -s "$data" ]; then
            echo "Missing or unreadable guest counter: $stem.gcda" >&2
            return 1
        fi
    fi

    # Objects can include inline code from headers outside the requested
    # scope. Check the exact file or slash-delimited subtree before publishing.
    if ! lcov --capture --directory "$tmp/obj" --base-directory "$build" \
              --include "$include" --rc geninfo_unexecuted_blocks=1 \
              --output-file "$tmp/coverage.info" ||
       ! awk -v want="SF:$src/$path" -v tree="$tree" '
           /^SF:/ {
               if (tree ? index($0, want "/") != 1 : $0 != want) wrong = 1
               files++
           }
           /^DA:/ { lines++ }
           END { exit (wrong || !files || (!tree && files != 1) || !lines) }
       ' "$tmp/coverage.info"; then
        echo "No valid coverage for $path. Check the running kernel and build tree." >&2
        return 1
    fi
    mv -- "$tmp/coverage.info" "$outdir/coverage.info" || return 1
    _gcov_render_info "$outdir" "$title ($path)"
)

# gcov_report_kernel PULLED_ROOT BUILD_PREFIX OUT_DIR [TITLE] [COV_PATTERN]
#   PULLED_ROOT  — dir where the guest gcov tarball was extracted
#   BUILD_PREFIX — kernel build dir on the host (holds *.gcno); the same path the
#                  guest debugfs mirrors
#   OUT_DIR      — output directory for the report
#   TITLE        — (optional) label for the PDF/console, e.g. the target name
#   COV_PATTERN  - (optional) lcov --extract pattern(s) separated by spaces to
#                  scope the report, e.g. to the drivers under test; empty
#                  keeps the whole kernel
#
# Kernel-wide counterpart of gcov_report(). The kernel is built in the container,
# so its *.gcno live only under BUILD_PREFIX there. The guest's debugfs exposes
# the matching *.gcda, but its *.gcno entries are symlinks into that build tree —
# which does not exist inside the guest — so running lcov in the guest fails with
# "cannot open notes file" / "stamp mismatch with notes file" and yields nothing.
# We therefore pull the raw *.gcda from the guest and pair each one with the
# container-side *.gcno of the same relative path, then run lcov on the host.
gcov_report_kernel() {
    local pulled="$1" prefix="$2" outdir="$3" title="${4:-coverage}"
    local pattern="${5:-}"
    mkdir -p "$outdir/html"

    local total; total=$(find "$pulled" -name '*.gcda' 2>/dev/null | wc -l)
    if [ "$total" -eq 0 ]; then
        echo "⚠️  No kernel .gcda pulled from the guest for $title." >&2
        echo "    (Was the guest booted with a CONFIG_GCOV_KERNEL kernel and the" >&2
        echo "     counters reset before the tests ran? Is debugfs mounted?)" >&2
        return 1
    fi
    echo "  -> pulled $total kernel .gcda from the guest debugfs"

    # The guest tarball preserves the debugfs paths, e.g.
    #   <pulled>/sys/kernel/debug/gcov/<abs-build-path>/foo.gcda
    # where <abs-build-path> is exactly where the kernel was compiled — and where
    # its .gcno physically live on this host/container. So we do NOT assume the
    # debugfs prefix equals $prefix: for every pulled .gcda we strip the debugfs
    # root, reconstruct the .gcno's absolute path, and pair the two when that
    # .gcno exists. $prefix is only used to keep the report scoped to the kernel
    # tree when a scoped match is available.
    local gcov_root_rel="${GCOV_DEBUGFS#/}"        # e.g. sys/kernel/debug/gcov
    local merged; merged="$(mktemp -d)"
    local staged=0 staged_scoped=0

    while IFS= read -r -d '' gcda; do
        local rel="${gcda#"$pulled"/}"             # sys/kernel/debug/gcov/<abs>/foo.gcda
        case "$rel" in
            "$gcov_root_rel"/*) ;;
            *) continue ;;                         # not under the debugfs root
        esac
        local build_rel="${rel#"$gcov_root_rel"/}" # <abs-without-leading-slash>/foo.gcda
        local gcno="/${build_rel%.gcda}.gcno"      # /<abs>/foo.gcno  (physical .gcno)
        [ -f "$gcno" ] || continue
        mkdir -p "$merged/$(dirname "$build_rel")"
        cp "$gcda" "$merged/$build_rel"
        cp "$gcno" "$merged/${build_rel%.gcda}.gcno"
        staged=$((staged + 1))
        case "/$build_rel" in "$prefix"/*) staged_scoped=$((staged_scoped + 1)) ;; esac
    done < <(find "$pulled" -name '*.gcda' -print0 2>/dev/null)

    if [ "$staged" -eq 0 ]; then
        local host_gcno; host_gcno=$(find "$prefix" -name '*.gcno' 2>/dev/null | wc -l)
        echo "⚠️  Pulled $total .gcda but none could be paired with a host .gcno." >&2
        echo "    .gcno present under $prefix: $host_gcno." >&2
        echo "    The gcov kernel build tree must still hold the .gcno from the" >&2
        echo "    build that produced the running bzImage — rebuild the gcov" >&2
        echo "    kernel (env step) if it was cleaned, then retry the run." >&2
        rm -rf "$merged"
        return 1
    fi

    # If we matched anything inside the kernel build tree, drop out-of-tree
    # matches (e.g. the per-module targets' own objects) so the kselftests
    # report stays kernel-scoped. If nothing matched under $prefix (debugfs
    # prefix differs from $prefix), keep every pairing rather than lose the run.
    if [ "$staged_scoped" -gt 0 ]; then
        local pfx_rel="${prefix#/}"
        ( cd "$merged" && find . -name '*.gcno' -o -name '*.gcda' | while IFS= read -r p; do
            case "${p#./}" in "$pfx_rel"/*) ;; *) rm -f "$p" ;; esac
        done )
        echo "  -> merged $staged_scoped kernel objects (scoped to $prefix)"
    else
        echo "  ⚠️  no objects matched $prefix; using all $staged paired objects" >&2
        echo "      (debugfs build path differs from \$KERNEL_BUILD_DIR)." >&2
    fi

    _gcov_render_merged "$merged" "$outdir" "$pattern" "$title"
    local rc=$?
    rm -rf "$merged"
    return $rc
}

# gcov_report GCNO_DIR PULLED_ROOT BUILD_PREFIX COV_PATTERN OUT_DIR
#   GCNO_DIR     — module build dir on the host (holds *.gcno)
#   PULLED_ROOT  — dir where the guest gcov tarball was extracted
#   BUILD_PREFIX — absolute module build path (its mirror under debugfs)
#   COV_PATTERN  — lcov --extract pattern to keep only the target's files
#   OUT_DIR      — output directory for the HTML report
#   TITLE        — (optional) label for the PDF/console, e.g. the target name
# Produces OUT_DIR/coverage.info, OUT_DIR/summary.txt, OUT_DIR/coverage-summary.txt,
# OUT_DIR/report.pdf and OUT_DIR/html/.
gcov_report() {
    local gcno_dir="$1" pulled="$2" prefix="$3" pattern="$4" outdir="$5"
    local title="${6:-coverage}"
    mkdir -p "$outdir/html"

    # Assemble a single tree with .gcno (build) and .gcda (guest) side by side.
    local merged; merged="$(mktemp -d)"
    ( cd "$gcno_dir" && find . -name '*.gcno' -print0 |
        while IFS= read -r -d '' f; do
            mkdir -p "$merged/$(dirname "$f")"; cp "$gcno_dir/$f" "$merged/$f"
        done )
    local gcda_root="$pulled/${GCOV_DEBUGFS#/}${prefix}"
    [ -d "$gcda_root" ] || gcda_root="$pulled"
    ( cd "$gcda_root" && find . -name '*.gcda' -print0 2>/dev/null |
        while IFS= read -r -d '' f; do
            mkdir -p "$merged/$(dirname "$f")"; cp "$gcda_root/$f" "$merged/$f"
        done )

    if [ -z "$(find "$merged" -name '*.gcda' -print -quit 2>/dev/null)" ]; then
        echo "⚠️  No .gcda captured for $prefix — did the module load and run?" >&2
        echo "    (A gcov kernel is required; see scripts/06-run-unit-tests.sh.)" >&2
        rm -rf "$merged"
        return 1
    fi

    _gcov_render_merged "$merged" "$outdir" "$pattern" "$title"
    local rc=$?
    rm -rf "$merged"
    return $rc
}
