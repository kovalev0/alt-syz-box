#!/bin/bash
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Copyright (C) 2026 Vasiliy Kovalev <kovalev@altlinux.org>
#
# collect-artefacts.sh — archive fuzzing artefacts or unit-test results.
# --unit-tests reads the shared volume directly, without syz-manager.
#
# Fuzzing archive layout:
#   artefacts_<TIMESTAMP>/
#     crashes/
#     corpus.db
#     fuzzing.log
#     configs/
#       config.json          desired syzkaller config (template-generated)
#       linux-<HASH>         kernel .config
#       syzkaller-<HASH>     actual running syzkaller config (from HTTP /config)
#     coverage/
#       index.html
#     [vmlinux]              only with --with-rawcover
#     [rawcover]             only with --with-rawcover
#
# Optionally, with --with-analysis-table, a separate file
#   crash_analysis_table_<TIMESTAMP>.ods
# is produced alongside (NOT inside) the archive. The .ods carries the
# same TIMESTAMP so it can be matched to its archive at a glance, but it
# is kept outside the archive on purpose: the spreadsheet is meant to be
# edited by hand during the analysis phase, while the artefacts archive
# itself should stay sealed and reproducible.
#
# Optionally, with --with-page-snapshot, a directory
#   syzmanager_page_<TIMESTAMP>/
# is produced alongside the archive — a single .html file with the
# syz-manager main page (Expert mode on), ready to be opened in a
# browser and screenshotted by hand.
#
# With --trim-crashes: for each crash directory, repeated log/report/machineInfo
# files are trimmed to the 3 most recent; reproducers are always kept in full.

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The host wrapper supplies the path in its own checkout.
if [[ ${1:-} != --unit-tests || -z ${UNIT_TESTS_DIR:-} ]]; then
    source "$SCRIPT_DIR/../../project.env"
    source "$SCRIPT_DIR/../01-setup-env.sh" &>/dev/null
fi

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "  $*"; }

if [[ ${1:-} == --unit-tests ]]; then
    (( $# == 1 )) || die "--unit-tests must be used alone"
    [[ -d "$UNIT_TESTS_DIR" ]] || die "unit-test results not found: $UNIT_TESTS_DIR"
    [[ -n $(find -H "$UNIT_TESTS_DIR" -name src -prune -o \
        -type f ! -name coverage.info -print -quit) ]] \
        || die "no unit-test results to archive"

    # Keep archives next to the input tree so later runs never include them.
    OUTPUT="${UNIT_TESTS_DIR%/}_$(date +%Y%m%d_%H%M%S).tar.xz"
    TEMP=$(mktemp "${OUTPUT}.tmp.XXXXXXXX")
    trap 'rm -f -- "$TEMP"' EXIT
    echo "▶ Archiving unit-test results ..."
    XZ_OPT="-9e -T0" tar -cJf "$TEMP" -C "$UNIT_TESTS_DIR" \
        --exclude=src --exclude=coverage.info \
        --transform='flags=rh;s,^\.,unit-tests,' .
    # Two collections in the same second must not overwrite each other.
    if [[ -e "$OUTPUT" ]]; then
        OUTPUT="${OUTPUT%.tar.xz}_${TEMP##*.}.tar.xz"
    fi
    mv -nT -- "$TEMP" "$OUTPUT"
    [[ ! -e "$TEMP" ]] || die "archive already exists: $OUTPUT"
    echo "✅ Archive ready: $OUTPUT ($(du -sh "$OUTPUT" | cut -f1))"
    exit 0
fi

WITH_RAWCOVER="false"
TRIM_CRASHES="false"
WITH_ANALYSIS_TABLE="false"
WITH_PAGE_SNAPSHOT="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            cat <<USAGE
Usage: $(basename "$0") [--with-rawcover] [--trim-crashes]
                        [--with-analysis-table] [--with-page-snapshot]
       $(basename "$0") --unit-tests

Collects all fuzzing artefacts into a .tar.xz archive in \$SYZKALLER_WORKDIR.

OPTIONS
  --unit-tests            Archive unit-test results next to \$UNIT_TESTS_DIR,
                          excluding src and coverage.info. Use alone.

  --with-rawcover         Also include vmlinux and rawcover in the archive.
                          Useful for post-processing coverage with addr2line.
                          Disabled by default due to size.

  --trim-crashes          Trim repeated log/report/machineInfo files in each
                          crash directory to the 3 most recent. Reproducers
                          are kept in full. Useful for reducing archive size.

  --with-analysis-table   Also generate crash_analysis_table_<TIMESTAMP>.ods
                          alongside (NOT inside) the artefacts archive.

  --with-page-snapshot    Also save the syz-manager main page (Expert mode)
                          as syzmanager_page_<TIMESTAMP>.html alongside
                          (NOT inside) the artefacts archive.
USAGE
            exit 0 ;;
        --with-rawcover)        WITH_RAWCOVER="true";        shift ;;
        --trim-crashes)         TRIM_CRASHES="true";         shift ;;
        --with-analysis-table)  WITH_ANALYSIS_TABLE="true";  shift ;;
        --with-page-snapshot)   WITH_PAGE_SNAPSHOT="true";   shift ;;
        *) die "unknown argument: $1" ;;
    esac
