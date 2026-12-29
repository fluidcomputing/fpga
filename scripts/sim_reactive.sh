#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$ROOT/sim/build"
iverilog -g2012 \
  -I "$ROOT/rtl/fluid" \
  -I "$ROOT/rtl/fluid/reactive" \
  -o "$ROOT/sim/build/tb_reactive_fabric.vvp" \
  "$ROOT/rtl/fluid/fluid_cap_check.v" \
  "$ROOT/rtl/fluid/pe_capmint.v" \
  "$ROOT/rtl/fluid/router_fluid_256.v" \
  "$ROOT/rtl/fluid/reactive/pe_reactive_alu.v" \
  "$ROOT/rtl/fluid/reactive/pe_reactive_branch.v" \
  "$ROOT/rtl/fluid/reactive/pe_reactive_mem_sb.v" \
  "$ROOT/rtl/fluid/reactive/pe_wait_all.v" \
  "$ROOT/rtl/fluid/reactive/fluid_reactive_fabric.v" \
  "$ROOT/rtl/fluid/reactive/tb_reactive_fabric.v"
vvp "$ROOT/sim/build/tb_reactive_fabric.vvp"
