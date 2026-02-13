# Gowin Build Script for Tang Primer 20K
# Usage: gw_sh build.tcl

set_device -name GW2A-18C GW2A-LV18PG256C8/I7

# Add source files
add_file -type verilog ../rtl/blink.v
add_file -type cst ../constraints/tang_primer_20k.cst

# Set top module
set_option -top_module blink

# Enable dedicated pins as GPIO (A13=READY, C13=DONE)
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1

# Run complete flow
run all

puts "Build complete!"
