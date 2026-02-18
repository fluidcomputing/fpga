"""
FLUID Accumulator Demo Tests - TRUE DATAFLOW version
Run with: make -C test TEST=accum

This tests the TRUE DATAFLOW accumulator which has NO STATE MACHINE.
Operations complete via PE firing rules and round-robin router arbitration.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles


async def wait_for_reset(dut):
    """Wait for internal reset to complete"""
    dut.btn_n.value = 0b1111  # All buttons released
    for _ in range(70000):
        await RisingEdge(dut.clk)
        if dut.rst_n.value == 1:
            break


async def press_button_dataflow(dut, button_id, timeout_cycles=2000000):
    """
    Press a button and wait for dataflow operation to complete.

    In TRUE DATAFLOW mode, there's no state machine to track.
    We just wait for the register value to stabilize after debounce.
    """
    initial_value = int(dut.dbg_register_value.value)

    # Press button (active-low)
    mask = ~(1 << button_id) & 0xF
    dut.btn_n.value = mask

    # Wait for debounce + dataflow completion
    # Button debounce is 20ms at 27MHz = ~540000 cycles
    # Then dataflow operations need time to complete
    last_value = initial_value
    stable_cycles = 0

    for cycle in range(timeout_cycles):
        await RisingEdge(dut.clk)

        # After debounce period, start checking for stability
        if cycle > 600000:
            current_value = int(dut.dbg_register_value.value)
            if current_value == last_value:
                stable_cycles += 1
                if stable_cycles > 1000:
                    # Value has been stable, operation complete
                    break
            else:
                stable_cycles = 0
                last_value = current_value

    # Release button and wait for debounce to clear
    dut.btn_n.value = 0b1111
    await ClockCycles(dut.clk, 600000)  # Debounce time for release

    return int(dut.dbg_register_value.value)


@cocotb.test()
async def test_reset(dut):
    """Test reset generation completes"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    assert dut.rst_n.value == 1, "Reset did not complete"
    cocotb.log.info("PASS: Reset completed")


@cocotb.test()
async def test_initial_value_zero(dut):
    """Test register starts at 0 after reset"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    value = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Initial register value: {value}")

    assert value == 0, f"Expected 0, got {value}"
    cocotb.log.info("PASS: Register starts at 0")


@cocotb.test()
async def test_add_one_increments(dut):
    """Test button 1 increments register by 1 using true dataflow"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    initial = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Before ADD 1: {initial}")

    final = await press_button_dataflow(dut, 1)
    cocotb.log.info(f"After ADD 1: {final}")

    assert final == initial + 1, f"Expected {initial + 1}, got {final}"
    cocotb.log.info("PASS: Button 1 increments by 1 via dataflow")


@cocotb.test()
async def test_add_one_twice_increments_twice(dut):
    """Test adding 1 twice increments by 2 total"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    initial = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Initial value: {initial}")

    # First ADD 1
    value1 = await press_button_dataflow(dut, 1)
    cocotb.log.info(f"After first ADD 1: {value1}")
    assert value1 == initial + 1

    # Second ADD 1
    value2 = await press_button_dataflow(dut, 1)
    cocotb.log.info(f"After second ADD 1: {value2}")
    assert value2 == initial + 2

    cocotb.log.info("PASS: Two ADD 1 operations increment by 2")


@cocotb.test()
async def test_accumulate_five_times(dut):
    """Test accumulation: 5 button presses increment by 5"""
    clock = Clock(dut.clk, 37, unit="ns")
    cocotb.start_soon(clock.start())

    await wait_for_reset(dut)
    await ClockCycles(dut.clk, 100)

    initial = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Initial value: {initial}")

    # Press button 1 five times
    for i in range(5):
        value = await press_button_dataflow(dut, 1)
        expected = initial + i + 1
        cocotb.log.info(f"After {i+1} presses: {value} (expected {expected})")
        assert value == expected, f"Expected {expected}, got {value}"

    final = int(dut.dbg_register_value.value)
    cocotb.log.info(f"Final value: {final}")
    assert final == initial + 5, f"Expected {initial + 5}, got {final}"
    cocotb.log.info("PASS: Five ADD 1 operations increment by 5")
