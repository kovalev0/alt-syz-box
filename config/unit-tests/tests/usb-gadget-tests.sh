#!/bin/bash
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Copyright (C) 2026 Vasiliy Kovalev <kovalev@altlinux.org>
#
# In-guest driver for usb-gadget-tests. Runs as root inside the QEMU VM. The
# orchestrator ships the repository with the emulators built on the host to
# ./src, its tests/list.txt holds the tests selected with USB_GADGET_TESTS (see
# config/unit-tests/targets/usb-gadget-tests.conf). We do NOT hand-write tests:
# the repository's OWN check.sh runs them. Each emulator is started against its
# driver, the output is compared with tests/<test>/result.outs/out.* and the
# test is reported as [Ok], [Failed] (with the diff), [Skip] (the driver is not
# available) or [Timeout].
#
# Coverage model (kernel): the drivers under test are in-tree and the kernel is
# built with GCOV_PROFILE_ALL, so their counters are under
# /sys/kernel/debug/gcov. Directory mode covers the selected subtree.
# In single-file mode the orchestrator streams counters and pairs
# them with kernel notes on the host. --coverage-file selects one object.
# The orchestrator uses sh. check.sh needs bash, as does PIPESTATUS.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

LOG=/tmp/usb-gadget-tests.log
MARK="usb-gadget-tests: start $$"
cd ./src && [ -x ./check.sh ] && [ -s tests/list.txt ] || {
    echo "RESULT usb-gadget-tests: FAIL (missing sources, check.sh or list)"
    exit 1
}
echo "[INFO] Tests to run: $(tr '\n' ' ' < tests/list.txt)"
echo "$MARK" > /dev/kmsg

./check.sh 2>&1 | tee "$LOG"
status=("${PIPESTATUS[@]}")
# Only count test result lines. A diff may itself contain bracketed text.
plain=$(sed $'s/\033\\[[0-9;]*m//g' "$LOG") || exit 1
count() { grep -Ec "^[[:alnum:]_.+-]+ \\[$1\\]( |$)" <<< "$plain" || :; }
ok=$(count Ok)
failed=$(count Failed)
timeout=$(count Timeout)
skipped=$(count Skip)
expected=$(grep -c '[^[:space:]]' tests/list.txt)
skipped=$((skipped + $(grep -c '^Skipping ' <<< "$plain")))
rc=1
result=FAIL
if (( status[0] == 0 && status[1] == 0 && ok > 0 && failed == 0 &&
      timeout == 0 && ok + skipped == expected )); then
    rc=0
    result=PASS
fi
echo "RESULT usb-gadget-tests: $result (ok $ok, failed $failed, timeout $timeout, skipped $skipped)"
dmesg | sed -n "/$MARK/,\$p" \
    | grep -E 'BUG:|WARNING:|KASAN:|UBSAN:|KFENCE:|general protection|Oops:' || :
exit "$rc"
