#!/bin/bash
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Copyright (C) 2026 Vasiliy Kovalev <kovalev@altlinux.org>
#
# 06-run-unit-tests.sh — build a gcov-instrumented kernel, build the out-of-tree
# target modules against it, run their tests inside the QEMU guest and collect
# per-module line coverage. This is the unit-tests counterpart of the fuzzing
# flow: it reuses the kernel/qemu/image build steps but never touches syzkaller.
#
# Targets are read from the catalog config/unit-tests/targets/*.conf (see the
# README there). Everything runs deterministically; the operator only watches.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Request a gcov kernel: 02-build-kernel.sh keys on the "gcov" substring. Set
# this before sourcing 01-setup-env.sh, which now honours a preset value.
case "${KERNEL_LOCALVERSION:-alt-syz-box}" in
    *gcov*) export KERNEL_LOCALVERSION="${KERNEL_LOCALVERSION:-alt-syz-box}" ;;
    *)      export KERNEL_LOCALVERSION="${KERNEL_LOCALVERSION:-alt-syz-box}-gcov" ;;
esac

source "$SCRIPT_DIR/../project.env"
source "$SCRIPT_DIR/01-setup-env.sh"
source "$SCRIPT_DIR/lib/vm-lib.sh"
source "$SCRIPT_DIR/lib/gcov-lib.sh"

die() { echo "❌ ERROR: $*" >&2; exit 1; }

# Packages the guest needs to run the drivers (best-effort names; the image
# build installs them one by one and tolerates any that are missing).
# libiptables-devel + gcc/make let the ipt-so driver build libxt_so.so in-guest so
# that "-m so" rules can be parsed and actually exercise the kernel match.
GUEST_PACKAGES="iptables libiptables-devel iproute2 iputils e2fsprogs util-linux device-mapper netcat gcc make pkgconfig"

# Aggregate TARGET_EXTRA_PACKAGES from all selected targets.
aggregate_extra_packages() {
    for conf in $(select_targets); do
        ( TARGET_EXTRA_PACKAGES=""
          # shellcheck disable=SC1090
          source "$conf"
          echo "${TARGET_EXTRA_PACKAGES:-}" )
    done | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ' | xargs echo
}

help() {
    echo "Usage: $(basename "$0") [command] [flags]"
    echo ""
    echo "Build a gcov kernel, build the catalog's target modules against it,"
    echo "run their tests in a VM and collect per-module coverage."
    echo ""
    echo "Commands:"
    echo "  all      Prepare the environment and run every target (default)."
    echo "  env      Only prepare the environment (gcov kernel, qemu, image)."
    echo "  run      Only build/test/collect the targets (env must be ready)."
    echo "  list     List the enabled targets and exit."
    echo ""
    echo "Environment:"
    echo "  TARGETS=\"name1 name2\"   Restrict to a subset of the catalog."
    echo "  USB_GADGET_TESTS=\"...\"  Tests of the usb-gadget-tests target, names or"
    echo "                          patterns (default: its tests/list.txt)."
    echo "  USB_GADGET_TESTS_REF=.. Branch or tag of usb-gadget-tests (default: main)."
    echo "  USB_GADGET_TESTS_URL=.. Repository to clone (default: GitHub)."
    echo "                          run-all.sh also accepts a local directory."
    echo ""
    echo "Flags (can appear anywhere):"
    echo "  --coverage-file PATH    Measure one kernel .c file or directory, relative"
    echo "                          to the source tree (kernel targets, all/run)."
    echo "  --keep-vm       Leave the guest running at the end (for debugging)."
    echo "  --sanitizers    Enable KASAN/UBSAN/LOCKDEP kernel sanitizers."
    echo ""
    echo "Options:"
    echo "  -h, --help    Show this help message."
}

# --- target catalog ---------------------------------------------------------

