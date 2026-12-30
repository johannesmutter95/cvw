#!/bin/bash
# Puts the design into Amazon's development kit, ready for its build script.
#   aws/make_cl.sh <directory of aws-fpga>
# Creates hdk/cl/developer_designs/cl_at_mram there; an earlier copy is replaced, except for its build results.
set -euo pipefail
export ROOT=$(cd "$(dirname "$0")/.." && pwd); export EXT=${EXT:-$ROOT/deps}; export WALLY=${WALLY:-$(cd "$ROOT/.." && pwd)}
AWS=$(cd "${1:?directory of aws-fpga}" && pwd)
SHELL_SCRIPTS=$AWS/hdk/common/shell_stable/build/scripts
[ -d "$SHELL_SCRIPTS" ] || { echo "$AWS is not Amazon's F2 development kit" >&2; exit 1; }
[ -d "$EXT/neureka" ] || { echo "run 'make deps' first" >&2; exit 1; }
CL=$AWS/hdk/cl/developer_designs/cl_at_mram
mkdir -p "$CL"/build/{scripts,constraints} "$CL"/software
rm -rf "$CL"/design; mkdir "$CL"/design

# all sources in one directory, as Amazon's flow expects, with their compile order in files.txt
LIST=$("$ROOT/scripts/filelist.sh" | grep -v '^-I' | tr ' ' '\n' | grep -v -e tb_at_mram -e sim_jitter -e checks.sv)
LIST="$LIST
$(ls "$ROOT"/aws/design/{host_bridge,host_soc,cl_at_mram}.sv)"
[ -z "$(xargs -n1 basename <<<"$LIST" | sort | uniq -d)" ] || { echo "two source files have the same name" >&2; exit 1; }
xargs cp -t "$CL"/design <<<"$LIST"
xargs -n1 basename <<<"$LIST" > "$CL"/design/files.txt
cp "$ROOT"/config/config.vh "$WALLY"/config/shared/{config-shared,parameter-defs}.vh "$EXT"/hci/rtl/common/hci_helpers.svh \
   "$ROOT"/aws/design/*.vh "$CL"/design/

cp "$ROOT"/aws/build/constraints/*.xdc "$CL"/build/constraints/
cp "$ROOT"/aws/build/scripts/*.tcl "$CL"/build/scripts/
for f in aws_build_dcp_from_cl.py build_all.tcl build_level_1_cl.tcl; do ln -sf "$SHELL_SCRIPTS/$f" "$CL/build/scripts/$f"; done
cp "$ROOT"/aws/host/* "$CL"/software/
echo "$CL: $(wc -l < "$CL"/design/files.txt) source files"
