"""
FLUID Automated Tests
Run with: make -C test
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer, ClockCycles

@cocotb.test()
async def test_reset(dut):
    """Test reset generation completes"""
    clock = Clock(dut.clk, 37, unit="ns")  # 27 MHz
    cocotb.start_soon(clock.start())

    # Wait for reset counter
    for _ in range(70000):
        await RisingEdge(dut.clk)
        if dut.rst_n.value == 1:
            break

    assert dut.rst_n.value == 1, "Reset did not complete"
    cocotb.log.info("PASS: Reset completed")

@cocotb.test()
async def test_start_pulse(dut):
    """Test start pulse fires after reset"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Check start pulse fires within 5 cycles
    pulse_seen = False
    for _ in range(5):
        await RisingEdge(dut.clk)
        if dut.start_pulse.value == 1:
            pulse_seen = True
            break

    assert pulse_seen, "Start pulse never fired"
    cocotb.log.info("PASS: Start pulse fired")

@cocotb.test()
async def test_rom_injection(dut):
    """Test ROM injects 3 tokens"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Count valid tokens
    token_count = 0
    for _ in range(20):
        await RisingEdge(dut.clk)
        if dut.rom_valid.value == 1 and dut.rom_ready.value == 1:
            token_count += 1

    assert token_count == 3, f"Expected 3 tokens, got {token_count}"
    cocotb.log.info(f"PASS: ROM injected {token_count} tokens")

@cocotb.test()
async def test_rom_done(dut):
    """Test ROM signals done after injection"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    # Wait for reset + injection
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    for _ in range(20):
        await RisingEdge(dut.clk)

    assert dut.rom_done.value == 1, "ROM did not signal done"
    cocotb.log.info("PASS: ROM done")

@cocotb.test()
async def test_alu_output(dut):
    """Test ALU produces output"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for ALU output valid
    out_valid_seen = False
    for _ in range(50):
        await RisingEdge(dut.clk)
        if dut.alu_out_valid.value == 1:
            out_valid_seen = True
            break

    assert out_valid_seen, "ALU never produced output"
    cocotb.log.info("PASS: ALU produced output")

@cocotb.test()
async def test_result_value(dut):
    """Test final result is 5 (2 + 3)"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for sink to have data
    for _ in range(50):
        await RisingEdge(dut.clk)

    assert dut.sink_out_valid.value == 1, "Sink has no data"

    # Extract value (bits 191:128 of token)
    token = dut.sink_out_token.value
    value = (int(token) >> 128) & 0xFFFFFFFFFFFFFFFF

    assert value == 5, f"Expected result 5, got {value}"
    cocotb.log.info(f"PASS: Result = {value}")

@cocotb.test()
async def test_debug_signals(dut):
    """Test sticky debug signals show ALU received all 3 tokens and fired"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for computation to complete
    for _ in range(50):
        await RisingEdge(dut.clk)

    # Check sticky debug signals from ALU
    port0_ever = dut.dbg_port0_valid.value
    port1_ever = dut.dbg_port1_valid.value
    port2_ever = dut.dbg_port2_valid.value
    fire_ever = dut.dbg_fire.value
    rom_done_val = dut.rom_done.value
    sink_valid = dut.sink_out_valid.value

    cocotb.log.info(f"DEBUG SIGNALS (sticky):")
    cocotb.log.info(f"  rom_done       = {rom_done_val}")
    cocotb.log.info(f"  port0_ever     = {port0_ever} (operand A received)")
    cocotb.log.info(f"  port1_ever     = {port1_ever} (operand B received)")
    cocotb.log.info(f"  port2_ever     = {port2_ever} (opcode received)")
    cocotb.log.info(f"  fire_ever      = {fire_ever} (ALU computed)")
    cocotb.log.info(f"  sink_out_valid = {sink_valid} (result available)")

    # LED mapping (active-low, so 0 = ON):
    cocotb.log.info(f"EXPECTED LED STATE (0=ON, 1=OFF):")
    cocotb.log.info(f"  LED4 (rom_done)   = {0 if rom_done_val else 1} -> {'ON' if rom_done_val else 'OFF'}")
    cocotb.log.info(f"  LED3 (port0_ever) = {0 if port0_ever else 1} -> {'ON' if port0_ever else 'OFF'}")
    cocotb.log.info(f"  LED2 (port1_ever) = {0 if port1_ever else 1} -> {'ON' if port1_ever else 'OFF'}")
    cocotb.log.info(f"  LED1 (port2_ever) = {0 if port2_ever else 1} -> {'ON' if port2_ever else 'OFF'}")
    cocotb.log.info(f"  LED0 (fire_ever)  = {0 if fire_ever else 1} -> {'ON' if fire_ever else 'OFF'}")

    assert port0_ever == 1, "ALU port0 never received data"
    assert port1_ever == 1, "ALU port1 never received data"
    assert port2_ever == 1, "ALU port2 never received data"
    assert fire_ever == 1, "ALU never fired"
    cocotb.log.info("PASS: All debug signals correct")
