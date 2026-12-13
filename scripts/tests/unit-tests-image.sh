#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Exercise the host launcher with a fake Docker CLI. No daemon is required.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
work=$(realpath "$work")
cp "$root"/{run-all.sh,build-docker-image.sh,project.env} "$work/"
cd "$work"
source ./project.env
export PATH="$work:$PATH" TARGETS=usb-gadget-tests USB_GADGET_TESTS=serial-ark3116
unset USB_GADGET_TESTS_URL USB_GADGET_TESTS_REF ENABLE_SANITIZERS
cat > docker <<'DOCKER'
#!/bin/bash
echo "$*" >> calls
case "$1" in
    image) [[ $* == "image inspect $DEFAULT_IMAGE_NAME" && -f cached ]] ;;
    build) [[ $2 == -t && $3 == "$DEFAULT_IMAGE_NAME" && ! -f fail-build ]] ;;
    ps)    if [[ -f running ]]; then echo abc123; fi ;;
    exec)  [[ -f running ]] ;;
    *)     exit 1 ;;
esac
DOCKER
printf '#!/bin/bash\necho start >> calls\ntouch running\n' > run-container.sh
chmod +x docker run-container.sh

check() {
    local expected=$1
    shift
    : > calls
    ./run-all.sh "$@" >/dev/null
    if [[ $(cut -d' ' -f1 calls | paste -sd' ' -) != "$expected" ]]; then
        echo "Unexpected Docker calls for $* (expected $expected)" >&2
        cat calls >&2
        exit 1
    fi
}

file=drivers/usb/serial/ark3116.c
touch cached
check 'build ps start exec' unit-tests --coverage-file "$file"
check 'image ps exec' unit-tests run --coverage-file "$file"
grep -Fxq "exec -e TARGETS=$TARGETS -e USB_GADGET_TESTS=$USB_GADGET_TESTS $DEFAULT_CONTAINER_NAME ./scripts/06-run-unit-tests.sh run --coverage-file $file" calls
check 'image ps exec' unit-tests --keep-vm --coverage-file "$file" run
check 'image ps exec' unit-tests --coverage-file="$file" --sanitizers run
USB_GADGET_TESTS="serial-*"
touch serial-should-not-expand
check 'image ps exec' unit-tests run --coverage-file drivers/usb/serial
grep -Fxq "exec -e TARGETS=$TARGETS -e USB_GADGET_TESTS=serial-* $DEFAULT_CONTAINER_NAME ./scripts/06-run-unit-tests.sh run --coverage-file drivers/usb/serial" calls
rm running
check 'image ps start exec' unit-tests run
check 'build ps exec' unit-tests all
check 'build ps exec' unit-tests env
check 'build' build
rm cached running
check 'image build ps start exec' unit-tests run
touch fail-build
: > calls
if ./run-all.sh unit-tests run >/dev/null || grep -q '^exec ' calls; then
    echo 'Failed image build did not stop the launcher' >&2
    exit 1
fi
echo 'PASS: unit-tests Docker image reuse'
