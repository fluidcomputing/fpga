# Gowin Build Script for FLUID Accumulator Demo - TRUE DATAFLOW
# Usage: gw_sh build_accum.tcl
#
# TRUE DATAFLOW Accumulator demo:
#   - Button 0 (S1): CLEAR (set to 0)
#   - Button 1 (S2): ADD 1
#   - Button 2 (S3): ADD 2
#   - Button 3 (S4): ADD 3
# LEDs show accumulated value (6-bit binary)
#
# NO STATE MACHINE - coordination via PE firing rules only

set_device -name GW2A-18C GW2A-LV18PG256C8/I7

# Add FLUID RTL source files
add_file -type verilog ../rtl/fluid/token_defs.vh
add_file -type verilog ../rtl/fluid/pe_interface.vh
add_file -type verilog ../rtl/fluid/pe_button_single.v
add_file -type verilog ../rtl/fluid/pe_fork.v
add_file -type verilog ../rtl/fluid/pe_const.v
add_file -type verilog ../rtl/fluid/pe_flag_set.v
add_file -type verilog ../rtl/fluid/pe_register.v
add_file -type verilog ../rtl/fluid/pe_port_collector.v
add_file -type verilog ../rtl/fluid/pe_output_stage.v
add_file -type verilog ../rtl/fluid/pe_alu_core.v
add_file -type verilog ../rtl/fluid/pe_alu.v
add_file -type verilog ../rtl/fluid/pe_led_sink.v
add_file -type verilog ../rtl/fluid/debug_uart.v
add_file -type verilog ../rtl/fluid/pe_uart_io.v
add_file -type verilog ../rtl/fluid/router_multi.v
add_file -type verilog ../rtl/fluid/top_accum.v

# Constraints (same as I/O demo)
add_file -type cst ../constraints/tang_primer_20k_io.cst

# Set top module
set_option -top_module top_accum

# Enable dedicated pins as GPIO (A13=READY, C13=DONE)
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1

# Include path for token_defs.vh
set_option -include_path ../rtl/fluid

# Run complete flow
run all

puts "Build complete! Bitstream: impl/pnr/project.fs"
puts ""
puts "TRUE DATAFLOW Accumulator Demo Usage:"
puts "  - S1 (Button 0): CLEAR - reset to 0"
puts "  - S2 (Button 1): ADD 1"
puts "  - S3 (Button 2): ADD 2"
puts "  - S4 (Button 3): ADD 3"
puts "  - LEDs show accumulated value in binary (0-63)"
puts "  - UART debug at 115200 baud shows token flow"
puts ""
puts "NO STATE MACHINE - pure dataflow with PE firing rules"
