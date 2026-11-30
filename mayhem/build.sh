#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# ChampSim's Makefile expects vcpkg's install tree (vcpkg_installed/<triplet>/{include,lib}, gitignored by
# upstream). The Dockerfile installs the same libraries from Debian instead, so stand up that tree here:
# CLI11 is header-only in Debian, so -lCLI11 resolves to an empty archive, and upstream's tests include
# Catch2 v2's <catch.hpp>, which is <catch2/catch_all.hpp> in the Catch2 v3 Debian ships (vcpkg ships the
# same compatibility header). Re-created on every run, so a `git clean -ffdX`-ed tree builds.
shim="$SRC/vcpkg_installed/x64-linux"
mkdir -p "$shim/include" "$shim/lib" "$SRC/bin"
rm -f "$shim/lib/libCLI11.a" && ar rc "$shim/lib/libCLI11.a"
echo '#include <catch2/catch_all.hpp>' > "$shim/include/catch.hpp"
rm -f "$SRC/absolute.options"

# 1) ORACLE: upstream's Catch2 unit-test binary, with the project's NORMAL flags. It shares module
#    objects with the simulator build, so build it first, keep the binary, then clean the objects.
./config.sh champsim_config.json
make clean
make -j"$MAYHEM_JOBS" CXX="$CXX" CXXFLAGS="$COVERAGE_FLAGS" LDFLAGS="$COVERAGE_FLAGS" test/bin/000-test-main
cp test/bin/000-test-main "$SRC/bin/000-test-main"

# 2) FUZZ: the simulator itself, all of it compiled with the sanitizers + SanCov (fuzzer-no-link: the
#    targets are file-input CLIs, so no libFuzzer main) + DWARF 3. Two configured executables in one
#    make: bin/champsim (upstream's champsim_config.json) and bin/champsim_mods (mayhem/champsim_mods.json,
#    the alternate branch predictor / prefetchers / replacement policies).
COV_FLAGS=""
[ -n "$SANITIZER_FLAGS" ] && COV_FLAGS="-fsanitize=fuzzer-no-link"
FUZZ_FLAGS="$SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS"
mkdir -p "$SRC/mayhem/out"
$CXX $FUZZ_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$SRC/mayhem/out/lsan_off.o"
make clean
./config.sh --join chain champsim_config.json mayhem/champsim_mods.json
make -j"$MAYHEM_JOBS" CXX="$CXX" CXXFLAGS="$FUZZ_FLAGS" LDFLAGS="$FUZZ_FLAGS $SRC/mayhem/out/lsan_off.o" bin/champsim bin/champsim_mods

# 3) FUZZ: the standalone CVP-1 -> ChampSim trace converter (no deps). Never -DNDEBUG: its input
#    reads are inside assert(fread(...)).
$CXX $FUZZ_FLAGS -O1 -std=c++17 tracer/cvp_converter/cvp2champsim.cc "$SRC/mayhem/out/lsan_off.o" -o "$SRC/bin/cvp2champsim"

# 4) FUZZ: bin/champsim_launch, the compressed-trace launcher (mayhem/champsim_launcher.cc). ChampSim picks
#    the decompressor from the trace file's suffix, so the launcher copies the input to a scratch
#    input.<gz|xz|bz2> and calls upstream's main() in-process. It is bin/champsim's own link, with that
#    executable's main object (upstream's src/main.cc, compiled by the make above) replaced by a copy
#    whose `main` is renamed champsim_main, plus the launcher's main(). The link line is make's own
#    (`make -n` with the main object marked changed), so objects and libraries match bin/champsim exactly.
$CXX $FUZZ_FLAGS -O1 -std=c++17 -c "$SRC/mayhem/champsim_launcher.cc" -o "$SRC/mayhem/out/champsim_launcher.o"
link_cmd="$(make -n -W src/main.cc CXX="$CXX" CXXFLAGS="$FUZZ_FLAGS" LDFLAGS="$FUZZ_FLAGS $SRC/mayhem/out/lsan_off.o" bin/champsim \
  | grep -E -- '-o [^ ]*bin/champsim( |$)' | tail -1)"
main_obj="$(echo "$link_cmd" | tr ' ' '\n' | grep -E '_main\.o$' | head -1)"
[ -n "$link_cmd" ] && [ -f "$main_obj" ] || { echo "could not derive bin/champsim's link line / main object" >&2; exit 1; }
objcopy --redefine-sym main=champsim_main "$main_obj" "$SRC/mayhem/out/champsim_main_renamed.o"
link_cmd="$(echo "$link_cmd " | sed -E 's#-o ([^ ]*bin/)champsim #-o \1champsim_launch #')"
link_cmd="${link_cmd/ $main_obj / $SRC/mayhem/out/champsim_main_renamed.o $SRC/mayhem/out/champsim_launcher.o }"
echo "$link_cmd" | grep -q champsim_launcher.o || { echo "launcher link line not rewritten: $link_cmd" >&2; exit 1; }
eval "$link_cmd"

for b in champsim champsim_mods champsim_launch cvp2champsim 000-test-main; do [ -x "$SRC/bin/$b" ] || { echo "missing bin/$b" >&2; exit 1; }; done
