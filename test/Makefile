# FLUID Cocotb Test Makefile

TOPLEVEL_LANG = verilog

# Select test configuration via TEST env var:
#   make TEST=add      - Test ALU add (default)
#   make TEST=io       - Test I/O PEs (LED sink, button, UART)
#   make TEST=register - Test Register and Branch PEs
TEST ?= add

ifeq ($(TEST),io)
    VERILOG_SOURCES = \
        $(PWD)/../rtl/fluid/token_defs.vh \
        $(PWD)/../rtl/fluid/pe_interface.vh \
        $(PWD)/../rtl/fluid/pe_led_sink.v \
        $(PWD)/../rtl/fluid/pe_button.v \
        $(PWD)/../rtl/fluid/debug_uart.v \
        $(PWD)/../rtl/fluid/pe_uart_io.v \
        $(PWD)/../rtl/fluid/top_io_test.v
    TOPLEVEL = top_io_test
    MODULE = test_io
else ifeq ($(TEST),register)
    VERILOG_SOURCES = \
        $(PWD)/../rtl/fluid/token_defs.vh \
        $(PWD)/../rtl/fluid/pe_interface.vh \
        $(PWD)/../rtl/fluid/pe_register.v \
        $(PWD)/../rtl/fluid/pe_branch.v \
        $(PWD)/../rtl/fluid/top_register_test.v
    TOPLEVEL = top_register_test
    MODULE = test_register
else ifeq ($(TEST),accum)
    VERILOG_SOURCES = \
        $(PWD)/../rtl/fluid/token_defs.vh \
        $(PWD)/../rtl/fluid/pe_interface.vh \
        $(PWD)/../rtl/fluid/pe_button_single.v \
        $(PWD)/../rtl/fluid/pe_fork.v \
        $(PWD)/../rtl/fluid/pe_const.v \
        $(PWD)/../rtl/fluid/pe_flag_set.v \
        $(PWD)/../rtl/fluid/pe_register.v \
        $(PWD)/../rtl/fluid/pe_port_collector.v \
        $(PWD)/../rtl/fluid/pe_output_stage.v \
        $(PWD)/../rtl/fluid/pe_alu_core.v \
        $(PWD)/../rtl/fluid/pe_alu.v \
        $(PWD)/../rtl/fluid/pe_led_sink.v \
        $(PWD)/../rtl/fluid/debug_uart.v \
        $(PWD)/../rtl/fluid/pe_uart_io.v \
        $(PWD)/../rtl/fluid/router_multi.v \
        $(PWD)/../rtl/fluid/top_accum.v \
        $(PWD)/../rtl/fluid/top_accum_test.v
    TOPLEVEL = top_accum_test
    MODULE = test_accum
else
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
endif

# Use Icarus Verilog
SIM = icarus
COMPILE_ARGS = -I$(PWD)/../rtl/fluid

# Auto-detect cocotb installation path
COCOTB_MAKEFILES := $(shell cocotb-config --makefiles)
include $(COCOTB_MAKEFILES)/Makefile.sim
