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
  "$ROOT/rtl/fluid/pe_sd_io.v"
  "$ROOT/rtl/fluid/pe_boot.v"
  "$ROOT/rtl/fluid/pe_link.v"
  "$ROOT/rtl/fluid/tensor/tensor_shared_mul.v"
  "$ROOT/rtl/fluid/tensor/tensor_mul_service.v"
  "$ROOT/rtl/fluid/tensor/tensor_qdiv_service.v"
  "$ROOT/rtl/fluid/tensor/ddr3_bridge.v"
  "$ROOT/rtl/fluid/tensor/pe_embed.v"
  "$ROOT/rtl/fluid/tensor/pe_rmsnorm.v"
  "$ROOT/rtl/fluid/tensor/pe_linear_nf4.v"
  "$ROOT/rtl/fluid/tensor/pe_rope.v"
  "$ROOT/rtl/fluid/tensor/pe_attn_gqa.v"
  "$ROOT/rtl/fluid/tensor/pe_swiglu.v"
  "$ROOT/rtl/fluid/tensor/pe_vec_add.v"
  "$ROOT/smollm2/rtl/fluid_smol_fabric.v"
)

INC_FLAGS=(
  -I "$ROOT/rtl/fluid"
  -I "$ROOT/rtl/fluid/tensor"
  -I "$ROOT/smollm2/rtl"
)

run_sim() {
  local name="$1"
  local vvp_bin="$2"
  local log="$ROOT/sim/build/${name}.log"
  stdbuf -oL vvp "$vvp_bin" | tee "$log"
  if grep -Eq "^(FAIL|FAILED|FATAL)" "$log" || ! grep -Eq "ALL .* PASSED" "$log"; then
    echo "ERROR: ${name} FAILED!" >&2
    exit 1
  fi
}

echo "=== [1/4] tb_sd_loader ==="
iverilog -g2012 "${INC_FLAGS[@]}" -o "$ROOT/sim/build/tb_sd_loader.vvp" \
  "$ROOT/rtl/fluid/sd_ddr_loader.v" "$ROOT/smollm2/sim/tb_sd_loader.v"
run_sim "tb_sd_loader" "$ROOT/sim/build/tb_sd_loader.vvp"

echo "=== [2/4] tb_smol_boot ==="
iverilog -g2012 "${INC_FLAGS[@]}" -o "$ROOT/sim/build/tb_smol_boot.vvp" \
  "${FLUID_SRCS[@]}" "$ROOT/smollm2/sim/tb_smol_boot.v"
run_sim "tb_smol_boot" "$ROOT/sim/build/tb_smol_boot.vvp"

DATA_FLAGS=()
if [[ -f "$ROOT/smollm2/sim/sim_data/l0_nf4_beats.hex" && -f "$ROOT/smollm2/sim/sim_data/wte16_nf4_beats.hex" ]]; then
  echo "=== Using exported SmolLM2-135M Layer-0 vectors (smollm2/sim/sim_data/) ==="
else
  echo "=== Generating deterministic synthetic NF4 Layer-0 vectors (zero download) ==="
  python3 "$ROOT/smollm2/sim/gen_synth_vectors.py" "$ROOT/sim/build/sim_data"
  DATA_FLAGS=(-DSYNTH_SIM_DATA -I "$ROOT/sim/build/sim_data")
fi

echo "=== [3/4] tb_smol_canonical ==="
iverilog -g2012 "${INC_FLAGS[@]}" "${DATA_FLAGS[@]}" -o "$ROOT/sim/build/tb_smol_canonical.vvp" \
  "${FLUID_SRCS[@]}" "$ROOT/smollm2/sim/tb_smol_canonical.v"
run_sim "tb_smol_canonical" "$ROOT/sim/build/tb_smol_canonical.vvp"

echo "=== [4/4] tb_smol_2board ==="
iverilog -g2012 "${INC_FLAGS[@]}" "${DATA_FLAGS[@]}" -o "$ROOT/sim/build/tb_smol_2board.vvp" \
  "${FLUID_SRCS[@]}" "$ROOT/smollm2/sim/tb_smol_2board.v"
run_sim "tb_smol_2board" "$ROOT/sim/build/tb_smol_2board.vvp"

echo "=== ALL 4 SMOLLM2 TESTBENCHES PASSED (0 SKIPPED, 0 FAILURES) ==="
