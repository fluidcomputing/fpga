"""
FLUID Accumulator Demo Tests
Run with: make -C test TEST=accum
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles


async def wait_for_reset(dut):
    """Wait for reset to complete"""
    dut.rst_n_ext.value = 1
    dut.btn_n.value = 0b1111  # All buttons released
    for _ in range(70000):
        await RisingEdge(dut.clk)
        if dut.rst_n.value == 1:
            break


async def press_button(dut, button_id, debounce_cycles=600000):
    """Press a button and wait for debounce"""
    mask = ~(1 << button_id) & 0xF
    dut.btn_n.value = mask

    # Wait for button to be detected
    for _ in range(debounce_cycles):
        await RisingEdge(dut.clk)
        if dut.dbg_btn_valid.value == 1:
            break

    # Wait for button to be processed
    for _ in range(100):
        await RisingEdge(dut.clk)
        if dut.dbg_state.value == 0:  # ST_IDLE
            break

    # Release button
    dut.btn_n.value = 0b1111

    # Extra cycles for state machine
    await ClockCycles(dut.clk, 20)


@cocotb.test()
async def test_reset(dut):
    """Test reset generation completes"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    assert dut.rst_n.value == 1, "Reset did not complete"
    cocotb.log.info("PASS: Reset completed")


@cocotb.test()
async def test_initial_value_zero(dut):
    """Test register starts at 0"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 10)

    value = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Initial register value: {value}")

    assert value == 0, f"Expected 0, got {value}"
    cocotb.log.info("PASS: Register starts at 0")


@cocotb.test()
async def test_add_one(dut):
    """Test button 1 adds 1"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    initial = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Before ADD 1: {initial}")

    await press_button(dut, 1)

    final = int(dut.dbg_register_value.value)
    cocotb.log.info(f"After ADD 1: {final}")

    assert final == initial + 1, f"Expected {initial + 1}, got {final}"
    cocotb.log.info("PASS: Button 1 adds 1")


@cocotb.test()
async def test_add_two(dut):
    """Test button 2 adds 2"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    initial = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Before ADD 2: {initial}")

    await press_button(dut, 2)

    final = int(dut.dbg_register_value.value)
    cocotb.log.info(f"After ADD 2: {final}")

    assert final == initial + 2, f"Expected {initial + 2}, got {final}"
    cocotb.log.info("PASS: Button 2 adds 2")


@cocotb.test()
async def test_add_four(dut):
    """Test button 3 adds 4"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    initial = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Before ADD 4: {initial}")

    await press_button(dut, 3)

    final = int(dut.dbg_register_value.value)
    cocotb.log.info(f"After ADD 4: {final}")

    assert final == initial + 4, f"Expected {initial + 4}, got {final}"
    cocotb.log.info("PASS: Button 3 adds 4")


@cocotb.test()
async def test_clear(dut):
    """Test button 0 clears to 0"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    # First add some value
    await press_button(dut, 3)  # Add 4
    await press_button(dut, 2)  # Add 2

    before_clear = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Before CLEAR: {before_clear}")
    assert before_clear > 0, "Should have non-zero value before clear"

    # Now clear
    await press_button(dut, 0)

    after_clear = int(dut.dbg_register_value.value)
    cocotb.log.info(f"After CLEAR: {after_clear}")

    assert after_clear == 0, f"Expected 0 after clear, got {after_clear}"
    cocotb.log.info("PASS: Button 0 clears to 0")


@cocotb.test()
async def test_accumulate_sequence(dut):
    """Test accumulation: 1 + 2 + 4 = 7"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    # Clear first
    await press_button(dut, 0)
    assert int(dut.dbg_register_value.value) == 0

    # Add 1
    await press_button(dut, 1)
    assert int(dut.dbg_register_value.value) == 1

    # Add 2 (total 3)
    await press_button(dut, 2)
    assert int(dut.dbg_register_value.value) == 3

    # Add 4 (total 7)
    await press_button(dut, 3)
    final = int(dut.dbg_register_value.value)

    cocotb.log.info(f"After 1+2+4: {final}")
    assert final == 7, f"Expected 7, got {final}"
    cocotb.log.info("PASS: Accumulation sequence works (1+2+4=7)")
