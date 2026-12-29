# Gowin Build Script: Canonical 256-Bit Reactive FLUID Fabric (Tang Primer 20K)
# Target: GW2A-LV18PG256C8/I7 @ 27 MHz, strict 0.000 TNS Setup & Hold, 0 forbidden DSPs

set_device -name GW2A-18C GW2A-LV18PG256C8/I7
set_option -verilog_std sysv2017

# Canonical FLUID Core
add_file -type verilog ../rtl/fluid/token_defs.vh
add_file -type verilog ../rtl/fluid/pe_interface.vh
add_file -type verilog ../rtl/fluid/fluid_cap_defs.vh
add_file -type verilog ../rtl/fluid/fluid_cap_check.v
add_file -type verilog ../rtl/fluid/pe_capmint.v
add_file -type verilog ../rtl/fluid/router_fluid_256.v

# Reactive FLUID RTL Modules
add_file -type verilog ../rtl/fluid/reactive/reactive_defs.vh
add_file -type verilog ../rtl/fluid/reactive/pe_reactive_alu.v
add_file -type verilog ../rtl/fluid/reactive/pe_reactive_branch.v
add_file -type verilog ../rtl/fluid/reactive/pe_reactive_mem_sb.v
add_file -type verilog ../rtl/fluid/reactive/pe_wait_all.v
add_file -type verilog ../rtl/fluid/reactive/fluid_reactive_fabric.v
add_file -type verilog ../rtl/fluid/reactive/top_tang20k_reactive.v

# Physical Constraints & Strict 27 MHz SDC
add_file -type cst ../constraints/tang_primer_20k_reactive.cst
add_file -type sdc ../constraints/tang_primer_20k_reactive.sdc

set_option -top_module top_tang20k_reactive
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
set_option -include_path ../rtl/fluid
set_option -include_path ../rtl/fluid/reactive
set_option -rw_check_on_ram 0
set_option -place_option 1
set_option -route_option 0

run all

puts "Reactive FLUID Build Complete! Bitstream: impl/pnr/project.fs"
