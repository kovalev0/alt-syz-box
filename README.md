# alt-syz-box

A flexible and extensible environment for fuzzing Linux kernels with syzkaller, optimized for ALT Linux distributions but configurable for any kernel.

This repository provides a CLI-driven, Docker-based workflow to build, configure, and run the syzkaller fuzzer.

**Features**:
-   **Centralized Configuration**: Key settings like names and ports are in `project.env`.
-   **Modular Execution**: A powerful `run-all.sh` script to control each stage of the process.
-   **Flexible Scripting**: Most scripts accept arguments to override defaults.
-   **Comprehensive Tooling**: Includes helpers for VM management, monitoring, and artefact collection.
-   **Unit Tests with Coverage**: A `unit-tests` mode builds a gcov-instrumented kernel and out-of-tree modules, runs their tests in a VM, and reports per-module line coverage.

---

## Directory Structure

```
alt-syz-box/
├── build-docker-image.sh
├── collect-artefacts.sh
├── config/
│   ├── syzkaller/
│   │   ├── generic.config.template
│   │   ├── example.config.template
│   │   └── ...
│   └── unit-tests/
│       ├── README.md
│       ├── targets/
│       └── tests/
├── Dockerfile
├── enter-container.sh
├── LICENSE
├── monitor-fuzzer.sh
├── patches/
│   ├── kernel/
│   │   └── ...*.patch
│   ├── qemu/
│   │   └── ...*.patch
│   └── syzkaller/
│       └── ...*.patch
├── project.env
├── README.md
├── run-all.sh
├── run-container.sh
├── scripts/
│   ├── 01-setup-env.sh
│   ├── 02-build-kernel.sh
│   ├── 03-build-qemu.sh
│   ├── 04-build-syzkaller.sh
│   ├── 05-build-image.sh
│   ├── 06-run-unit-tests.sh
│   ├── lib/
│   │   ├── vm-lib.sh
│   │   └── gcov-lib.sh
│   ├── run-vm.sh
│   ├── scp-from-vm.sh
│   ├── scp-to-vm.sh
│   ├── ssh-to-vm.sh
│   ├── start-fuzzer.sh
│   └── tools/*
└── stop-fuzzer.sh
```

---

## 1. Initial Configuration

Before you begin, you can review and edit the default settings in these two files:

1.  **`project.env`**: Contains default names for the Docker image and container, network ports.
2.  **`scripts/01-setup-env.sh`**: Contains settings for the fuzzing process itself, such as the kernel git repository, branch, and syzkaller configuration template.

---

## 2. Main Workflow

The `run-all.sh` script is the main entry point for most operations.

### Automated Full Run

To build the image, start the container, run all setup scripts, and launch the fuzzer in the background, simply run:

```bash
./run-all.sh
```

This is equivalent to running `./run-all.sh all`.

### Stage-by-Stage Execution

You can also run each major stage individually. This is useful for development and debugging.

```bash
# Build the Docker image
./run-all.sh build

# Start the container
./run-all.sh container

# Run all setup scripts (kernel, qemu, syzkaller, image)
./run-all.sh setup

# Or run a specific setup step
./run-all.sh kernel
./run-all.sh qemu
./run-all.sh syzkaller
./run-all.sh image

# Start the fuzzer
./run-all.sh fuzzer
```

### Unit Tests (kernel-module coverage)

`run-all.sh unit-tests` builds a gcov-instrumented kernel (`CONFIG_GCOV_KERNEL`),
builds the selected out-of-tree modules against it, runs their in-guest test
drivers inside a QEMU VM, and collects per-module line coverage from
`/sys/kernel/debug/gcov`. Syzkaller is **not** built or used in this mode.

```bash
# Full run: build gcov kernel + qemu + image -> build modules -> test -> report
./run-all.sh unit-tests

# Flags (can appear anywhere on the command line):
#   --keep-vm      Leave the guest running at the end (useful for debugging)
#   --sanitizers   Enable KASAN/UBSAN/LOCKDEP in the kernel (off by default)
./run-all.sh unit-tests --keep-vm
./run-all.sh unit-tests --sanitizers

# Restrict to a subset of the target catalog
TARGETS="dm-secdel ipt-so" ./run-all.sh unit-tests

# Fine-grained steps (run inside the container):
./scripts/06-run-unit-tests.sh env   # only: gcov kernel + qemu + image
./scripts/06-run-unit-tests.sh run   # only: build modules + test + collect
./scripts/06-run-unit-tests.sh list  # list enabled targets and exit
```

#### Targets

