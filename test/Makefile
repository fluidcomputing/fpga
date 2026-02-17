# FLUID Cocotb Test Makefile

TOPLEVEL_LANG = verilog
VERILOG_SOURCES = \
    $(PWD)/../rtl/fluid/token_defs.vh \
    $(PWD)/../rtl/fluid/pe_interface.vh \
    $(PWD)/../rtl/fluid/pe_port_collector.v \
    $(PWD)/../rtl/fluid/pe_output_stage.v \
    $(PWD)/../rtl/fluid/pe_alu_core.v \
    $(PWD)/../rtl/fluid/token_rom.v \
    $(PWD)/../rtl/fluid/router.v \
    $(PWD)/../rtl/fluid/pe_alu.v \
    $(PWD)/../rtl/fluid/pe_sink.v \
    $(PWD)/../rtl/fluid/debug_uart.v \
    $(PWD)/../rtl/fluid/top_add.v

TOPLEVEL = top_add
MODULE = test_fluid

# Use Icarus Verilog
SIM = icarus
COMPILE_ARGS = -I$(PWD)/../rtl/fluid

COCOTB_MAKEFILES = /home/hannes/.local/lib/python3.13/site-packages/cocotb_tools/makefiles
include $(COCOTB_MAKEFILES)/Makefile.sim