done

HTTP="http://0.0.0.0:${DEFAULT_SYZ_HTTP_INTERNAL_PORT}"

[[ -d "$SYZKALLER_WORKDIR/crashes"   ]] || die "crashes not found: $SYZKALLER_WORKDIR/crashes"
[[ -f "$SYZKALLER_WORKDIR/corpus.db" ]] || die "corpus.db not found: $SYZKALLER_WORKDIR/corpus.db"
[[ -f "$SYZKALLER_CONFIG_PATH"       ]] || die "config not found: $SYZKALLER_CONFIG_PATH"
[[ -f "$KERNEL_BUILD_DIR/.config"    ]] || die "kernel .config not found: $KERNEL_BUILD_DIR/.config"
if [[ "$WITH_RAWCOVER" == "true" ]]; then
    [[ -f "$KERNEL_BUILD_DIR/vmlinux" ]] || die "vmlinux not found: $KERNEL_BUILD_DIR/vmlinux"
fi

LINUX_HASH=$(git -C "$KERNEL_DIR"    rev-parse --short HEAD 2>/dev/null) \
    || die "could not get kernel git hash from $KERNEL_DIR"
SYZ_HASH=$(git -C "$SYZKALLER_DIR"   rev-parse --short HEAD 2>/dev/null) \
    || die "could not get syzkaller git hash from $SYZKALLER_DIR"

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
STAGING=$(mktemp -d --suffix=.syz-artefacts)
ARTIFACT_DIR="$STAGING/artefacts_${TIMESTAMP}"
mkdir -p "$ARTIFACT_DIR/configs"
trap 'rm -rf "$STAGING"' EXIT

echo "▶ Copying crashes ..."
cp -r "$SYZKALLER_WORKDIR/crashes" "$ARTIFACT_DIR/crashes"
N_CRASHES=$(find "$ARTIFACT_DIR/crashes" -mindepth 1 -maxdepth 1 -type d | wc -l)

if [[ "$TRIM_CRASHES" == "true" ]]; then
    # For each crash directory, group files by their alphabetic prefix
    # (log, report, machineInfo). If a group has more than 3 entries, keep
    # only the 3 with the highest numbers. Files without a numeric suffix
    # (repro.*, description, title-stat, etc.) are always preserved.
    python3 - "$ARTIFACT_DIR/crashes" <<'PYEOF'
import os, re, sys

crashes_dir = sys.argv[1]
KEEP = 3
total_removed = 0

for crash_name in sorted(os.listdir(crashes_dir)):
    crash_path = os.path.join(crashes_dir, crash_name)
    if not os.path.isdir(crash_path):
        continue

    groups: dict[str, list[tuple[int, str]]] = {}
    for fname in os.listdir(crash_path):
        m = re.fullmatch(r'([a-zA-Z]+)(\d+)', fname)
        if m:
            groups.setdefault(m.group(1), []).append((int(m.group(2)), fname))

    removed = 0
    for entries in groups.values():
        if len(entries) <= KEEP:
            continue
        entries.sort(key=lambda x: x[0], reverse=True)
        for _, fname in entries[KEEP:]:
            os.remove(os.path.join(crash_path, fname))
            removed += 1

    if removed:
        print(f"  {crash_name}: -{removed} file(s)")
    total_removed += removed

print(f"  Total removed: {total_removed} redundant file(s).")
PYEOF
else
    info "$N_CRASHES crash director(y/ies)."
fi

echo "▶ Copying corpus ..."
cp "$SYZKALLER_WORKDIR/corpus.db" "$ARTIFACT_DIR/corpus.db"
info "$(du -sh "$ARTIFACT_DIR/corpus.db" | cut -f1)."

echo "▶ Copying fuzzing log ..."
if [[ -f /tmp/alt-syz-box.log ]]; then
    cp /tmp/alt-syz-box.log "$ARTIFACT_DIR/fuzzing.log"