Targets are declared in `config/unit-tests/targets/*.conf` — one file per
module. Each conf sets where to fetch the sources, how to build them against
the gcov kernel, which kernel config symbols it needs, which extra guest
packages to install, and which in-guest driver (`config/unit-tests/tests/*.sh`)
to run.

| Target | Default | Description |
|---|:---:|---|
| `dm-secdel` | ✅ | Device-mapper secure-delete target |
| `ipt-so` | ✅ | `xt_so.ko` — CIPSO/Astra IP security-label iptables match |
| `tripso` | ✅ | `xt_TRIPSO.ko` — CIPSO⇄Astra IP security-label iptables target |
| `xtables-addons` | ✅ | 25+ out-of-tree iptables match/target modules |
| `secure_delete` | ✅ | THC `srm`/`sfill`/`sswap`/`smem` secure-wipe userspace suite |
| `iptables` | ✅ | netfilter userspace tools; runs the project's own `make check` |
| `cryptsetup` | ✅ | LUKS/dm-crypt userspace; runs the project's own `make check` |
| `kselftests` | ❌ | Linux kernel self-tests (full-kernel gcov; opt-in only) |
| `usb-gadget-tests` | no | in-tree USB drivers tested by raw-gadget device emulators (full-kernel gcov; opt-in only) |

Most targets are out-of-tree **kernel modules**. `secure_delete`, `iptables` and
`cryptsetup` are out-of-tree **userspace** packages built with `gcc --coverage`;
their coverage is collected from the `.gcda` the instrumented binaries write at
exit rather than from the kernel's gcov debugfs (see *Coverage modes* below).
`iptables` and `cryptsetup` are the userspace counterparts of the module targets
— `iptables` drives the same netfilter subsystem as `ipt-so`/`tripso`/
`xtables-addons`, `cryptsetup` drives the same device-mapper subsystem as
`dm-secdel` — and each reuses the package's **own upstream test suite** (its
autotools `make check`), run in the guest against the freshly built, coverage-
instrumented in-tree binaries.

**`TARGET_DEFAULT=0`** targets are skipped in the default run. They run only
when named explicitly in `TARGETS`:

```bash
# kselftests requires GCOV_PROFILE_ALL -> heavier rebuild + large image
TARGETS="kselftests" ./run-all.sh unit-tests

# Mix with a module target
TARGETS="kselftests dm-secdel" ./run-all.sh unit-tests
```

