# Gowin Build Script for FLUID I/O Demo
# Usage: gw_sh build_io.tcl
#
# Interactive demo: Button presses → LED display
# UART debug/output mode switchable via DIP switch

set_device -name GW2A-18C GW2A-LV18PG256C8/I7

# Add FLUID RTL source files
add_file -type verilog ../rtl/fluid/token_defs.vh
add_file -type verilog ../rtl/fluid/pe_interface.vh
add_file -type verilog ../rtl/fluid/pe_led_sink.v
add_file -type verilog ../rtl/fluid/pe_button.v
add_file -type verilog ../rtl/fluid/debug_uart.v
add_file -type verilog ../rtl/fluid/pe_uart_io.v
add_file -type verilog ../rtl/fluid/top_io.v

# Constraints
add_file -type cst ../constraints/tang_primer_20k_io.cst

# Set top module
set_option -top_module top_io

# Enable dedicated pins as GPIO (A13=READY, C13=DONE)
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1

# Include path for token_defs.vh
set_option -include_path ../rtl/fluid

# Run complete flow
run all

puts "Build complete! Bitstream: impl/pnr/project.fs"
puts ""
puts "Usage:"
puts "  - Press buttons to see value on LEDs (button 0-4)"
puts "  - DIP switch position 2 selects UART mode:"
puts "    - OFF (up): Debug mode - shows all token transfers"
puts "    - ON (down): Output mode - shows received values"
puts "  - Connect to /dev/ttyUSB1 at 115200 baud for UART output"