# Print the .conf paths for the enabled targets (filtered by \$TARGETS if set).
select_targets() {
    local conf name
    if [ -n "${TARGETS:-}" ]; then
        # Explicit TARGETS= list: emit confs IN THE ORDER given by the user.
        for name in $TARGETS; do
            conf="$UNIT_TESTS_TARGETS_DIR/${name}.conf"
            [ -e "$conf" ] && echo "$conf"
        done
    else
        # Default run: all confs in directory order; skip TARGET_DEFAULT=0.
        for conf in "$UNIT_TESTS_TARGETS_DIR"/*.conf; do
            [ -e "$conf" ] || continue
            name="$(basename "$conf" .conf)"
            _def=$(bash -c "TARGET_DEFAULT=1; source \"$conf\" 2>/dev/null; echo \$TARGET_DEFAULT")
            [ "${_def:-1}" = "0" ] && continue
            echo "$conf"
        done
    fi
}

# Read the target's config fragment from the same checkout as the build.
# Only y/m options are requested. Kconfig still resolves dependencies.
kconfig_file_symbols() {
    local file symbols
    [ -n "${TARGET_KCONFIG_FILE:-}" ] || return 0
    file=$(realpath -e -- "$TARGET_SRC/$TARGET_KCONFIG_FILE") || return 1
    if [[ $TARGET_KCONFIG_FILE == /* || $file != "$(realpath -e -- "$TARGET_SRC")"/* ||
          ! -f $file || ! -r $file ]]; then
        echo "$TARGET_NAME: invalid config fragment: $TARGET_KCONFIG_FILE" >&2
        return 1
    fi
    symbols=$(sed -n 's/^CONFIG_\([A-Za-z0-9_][A-Za-z0-9_]*\)=[ym][[:space:]]*$/\1/p' "$file") || return 1
    [ -n "$symbols" ] || { echo "$file: no enabled symbols" >&2; return 1; }
    printf '%s\n' "$symbols"
}

# Fetch targets that supply a fragment before the kernel is configured.
# Use a subshell per target so its variables cannot leak into the next one.
aggregate_kconfig() {
    local conf
    {
        for conf in $(select_targets); do
            (
                TARGET_KCONFIG=""; TARGET_NETFILTER=""; TARGET_KCONFIG_FILE=""
                TARGET_NAME=""; TARGET_GIT_URL=""; TARGET_GIT_REF="p11"
                # shellcheck disable=SC1090
                source "$conf" || exit 1
                if [ "${TARGET_NETFILTER:-0}" = 1 ]; then
                    sed '/^#/d' "$UNIT_TESTS_NETFILTER_KCONFIG" || exit 1
                fi
                echo "$TARGET_KCONFIG"
                if [ -n "$TARGET_KCONFIG_FILE" ]; then
                    export TARGET_SRC="$UNIT_TESTS_DIR/$TARGET_NAME/src"
                    fetch_target >&2 || exit 1
                    kconfig_file_symbols || exit 1
                fi
            ) || return 1
        done
    } | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' '
}

# Validate target modes before an expensive env build or VM boot.
check_coverage_targets() {
    local conf confs name
    local -a names=()
    if [ -n "${TARGETS:-}" ]; then
        read -r -a names <<< "${TARGETS//$'\n'/ }"
        for name in "${names[@]}"; do
            [[ $name =~ ^[[:alnum:]_][[:alnum:]_.+-]*$ &&
               -f $UNIT_TESTS_TARGETS_DIR/$name.conf ]] || die "unknown target: $name"
        done
    fi
    confs="$(select_targets)"
    [ -n "$confs" ] || die "no targets selected"
    for conf in $confs; do
        (
            TARGET_COVERAGE_MODE=module
            # shellcheck disable=SC1090
            source "$conf" && [ "$TARGET_COVERAGE_MODE" = kernel ]
        ) || die "--coverage-file requires kernel mode for every target (check ${conf##*/})"
    done
}

# --- environment preparation ------------------------------------------------

prepare_env() {
    echo "▶ (unit-tests) Preparing environment (gcov kernel, qemu, image)..."
    local kconfig
    kconfig="$(aggregate_kconfig)" || die "could not read target kernel settings"
    echo "ℹ️  Extra kernel config for targets: ${kconfig:-<none>}"

    EXTRA_KCONFIG_ENABLE="$kconfig" EXTRA_KCONFIG_DISABLE="WERROR" \
        ENABLE_SANITIZERS="${ENABLE_SANITIZERS:-0}" "$SCRIPT_DIR/02-build-kernel.sh" \
        || die "kernel build failed"
    "$SCRIPT_DIR/03-build-qemu.sh" \
        || die "qemu build failed"
    local _extra_pkgs; _extra_pkgs="$(aggregate_extra_packages 2>/dev/null)"
    [ -n "$_extra_pkgs" ] && echo "ℹ️  Extra guest packages: $_extra_pkgs"
    EXTRA_IMAGE_PACKAGES="$GUEST_PACKAGES ${_extra_pkgs}" "$SCRIPT_DIR/05-build-image.sh" \
        || die "image build failed"

    echo "✅ Environment ready: gcov kernel + qemu + guest image."
}

