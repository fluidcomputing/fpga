# Gowin Build Script for FLUID add.json demo
# Usage: gw_sh build_add.tcl

set_device -name GW2A-18C GW2A-LV18PG256C8/I7

# Add FLUID RTL source files
add_file -type verilog ../rtl/fluid/token_defs.vh
add_file -type verilog ../rtl/fluid/pe_interface.vh
add_file -type verilog ../rtl/fluid/pe_port_collector.v
add_file -type verilog ../rtl/fluid/pe_output_stage.v
add_file -type verilog ../rtl/fluid/pe_alu_core.v
add_file -type verilog ../rtl/fluid/token_rom.v
add_file -type verilog ../rtl/fluid/router.v
add_file -type verilog ../rtl/fluid/pe_alu.v
add_file -type verilog ../rtl/fluid/pe_sink.v
add_file -type verilog ../rtl/fluid/debug_uart.v
add_file -type verilog ../rtl/fluid/top_add.v

# Constraints
add_file -type cst ../constraints/tang_primer_20k_fluid.cst

# Set top module
set_option -top_module top_add

# Enable dedicated pins as GPIO (A13=READY, C13=DONE)
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1

# Include path for token_defs.vh
set_option -include_path ../rtl/fluid

# Run complete flow
run all

puts "Build complete! Bitstream: impl/pnr/project.fs"
