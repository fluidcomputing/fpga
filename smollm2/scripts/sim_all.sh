#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
mkdir -p "$ROOT/sim/build"

FLUID_SRCS=(
  "$ROOT/rtl/fluid/fluid_cap_check.v"
  "$ROOT/rtl/fluid/pe_capmint.v"
  "$ROOT/rtl/fluid/pe_fork.v"
  "$ROOT/rtl/fluid/pe_fork_cap.v"
  "$ROOT/rtl/fluid/router_fluid_256.v"
  "$ROOT/rtl/fluid/sd_ddr_loader.v"
  "$ROOT/rtl/fluid/pe_smol_sd_io.v"
  "$ROOT/rtl/fluid/pe_smol_boot.v"
  "$ROOT/rtl/fluid/pe_smol_link.v"
  "$ROOT/rtl/fluid/tensor/smol_shared_mul.v"
  "$ROOT/rtl/fluid/tensor/smol_mul_service.v"
  "$ROOT/rtl/fluid/tensor/smol_qdiv_service.v"
  "$ROOT/rtl/fluid/tensor/ddr3_smol_bridge.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_embed.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_rmsnorm.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_linear.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_rope.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_attn_gqa.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_swiglu.v"
  "$ROOT/rtl/fluid/tensor/pe_smol_vec_add.v"
  "$ROOT/smollm2/rtl/fluid_smol_fabric.v"
)

INC_FLAGS=(
  -I "$ROOT/rtl/fluid"
  -I "$ROOT/rtl/fluid/tensor"
  -I "$ROOT/smollm2/rtl"
)

echo "=== [1/4] tb_sd_loader ==="
iverilog -g2012 "${INC_FLAGS[@]}" -o "$ROOT/sim/build/tb_sd_loader.vvp" \
  "$ROOT/rtl/fluid/sd_ddr_loader.v" "$ROOT/smollm2/sim/tb_sd_loader.v"
vvp "$ROOT/sim/build/tb_sd_loader.vvp"

echo "=== [2/4] tb_smol_boot ==="
iverilog -g2012 "${INC_FLAGS[@]}" -o "$ROOT/sim/build/tb_smol_boot.vvp" \
  "${FLUID_SRCS[@]}" "$ROOT/smollm2/sim/tb_smol_boot.v"
vvp "$ROOT/sim/build/tb_smol_boot.vvp"

if [[ -f "$ROOT/smollm2/sim/sim_data/l0_nf4_beats.hex" && -f "$ROOT/smollm2/sim/sim_data/wte16_nf4_beats.hex" ]]; then
  echo "=== [3/4] tb_smol_canonical ==="
  iverilog -g2012 "${INC_FLAGS[@]}" -o "$ROOT/sim/build/tb_smol_canonical.vvp" \
    "${FLUID_SRCS[@]}" "$ROOT/smollm2/sim/tb_smol_canonical.v"
  vvp "$ROOT/sim/build/tb_smol_canonical.vvp"

  echo "=== [4/4] tb_smol_2board ==="
  iverilog -g2012 "${INC_FLAGS[@]}" -o "$ROOT/sim/build/tb_smol_2board.vvp" \
    "${FLUID_SRCS[@]}" "$ROOT/smollm2/sim/tb_smol_2board.v"
  vvp "$ROOT/sim/build/tb_smol_2board.vvp"
else
  echo "=== [3-4/4] Skipped tb_smol_canonical & tb_smol_2board (missing smollm2/sim/sim_data/*.hex) ==="
  echo "    Generate Layer-0 NF4 test vectors with: python3 smollm2/host/export_smollm2_nf4.py"
fi
