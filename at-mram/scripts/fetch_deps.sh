#!/bin/bash
# Fetch the third-party sources at the commits this simulation was tested with.
set -euo pipefail
EXT=${EXT:-$(cd "$(dirname "$0")/.." && pwd)/deps}
HERE=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$EXT"
get() { # name url commit
  [ -d "$EXT/$1/.git" ] && { echo "$1 already there"; return; }
  git init -q "$EXT/$1"
  git -C "$EXT/$1" remote add origin "$2"
  git -C "$EXT/$1" fetch -q --depth 1 origin "$3"
  git -C "$EXT/$1" checkout -q FETCH_HEAD
  echo "$1 $3"
}
P=https://github.com/pulp-platform
get hci                $P/hci                7c11cc0e3f18329daabba38b5588e05e53b0497e
get hwpe-stream        $P/hwpe-stream        65c99a4a2f37a79acee800ab0151f67dfb1edef1
if [ ! -d "$EXT/hwpe-ctrl/.git" ]; then
  get hwpe-ctrl        $P/hwpe-ctrl          a5966201aeeb988d607accdc55da933a53c6a56e
  git -C "$EXT/hwpe-ctrl" apply "$HERE/patches/hwpe-ctrl-fpga.patch"
fi
get tech_cells_generic $P/tech_cells_generic 55cb54513e2d426be5992d311cb9d5dbcad10c78
# N-EUREKA: default branch
if [ ! -d "$EXT/neureka/.git" ]; then
  get neureka          $P/neureka            b2a04aaee3fde1936f75e7395cbb2836ef2b18d9
  git -C "$EXT/neureka" apply "$HERE/patches/neureka-dedicated-weight-port.patch"
  git -C "$EXT/neureka" apply "$HERE/patches/neureka-fpga.patch"
  git -C "$EXT/neureka" apply "$HERE/patches/neureka-tie-test-mode-pin.patch"
  git -C "$EXT/neureka" apply "$HERE/patches/neureka-signed-weights.patch"
  git -C "$EXT/neureka" apply "$HERE/patches/neureka-early-input-load.patch"
fi