else
    echo "  WARNING: /tmp/alt-syz-box.log not found, skipping."
fi

echo "▶ Collecting configs ..."
cp "$SYZKALLER_CONFIG_PATH" "$ARTIFACT_DIR/configs/config.json"
cp "$KERNEL_BUILD_DIR/.config" "$ARTIFACT_DIR/configs/linux-${LINUX_HASH}"
SYZ_CONFIG_OUT="$ARTIFACT_DIR/configs/syzkaller-${SYZ_HASH}"
curl -sf "${HTTP}/config" > "$SYZ_CONFIG_OUT" \
    || die "curl failed fetching /config — is syz-manager running?"
[[ -s "$SYZ_CONFIG_OUT" ]] \
    || die "empty response from ${HTTP}/config"

# The /config endpoint serves an HTML page with the running syzkaller config
# embedded inside a <pre> block and HTML-escaped (e.g. &#34; for "). Extract
# the contents of that block and unescape it so the result is readable JSON.
python3 - "$SYZ_CONFIG_OUT" <<'PYEOF'
import sys, re, html

path = sys.argv[1]
with open(path) as f:
    raw = f.read()

# Grab the JSON inside <pre>...</pre>; fall back to the whole payload if the
# endpoint ever returns plain JSON (older/newer syzkaller versions).
m = re.search(r'<pre>(.*)</pre>', raw, re.DOTALL)
text = html.unescape(m.group(1) if m else raw).strip()

with open(path, 'w') as f:
    f.write(text + '\n')
PYEOF
[[ -s "$SYZ_CONFIG_OUT" ]] \
    || die "failed to extract syzkaller config from ${HTTP}/config"
info "linux-${LINUX_HASH}, syzkaller-${SYZ_HASH}, config.json"

echo "▶ Collecting coverage ..."
"$SCRIPT_DIR/collect-coverage.sh" -o "$ARTIFACT_DIR/coverage"

if [[ "$WITH_RAWCOVER" == "true" ]]; then
    echo "▶ Copying vmlinux ..."
    cp "$KERNEL_BUILD_DIR/vmlinux" "$ARTIFACT_DIR/vmlinux"
    info "$(du -sh "$ARTIFACT_DIR/vmlinux" | cut -f1)."

    echo "▶ Fetching rawcover ..."
    curl -sf "${HTTP}/rawcover" > "$ARTIFACT_DIR/rawcover" \
        || die "curl failed fetching /rawcover"
    [[ -s "$ARTIFACT_DIR/rawcover" ]] \
        || die "empty rawcover — is cover=true in syzkaller config?"
    info "$(wc -l < "$ARTIFACT_DIR/rawcover") addresses."
fi

OUTPUT="$SYZKALLER_WORKDIR/artefacts_${TIMESTAMP}.tar.xz"
echo "▶ Creating archive ..."
XZ_OPT="-9e -T0" tar -cJf "$OUTPUT" -C "$STAGING" "artefacts_${TIMESTAMP}"

echo "✅ Archive ready: $OUTPUT ($(du -sh "$OUTPUT" | cut -f1))"

# Optionally generate the crash analysis table alongside the archive.
# Same TIMESTAMP so the two files can be paired at a glance, but the .ods
# stays OUTSIDE the archive on purpose: it is meant to be hand-edited
# during the analysis phase, while the archive itself stays sealed.
if [[ "$WITH_ANALYSIS_TABLE" == "true" ]]; then
    TABLE_OUT="$SYZKALLER_WORKDIR/crash_analysis_table_${TIMESTAMP}.ods"
    echo "▶ Generating crash analysis table ..."
    if python3 "$SCRIPT_DIR/gen-crashes-table.py" \
            -u "${HTTP}/" -o "$TABLE_OUT"; then
        echo "✅ Analysis table ready: $TABLE_OUT"
    else
        echo "  WARNING: failed to generate analysis table; archive is intact." >&2
    fi
fi

# Optionally save the syz-manager web UI for manual screenshotting.
# Same TIMESTAMP, single .html file alongside the archive.
if [[ "$WITH_PAGE_SNAPSHOT" == "true" ]]; then
    PAGE_OUT="$SYZKALLER_WORKDIR/syzmanager_page_${TIMESTAMP}.html"
    echo "▶ Saving syz-manager UI snapshot ..."
    if "$SCRIPT_DIR/save-syzmanager-page.sh" \
            -u "$HTTP" -o "$PAGE_OUT"; then
        echo "✅ Page snapshot ready: $PAGE_OUT"
    else
        echo "  WARNING: failed to save page snapshot; archive is intact." >&2
    fi
fi
