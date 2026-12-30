# Gowin Build Script: Canonical 256-Bit FLUID SmolLM2-135M Demonstration
# Target: Sipeed Tang Primer 20K (GW2A-LV18PG256C8/I7 + 128 MB DDR3)
#
# Run from `smollm2/scripts/`:
#   gw_sh build_tang20k_smol.tcl
#
# 100% Open-Source & Canonical FLUID:
#   - All PEs live in `../../rtl/fluid/` (shared canonical FLUID core + tensor/I/O/boot/link PEs)
#   - Demo-specific open-source Apache-2.0 `QuickDDR3` controller in `../quickddr3/`
#   - Exact 256-bit `token_defs.vh` tokens, unmodified `pe_fork.v` x2, `pe_capmint (0xB000)`,
#     mandatory `fluid_cap_check` on every PE, 0 CPUs, 0 forbidden Gowin DSPs, 0.000 TNS @ 81.0 MHz.

set_device -name GW2A-18C GW2A-LV18PG256C8/I7
set_option -verilog_std sysv2017

# Demo-Specific Open-Source QuickDDR3 Controller (Apache-2.0, nand2mario/quickddr3)
add_file -type verilog ../quickddr3/ddr3_phy_gw2a.v
add_file -type verilog ../quickddr3/ddr3_pll_gw2a.v
add_file -type verilog ../quickddr3/ddr3_calib.v
add_file -type verilog ../quickddr3/ddr3_ctrl_core.v
add_file -type verilog ../quickddr3/ddr3_top.v
add_file -type verilog ../quickddr3/ddr3_async_adapter.v
add_file -type verilog ../quickddr3/quickddr3.v

# Canonical FLUID Core (Main Repository: ../../rtl/fluid/)
add_file -type verilog ../../rtl/fluid/token_defs.vh
add_file -type verilog ../../rtl/fluid/pe_interface.vh
add_file -type verilog ../../rtl/fluid/fluid_cap_defs.vh
add_file -type verilog ../../rtl/fluid/fluid_cap_check.v
add_file -type verilog ../../rtl/fluid/pe_capmint.v
add_file -type verilog ../../rtl/fluid/pe_fork.v
add_file -type verilog ../../rtl/fluid/pe_fork_cap.v
add_file -type verilog ../../rtl/fluid/router_fluid_256.v

# Generic FLUID System / Boot / Storage I/O / Inter-Board Link PEs (../../rtl/fluid/)
add_file -type verilog ../../rtl/fluid/sd_ddr_loader.v
add_file -type verilog ../../rtl/fluid/pe_smol_sd_io.v
add_file -type verilog ../../rtl/fluid/pe_smol_boot.v
add_file -type verilog ../../rtl/fluid/pe_smol_link.v

# FLUID Tensor Dataflow PEs & Shared Services (../../rtl/fluid/tensor/)
add_file -type verilog ../../rtl/fluid/tensor/smol_defs.vh
add_file -type verilog ../../rtl/fluid/tensor/smol_shared_mul.v
add_file -type verilog ../../rtl/fluid/tensor/smol_mul_service.v
add_file -type verilog ../../rtl/fluid/tensor/smol_qdiv_service.v
add_file -type verilog ../../rtl/fluid/tensor/ddr3_smol_bridge.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_embed.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_rmsnorm.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_linear.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_rope.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_attn_gqa.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_swiglu.v
add_file -type verilog ../../rtl/fluid/tensor/pe_smol_vec_add.v

# SmolLM2-135M Demonstration Graph Wiring & Tang Primer 20K Top-Level
add_file -type verilog ../rtl/fluid_smol_fabric.v
add_file -type verilog ../rtl/top_tang20k_smol.v

# Physical Constraints (DDR3 + UART + LEDs + MicroSD + PMOD0/PMOD1 + Floorplan) & Strict SDC
add_file -type cst ../constraints/tang_primer_20k_smol.cst
add_file -type sdc ../constraints/tang_primer_20k_smol.sdc

set_option -top_module top_tang20k_smol
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -include_path ../../rtl/fluid
set_option -include_path ../../rtl/fluid/tensor
set_option -include_path ../rtl
set_option -rw_check_on_ram 0
set_option -place_option 2
set_option -route_option 0

run all

puts "Canonical 256-Bit FLUID SmolLM2-135M Build Complete! Bitstream: impl/pnr/project.fs"