`usb-gadget-tests` runs the tests of
[usb-gadget-tests](https://github.com/kovalev0/usb-gadget-tests): userspace
emulators of USB devices (raw-gadget + dummy_hcd), each one exercises an in-tree
USB driver and compares its output with the expected result. The tests to run
are listed in `USB_GADGET_TESTS`, test names or shell patterns matched against
`tests/list.txt` of the repository; without it the whole `tests/list.txt` is
run. `USB_GADGET_TESTS_REF` selects another branch or tag of the repository
(default: `main`). Set `USB_GADGET_TESTS_URL` to a different remote or a
local Git directory. For a local checkout, `run-all.sh` creates a temporary
mirror under `./volume/unit-tests/` for the duration of the command. Only
committed changes on the selected branch or tag are tested.
The kernel symbols the drivers need are taken from
`kernel.config` of the repository (`TARGET_KCONFIG_FILE`).

```bash
# Selected tests
TARGETS="usb-gadget-tests" USB_GADGET_TESTS="serial-ch341 yurex" \
    ./run-all.sh unit-tests

# All the serial tests of tests/list.txt of another branch
TARGETS="usb-gadget-tests" USB_GADGET_TESTS="serial-*" \
    USB_GADGET_TESTS_REF="my-branch" ./run-all.sh unit-tests

# The same from a local clone on the host
TARGETS="usb-gadget-tests" USB_GADGET_TESTS="serial-*" \
    USB_GADGET_TESTS_URL=~/src/usb-gadget-tests \
    USB_GADGET_TESTS_REF="my-branch" ./run-all.sh unit-tests
```

`tests.log` holds the output of `check.sh` (`[Ok]`, `[Failed]` with the diff,
`[Skip]`, `[Timeout]`), a `RESULT usb-gadget-tests: PASS|FAIL (ok N, failed N,
timeout N, skipped N)` line and matching kernel diagnostics. An invalid
selection or build failure stops that target. The runner still collects
coverage on a test failure and returns a failing status. A pass requires at
least one success and a result for each requested test.

#### Coverage of a kernel file or directory

For kernel-mode targets (`usb-gadget-tests` and `kselftests`), use
`--coverage-file` with a literal `.c` file or directory relative to the kernel
source root. Use `USB_GADGET_TESTS` independently to choose which tests run.
Omit `run` the first time to prepare the kernel, QEMU and guest image.
For subsequent tests, `./run-all.sh unit-tests run` reuses that environment
and skips the Docker build if the image named in `project.env` exists
locally. A missing Docker image is built on demand. This does not prepare
a missing guest environment. The selected tests are still built and run.

Use `./run-all.sh build` to refresh the image after changing the Dockerfile
or files copied into it. A running container keeps its original image.
Once its jobs have finished, stop it before the next invocation to pick
up the new image.

```bash
TARGETS=usb-gadget-tests USB_GADGET_TESTS=serial-ch341 \
    ./run-all.sh unit-tests run --coverage-file drivers/usb/serial/ch341.c
```

To run every `serial-*` entry from `tests/list.txt` and collect only the
USB serial directory, including subdirectories, use

```bash
TARGETS=usb-gadget-tests USB_GADGET_TESTS='serial-*' \
    ./run-all.sh unit-tests run --coverage-file drivers/usb/serial
```

The path overrides `TARGET_COV_PATTERN` without changing instrumentation.
Only live counters under that path are reset and read. The guest sends
the directory in one archive. The host pairs counters with build notes by
relative path and limits the new report to the selected file or subtree.
Paths with a trailing slash are accepted for directories.

A single `.c` file needs its own `.gcno` and live `.gcda`. Directory mode needs
at least one live counter. Missing or inconsistent data fail the run
without falling back to whole-kernel coverage.

Run `bash scripts/tests/coverage-file.sh` with GCC and lcov to test both
filters locally without launching a VM.

#### Kernel instrumentation

The gcov build in `scripts/02-build-kernel.sh` requests both
`CONFIG_GCOV_KERNEL=y` and `CONFIG_GCOV_PROFILE_ALL=y`. Before each
kernel-mode test run the orchestrator resets the counters. Counts include
any other kernel activity during the measurement interval.

Sanitizers (KASAN, UBSAN, LOCKDEP, fault injection) are **off by default** to
avoid slowdown and spurious panics from out-of-tree modules. Enable them with
`--sanitizers` (sets `ENABLE_SANITIZERS=1` in `02-build-kernel.sh`).

#### Coverage modes

A target's `.conf` selects how its coverage is collected via `TARGET_COVERAGE_MODE`:

| Mode | Used by | How coverage is collected |
|---|---|---|
| `module` (default) | `dm-secdel`, `ipt-so`, `tripso`, `xtables-addons` | kernel gcov: the module's `.gcda` are read from `/sys/kernel/debug/gcov` and paired with the build `.gcno` |
| `kernel` | `kselftests`, `usb-gadget-tests` | full-kernel gcov: the whole gcov debugfs tree is pulled and each `.gcda` paired with the matching kernel `.gcno`; a non-empty `TARGET_COV_PATTERN` scopes the report |
| `userspace` | `secure_delete`, `iptables`, `cryptsetup` | the tools are built with `gcc --coverage`; their `.gcda` are written to the filesystem at exit (redirected via `GCOV_PREFIX`), pulled back, and paired with the build `.gcno` |

The host-side report rendering (lcov -> HTML -> PDF) is identical for all three.

#### Reports

Build and test output is streamed to the terminal live (via `tee`) and also
saved to per-target log files on the host volume:

```
~/volume/unit-tests/summary.txt             line rate + paths for every target
~/volume/unit-tests/<target>/reports/
  build.log          module build output (host container side)
  tests.log          in-guest test driver output
  coverage.info      lcov tracefile (scoped to the module)
  coverage-summary.txt  lcov --summary (line/function rates)
  report.pdf         genhtml index.html rendered as PDF
  html/index.html    browsable HTML coverage report
```

The line-coverage percentage for each target is printed to the console at the
end of the run. `report.pdf` is produced by `scripts/tools/html-to-pdf.sh`
(wkhtmltopdf -> headless Chromium -> stdlib text fallback).

#### Adding a new target

See **[config/unit-tests/README.md](./config/unit-tests/README.md)**.


## 3. Manual Usage

For more fine-grained control, you can use the individual scripts.

### Build and Run

You can override the default image and container names.

```bash
# Build with a custom image name
./build-docker-image.sh my-custom-fuzzer:v1

# Run with custom container and image names
./run-container.sh my-fuzzer-instance my-custom-fuzzer:v1
```

### Interacting with the Container

```bash
# Get an interactive shell inside the container
./enter-container.sh

# Monitor the fuzzer's log output
./monitor-fuzzer.sh

# Stop the running syz-manager process
./stop-fuzzer.sh
```

## 4. VM Management (for Debugging)

Scripts are provided to run a standalone QEMU VM for manual testing or reproducing crashes.

```bash
# Run a VM (SSH on default port 22000)
# This command must be run from inside the container
~/alt-syz-box/scripts/run-vm.sh

# or outside

docker exec -it alt-syz-box-container ./scripts/run-vm.sh

# Run a VM with a custom SSH port
docker exec -it alt-syz-box-container ./scripts/run-vm.sh -p 2222

# --- From your host machine, in another terminal: ---

# SSH into the running VM
~/alt-syz-box/scripts/ssh-to-vm.sh -p 2222

# Copy a file TO the VM
~/alt-syz-box/scripts/scp-to-vm.sh -p 2222 ./local-file.txt /root/

# Copy a directory FROM the VM
~/alt-syz-box/scripts/scp-from-vm.sh -p 2222 /root/crashes ./
```

## 5. Artefact Collection

### Unit tests

After a test run, collect the results on the host with GNU tar and xz.
The container can be stopped.

```bash
./collect-artefacts.sh --unit-tests
```

`./volume/unit-tests_<TIMESTAMP>.tar.xz` preserves the `unit-tests/` tree,
including `summary.txt`, `vm_boot.log` and every target's logs, HTML and PDF
reports. It omits `src` and `coverage.info` without changing the original files.

### Fuzzing

`collect-artefacts.sh` — full collection (run on host)

Runs the collection pipeline inside the container via `docker exec`. The resulting
archive is placed in the container's syzkaller workdir, which is mounted to
`./volume/workdir-<config>/` on the host and accessible immediately after the script
finishes.

```bash
# Collect crashes, corpus, configs, coverage and log
./collect-artefacts.sh

# Also include vmlinux and rawcover (needed for addr2line post-processing)
./collect-artefacts.sh --with-rawcover

# Trim repeated log/report/machineInfo files to 3 most recent per crash dir
./collect-artefacts.sh --trim-crashes

# Also generate crash_analysis_table_<TIMESTAMP>.ods alongside the archive
# (not inside — the spreadsheet is meant to be hand-edited during analysis)
./collect-artefacts.sh --with-analysis-table

# Also save the syz-manager main page (Expert mode) as
# syzmanager_page_<TIMESTAMP>.html for manual screenshotting
./collect-artefacts.sh --with-page-snapshot
```

The archive `artefacts_<TIMESTAMP>.tar.xz` contains:

```
artefacts_<TIMESTAMP>/
  crashes/                   syz-manager crash directories
  corpus.db                  corpus database
  fuzzing.log                syz-manager log (/tmp/alt-syz-box.log)
  configs/
    config.json              desired syzkaller config (template-generated)
    linux-<HASH>             kernel .config (hash = kernel git HEAD)
    syzkaller-<HASH>         actual running syzkaller config (hash = syzkaller git HEAD)
  coverage/
    index.html               browsable HTML coverage report
  vmlinux                    kernel debug binary      (only with --with-rawcover)
  rawcover                   raw PC coverage          (only with --with-rawcover)
```

`scripts/tools/gen-crashes-table.py` — analysis table (inside container)

Generates `crash_analysis_table.ods` from the running syz-manager main page.
The spreadsheet is meant to be embedded as an OLE object into the fuzzing
report `.odt`. Cells are color-coded by value (live conditional formatting),
analyst-facing columns have dropdowns with autocomplete, and a summary block
with live `COUNTIF` formulas plus a legend of allowed values are appended.

```bash
# Default: fetch from http://localhost:56741/ (internal port)
./scripts/tools/gen-crashes-table.py

# From a saved HTML page (no live syz-manager needed)
./scripts/tools/gen-crashes-table.py -i /tmp/main.html -o my.ods
```

`scripts/tools/save-syzmanager-page.sh` — UI snapshot (inside container)

Saves the syz-manager main page with Expert mode toggled on into a single
`syzmanager_page_<TIMESTAMP>.html` file, ready to be opened in any browser
and screenshotted by hand. Requires only `curl`; no headless renderer needed.

```bash
# Default: fetch from http://localhost:56741/ (internal port)
./scripts/tools/save-syzmanager-page.sh

# Custom output file
./scripts/tools/save-syzmanager-page.sh -o /tmp/snapshot.html
```

`scripts/tools/collect-coverage.sh` — coverage only (inside container)

Fetches the HTML coverage page from syz-manager and saves it to a local directory.

```bash
# Default output: $SYZKALLER_WORKDIR/coverage_<TIMESTAMP>/
./scripts/tools/collect-coverage.sh

# Custom output directory
./scripts/tools/collect-coverage.sh -o /tmp/my-coverage
```

---

## License
This project is licensed under the GNU General Public License v3.0. See the LICENSE file for details.
