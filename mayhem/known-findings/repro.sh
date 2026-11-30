#!/usr/bin/env bash
# Replays the known upstream inf_stream.h findings against the UNMODIFIED simulator (bin/champsim,
# not the launcher, which filters these inputs out; see README.md). Run inside the commit image:
#   bash mayhem/known-findings/repro.sh
# Each input is expected to hang (exit 124 after the bound) or abort (exit 134).
set -u
cd "$(dirname "$0")"
bin=${CHAMPSIM:-/mayhem/bin/champsim}
bound=${BOUND:-20}
for f in gz-corrupt-deflate.gz gz-trailing-garbage.gz bz2-corrupt-block.bz2 bz2-trailing-garbage.bz2 \
         xz-corrupt-block.xz xz-trailing-garbage.xz; do
  timeout "$bound" "$bin" --hide-heartbeat "$PWD/$f" >/dev/null 2>"${TMPDIR:-/tmp}/repro.err"
  rc=$?
  case $rc in
    124) what="HANG (no progress after ${bound}s)" ;;
    134) what="ABORT: $(grep -m1 -o 'inf_stream.h:[0-9]*.*Assertion.*' "${TMPDIR:-/tmp}/repro.err" | cut -c1-120)" ;;
    *)   what="exit $rc (not reproduced)" ;;
  esac
  printf '%-26s %s\n' "$f" "$what"
done