# --- per-target build and test ----------------------------------------------

# fetch_target — clone (or refresh) the target's sources into $TARGET_SRC.
# Apply patches/unit-tests/<target>/*.patch to the checked-out source. Mirrors
# how the kernel/qemu/syzkaller are patched. Idempotent: skips patches that are
# already applied.
apply_target_patches() {
    local pdir="$UNIT_TESTS_PATCHES_DIR/$TARGET_NAME" p
    [ -d "$pdir" ] || return 0
    for p in "$pdir"/*.patch; do
        [ -e "$p" ] || continue
        if git -C "$TARGET_SRC" apply --check "$p" 2>/dev/null; then
            git -C "$TARGET_SRC" apply "$p" && echo "  ✅ applied $(basename "$p")"
        elif git -C "$TARGET_SRC" apply --reverse --check "$p" 2>/dev/null; then
            echo "  ℹ️  already applied: $(basename "$p")"
        else
            echo "  ⚠️  could not apply $(basename "$p")" >&2
        fi
    done
}

fetch_target() {
    # Targets with no external source (e.g. kselftests: tests come from an
    # installed guest RPM) set TARGET_GIT_URL="". Skip all git operations.
    if [ -z "${TARGET_GIT_URL:-}" ]; then
        mkdir -p "$TARGET_SRC"
        return 0
    fi
    local url="$TARGET_GIT_URL" fallback="${TARGET_GIT_URL/#git:\/\//https://}"
    if [ -d "$TARGET_SRC/.git" ]; then
        # The previous run may have used a different local mirror or ref.
        git -C "$TARGET_SRC" remote set-url origin "$url" || return 1
        if ! git -C "$TARGET_SRC" fetch -q --depth=1 --no-tags origin "$TARGET_GIT_REF"; then
            [ "$fallback" != "$url" ] || return 1
            git -C "$TARGET_SRC" remote set-url origin "$fallback" || return 1
            git -C "$TARGET_SRC" fetch -q --depth=1 --no-tags origin "$TARGET_GIT_REF" || return 1
        fi
        # Discard the previous generated tests/list.txt and local patches in
        # this managed checkout before switching revisions.
        git -C "$TARGET_SRC" checkout -q -f --detach FETCH_HEAD || return 1
        git -C "$TARGET_SRC" clean -fdq || return 1
    else
        mkdir -p "$(dirname "$TARGET_SRC")" || return 1
        if ! git clone --depth=1 --branch "$TARGET_GIT_REF" -- "$url" "$TARGET_SRC"; then
            [ "$fallback" != "$url" ] || return 1
            git clone --depth=1 --branch "$TARGET_GIT_REF" -- "$fallback" "$TARGET_SRC" || return 1
        fi
    fi
    git -C "$TARGET_SRC" log -1 --format='  source: %H' || return 1
    apply_target_patches
}

# test_target — run the driver in the guest and collect coverage (VM must be up).
test_target() {
    local gdir="/root/ut/$TARGET_NAME"
    local work="$UNIT_TESTS_DIR/$TARGET_NAME"
    local reports="$work/reports" test_rc=0
    mkdir -p "$reports"

    echo "  -> shipping sources to the guest"
    vm_ssh "mount -t debugfs none /sys/kernel/debug 2>/dev/null || true"
    vm_ssh "rm -rf $gdir && mkdir -p $gdir" || return 1
    vm_scp_to "$TARGET_SRC" "$gdir/src" || return 1
    vm_scp_to "$UNIT_TESTS_TESTS_DIR/$TARGET_GUEST_TEST" "$gdir/test.sh" || return 1

    echo "  -> running $TARGET_GUEST_TEST in the guest (log: $reports/tests.log)"
    if [[ -n $COVERAGE_FILE && -d $KERNEL_DIR/$COVERAGE_FILE ]]; then
        local subtree="$GCOV_DEBUGFS$KERNEL_BUILD_DIR/$COVERAGE_FILE"
        vm_ssh "$(gcov_guest_dir_cmd "$subtree" reset)" ||
            { echo "Cannot reset guest counters: $subtree" >&2; return 1; }
    elif [ -n "$COVERAGE_FILE" ]; then
        local counter="$GCOV_DEBUGFS$KERNEL_BUILD_DIR/${COVERAGE_FILE%.c}.gcda"
        vm_ssh "test -f '$counter' && echo 1 > '$counter'" ||
            { echo "Cannot reset guest counter: $counter" >&2; return 1; }
    elif [ "${TARGET_COVERAGE_MODE:-module}" = kernel ]; then
        vm_ssh "echo 1 > '$GCOV_DEBUGFS/reset'" || return 1
    fi
    # Keep useful coverage even if some guest tests failed.
    vm_ssh "cd $gdir && sh test.sh" 2>&1 | tee "$reports/tests.log" || test_rc=1

    echo "  -> collecting coverage"
    if [ -n "$COVERAGE_FILE" ]; then
        echo "  -> collecting only $COVERAGE_FILE"
        gcov_report_kernel_path "$COVERAGE_FILE" "$KERNEL_DIR" "$KERNEL_BUILD_DIR" \
            "$reports" "$TARGET_NAME" || return 1
        return "$test_rc"
    elif [ "${TARGET_COVERAGE_MODE:-module}" = "kernel" ]; then
        # kselftests mode: kernel-wide gcov. The kernel is built in the
        # container, so its .gcno live only under $KERNEL_BUILD_DIR there; the
        # guest's debugfs exposes the matching .gcda but its .gcno are symlinks
        # into that build tree, which is absent inside the guest. lcov therefore
        # cannot run in the guest ("cannot open notes file"). Pull the whole
        # gcov debugfs tree from the guest and pair each .gcda with the
        # container-side .gcno on the host, exactly as the per-module targets do.
        echo "  -> pulling kernel gcda from the guest debugfs"
        rm -f "$work/gcov.tgz" || return 1
        rm -rf "$work/pulled" && mkdir -p "$work/pulled" || return 1
        vm_ssh "$(gcov_guest_tar_all_cmd /root/gcov.tgz)" || return 1
        vm_scp_from /root/gcov.tgz "$work/gcov.tgz" || return 1
        tar xzf "$work/gcov.tgz" -C "$work/pulled" || return 1
        gcov_report_kernel "$work/pulled" "$KERNEL_BUILD_DIR" "$reports" "$TARGET_NAME" \
            "$TARGET_COV_PATTERN" || return 1
    elif [ "${TARGET_COVERAGE_MODE:-module}" = "userspace" ]; then
        # userspace mode (e.g. secure_delete): the target is an out-of-tree
        # *userspace* program built with gcc --coverage, not a kernel module. Its
        # .gcda are written by libgcov as ordinary files under $GCOV_USERSPACE_DIR
        # in the guest (the driver set GCOV_PREFIX there), so we pull them straight
        # from the filesystem instead of the gcov debugfs. The host side is then
        # identical to the per-module path: pair the pulled .gcda with the build
        # .gcno in $TARGET_SRC and render with gcov_report(). gcov_report() looks
        # for .gcda under the debugfs mirror first and falls back to the tarball
        # root, which is exactly our flat "./foo.gcda" layout.
        echo "  -> pulling userspace gcda from the guest ($GCOV_USERSPACE_DIR)"
        vm_ssh "$(gcov_guest_tar_userspace_cmd "$GCOV_USERSPACE_DIR" /root/gcov.tgz)" || true
        rm -rf "$work/pulled"; mkdir -p "$work/pulled"
        vm_scp_from /root/gcov.tgz "$work/gcov.tgz" || true
        [ -s "$work/gcov.tgz" ] && tar xzf "$work/gcov.tgz" -C "$work/pulled" 2>/dev/null

        gcov_report "$TARGET_SRC" "$work/pulled" "$TARGET_SRC" \
            "$TARGET_COV_PATTERN" "$reports" "$TARGET_NAME" || return 1
    else
        vm_ssh "$(gcov_guest_tar_cmd "$TARGET_SRC" /root/gcov.tgz)" || true
        rm -rf "$work/pulled"; mkdir -p "$work/pulled"
        vm_scp_from /root/gcov.tgz "$work/gcov.tgz" || true
        [ -s "$work/gcov.tgz" ] && tar xzf "$work/gcov.tgz" -C "$work/pulled" 2>/dev/null

        gcov_report "$TARGET_SRC" "$work/pulled" "$TARGET_SRC" \
            "$TARGET_COV_PATTERN" "$reports" "$TARGET_NAME" || return 1
    fi
    return "$test_rc"
}

run_targets() {
    mkdir -p "$UNIT_TESTS_DIR"
    local confs; confs="$(select_targets)"
    [ -n "$confs" ] || die "no targets found in $UNIT_TESTS_TARGETS_DIR"
    [ -f "$KERNEL_BZIMAGE" ] || die "kernel not built — run: $(basename "$0") env"
    [ -f "$IMAGE_PATH" ]     || die "image not built — run: $(basename "$0") env"
    if [ -n "$COVERAGE_FILE" ]; then
        gcov_check_kernel_path "$COVERAGE_FILE" "$KERNEL_DIR" "$KERNEL_BUILD_DIR" || return 1
    fi

    # Phase 1: fetch and build every target module on the host (container).
    local conf built=() failed=0
    for conf in $confs; do
        ( TARGET_NAME=""; TARGET_GIT_URL=""; TARGET_GIT_REF="p11"
          TARGET_COV_PATTERN=""; TARGET_GUEST_TEST=""; TARGET_KCONFIG=""
          TARGET_KCONFIG_FILE=""
          unset -f target_build 2>/dev/null || true
          # shellcheck disable=SC1090
          source "$conf"
          export TARGET_SRC="$UNIT_TESTS_DIR/$TARGET_NAME/src"
          reports="$UNIT_TESTS_DIR/$TARGET_NAME/reports"; mkdir -p "$reports"
          gcov_clear_report "$reports" || exit 1
          rm -f "$reports/build.log" "$reports/tests.log" || exit 1
          echo "▶ (build) $TARGET_NAME: fetching sources"
          # In "all" the env step already fetched and patched this tree.
          if [ -z "$TARGET_KCONFIG_FILE" ] || [ "${1:-}" != prepared ]; then
              fetch_target || { echo "❌ fetch failed for $TARGET_NAME"; exit 1; }
          fi

          # Verify that every symbol in TARGET_KCONFIG (and TARGET_KCONFIG_FILE)
          # is present in the built kernel's .config. Missing symbols mean
          # prepare_env was run without this target in TARGETS (or before the
          # target's conf was updated). Warn early rather than letting the
          # compiler abort with a cryptic #error inside the module sources.
          ksyms="${TARGET_KCONFIG:-}"
          if [ -n "${TARGET_KCONFIG_FILE:-}" ]; then
              fragment=$(kconfig_file_symbols) || exit 1
              ksyms="$ksyms $fragment"
          fi
          if [ -n "${ksyms//[[:space:]]/}" ] && [ -f "$KERNEL_BUILD_DIR/.config" ]; then
              local missing=""
              for ksym in $ksyms; do
                  grep -qE "^CONFIG_${ksym}=[ym]$" "$KERNEL_BUILD_DIR/.config" \
                      || missing="$missing CONFIG_${ksym}"
              done
              if [ -n "$missing" ]; then
                  echo "⚠️  $TARGET_NAME: kernel .config is missing:$missing"
                  echo "   Check the target configuration and its dependencies."
                  echo "   Re-run with: TARGETS=\"$TARGET_NAME\" $(basename "$0") env"
                  echo "   then retry:  TARGETS=\"$TARGET_NAME\" $(basename "$0") run"
              fi
          fi

          echo "▶ (build) $TARGET_NAME: building target"
          target_build 2>&1 | tee "$reports/build.log" || {
              echo "❌ build failed for $TARGET_NAME (see build.log)" >&2
              exit 1
          }
        ) && built+=("$conf") || failed=1
    done

    if [ "${#built[@]}" -eq 0 ]; then
        print_summary "$confs"
        return 1
    fi

    # Phase 2: boot the guest once and run each target's tests in turn.
    vm_boot "$UNIT_TESTS_DIR/vm_boot.log" || die "VM did not boot"
    [ "$KEEP_VM" = "0" ] && trap 'vm_poweroff' EXIT || true

    for conf in "${built[@]}"; do
        # Re-source per target to get its variables and driver in this shell.
        TARGET_NAME=""; TARGET_GIT_URL=""; TARGET_GIT_REF="p11"
        TARGET_COV_PATTERN=""; TARGET_GUEST_TEST=""; TARGET_KCONFIG=""
        TARGET_COVERAGE_MODE="module"; TARGET_DEFAULT=1
        # shellcheck disable=SC1090
        source "$conf"
        export TARGET_SRC="$UNIT_TESTS_DIR/$TARGET_NAME/src"
        echo "==================== $TARGET_NAME ===================="
        test_target || {
            echo "⚠️  $TARGET_NAME: test/collect step had errors" >&2
            failed=1
        }
    done

    if [ "$KEEP_VM" = "0" ]; then
        vm_poweroff; trap - EXIT
    else
        echo "ℹ️  --keep-vm: guest left running (SSH port ${VM_SSH_PORT:-22010})"
    fi
    print_summary "$confs"
    return "$failed"
}

print_summary() {
    local confs="$1" conf
    local sumfile="$UNIT_TESTS_DIR/summary.txt"
    {
        echo "alt-syz-box unit-tests coverage summary"
        if [[ -n $COVERAGE_FILE && -d $KERNEL_DIR/$COVERAGE_FILE ]]; then
            echo "Kernel directory: $COVERAGE_FILE"
        elif [ -n "$COVERAGE_FILE" ]; then
            echo "Kernel file: $COVERAGE_FILE"
        fi
        echo "Generated: $(date '+%Y-%m-%d %H:%M:%S')"
        echo ""
    } > "$sumfile"

    echo ""
    echo "======================= UNIT-TESTS SUMMARY ======================="
    for conf in $confs; do
        ( # shellcheck disable=SC1090
          source "$conf"
          r="$UNIT_TESTS_DIR/$TARGET_NAME/reports"
          rate="n/a"
          if [ -f "$r/coverage-summary.txt" ]; then
              rate="$(grep -Eo 'lines[^0-9]*[0-9.]+%' "$r/coverage-summary.txt" \
                       | grep -Eo '[0-9.]+%' | head -1)"
              [ -n "$rate" ] || rate="n/a"
          fi
          line="  $TARGET_NAME: lines=$rate"
          [ -f "$r/report.pdf" ]        && line="$line  pdf=$r/report.pdf"
          [ -f "$r/html/index.html" ]   && line="$line  html=$r/html/index.html"
          echo "$line"
          echo "$TARGET_NAME: lines=$rate | pdf=$r/report.pdf | html=$r/html/index.html | tests=$r/tests.log" >> "$sumfile"
        )
    done
    echo ""
    echo "Summary file:      $sumfile"
    echo "Per target:        $UNIT_TESTS_DIR/<target>/reports/{report.pdf,html/index.html,tests.log}"
    echo "To open a shell in the same VM manually: ./scripts/run-vm.sh"
    echo "=================================================================="
}

# --- entry point ------------------------------------------------------------

KEEP_VM=0
COVERAGE_FILE=""
command_name=""
while (( $# )); do
    case "$1" in
        -h|--help)    help; exit 0 ;;
        --keep-vm)    KEEP_VM=1 ;;
        --sanitizers) export ENABLE_SANITIZERS=1 ;;
        --coverage-file|--coverage-file=*)
            [ -z "$COVERAGE_FILE" ] || die "specify --coverage-file only once"
            if [ "$1" = --coverage-file ]; then
                (( $# >= 2 )) || die "--coverage-file requires a path"
                shift
                COVERAGE_FILE=$1
            else
                COVERAGE_FILE=${1#*=}
            fi
            COVERAGE_FILE=${COVERAGE_FILE#./}
            COVERAGE_FILE=${COVERAGE_FILE%/}
            gcov_check_path_name "$COVERAGE_FILE" || exit 1
            ;;
        all|env|run|list)
            [ -z "$command_name" ] || die "only one command may be specified"
            command_name=$1 ;;
        *) die "unknown argument '$1' (see --help)" ;;
    esac
    shift
done
command_name=${command_name:-all}
if [ -n "$COVERAGE_FILE" ]; then
    [[ $command_name == all || $command_name == run ]] ||
        die "--coverage-file requires all or run"
    check_coverage_targets
fi

case "$command_name" in
    list)
        echo "Targets enabled in the default run:"
        for c in $(select_targets); do echo "  - $(basename "$c" .conf)"; done
        echo "Opt-in targets (require TARGETS=\"name\"):"
        for c in "$UNIT_TESTS_TARGETS_DIR"/*.conf; do
            [ -e "$c" ] || continue
            _n="$(basename "$c" .conf)"
            _d=$(bash -c "TARGET_DEFAULT=1; source \"$c\" 2>/dev/null; echo \$TARGET_DEFAULT")
            [ "${_d:-1}" = "0" ] \
                && echo "  - $_n  (use: TARGETS=\"$_n\" ./run-all.sh unit-tests)"
        done ;;
    env)       prepare_env ;;
    run)       run_targets || exit 1 ;;
    all)       prepare_env; run_targets prepared || exit 1 ;;
esac

echo "✅ Unit-tests command '$command_name' finished."
