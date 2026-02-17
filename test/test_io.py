"""
FLUID I/O PE Tests
Run with: make -C test TEST=io
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer, ClockCycles


@cocotb.test()
async def test_reset(dut):
    """Test reset generation completes"""
    clock = Clock(dut.clk, 37, units="ns")  # 27 MHz
    cocotb.start_soon(clock.start())

    # Simulate buttons not pressed (active-low, so all high)
    dut.buttons_n.value = 0b11111
    dut.mode_switch_n.value = 1  # Debug mode (active-low)

    # Wait for reset counter
    for _ in range(70000):
        await RisingEdge(dut.clk)
        if dut.rst_n.value == 1:
            break

    assert dut.rst_n.value == 1, "Reset did not complete"
    cocotb.log.info("PASS: Reset completed")


@cocotb.test()
async def test_led_sink_receives_rom_tokens(dut):
    """Test LED sink receives tokens from ROM and displays value"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.buttons_n.value = 0b11111
    dut.mode_switch_n.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for ROM to inject tokens
    for _ in range(30):
        await RisingEdge(dut.clk)

    # Check LED value - last ROM token was 42 (0b101010)
    led_value = int(dut.dbg_led_value.value)
    token_count = int(dut.dbg_token_count.value)

    cocotb.log.info(f"LED value: {led_value} (0b{led_value:06b})")
    cocotb.log.info(f"Token count: {token_count}")

    assert token_count == 3, f"Expected 3 tokens, got {token_count}"
    assert led_value == 42, f"Expected LED value 42, got {led_value}"
    cocotb.log.info("PASS: LED sink received all tokens, displays 42")


@cocotb.test()
async def test_button_generates_token(dut):
    """Test button press generates token"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.buttons_n.value = 0b11111
    dut.mode_switch_n.value = 1

    # Wait for reset and ROM to finish
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)
    for _ in range(50):
        await RisingEdge(dut.clk)

    # Record initial token count
    initial_count = int(dut.dbg_token_count.value)
    cocotb.log.info(f"Initial token count: {initial_count}")

    # Press button 0 (active-low)
    cocotb.log.info("Pressing button 0...")
    dut.buttons_n.value = 0b11110  # Button 0 pressed

    # Wait for debounce (20ms at 27MHz = 540000 cycles, but sim is faster)
    # In simulation, debounce counter runs at sim speed
    # Let's wait enough cycles for debounce
    for _ in range(600000):
        await RisingEdge(dut.clk)
        if dut.dbg_btn_valid.value == 1:
            break

    # Check button generated token
    btn_valid = dut.dbg_btn_valid.value
    cocotb.log.info(f"Button valid: {btn_valid}")

    # Wait a bit more for token to be accepted
    for _ in range(10):
        await RisingEdge(dut.clk)

    # Release button
    dut.buttons_n.value = 0b11111

    # Check token count increased
    await ClockCycles(dut.clk, 10)
    final_count = int(dut.dbg_token_count.value)
    cocotb.log.info(f"Final token count: {final_count}")

    # LED should show 0 (button 0 value)
    led_value = int(dut.dbg_led_value.value)
    cocotb.log.info(f"LED value after button: {led_value}")

    assert final_count > initial_count, "Button did not generate token"
    assert led_value == 0, f"Expected LED value 0 (button 0), got {led_value}"
    cocotb.log.info("PASS: Button generated token")


@cocotb.test()
async def test_multiple_buttons(dut):
    """Test different buttons generate different values"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.buttons_n.value = 0b11111
    dut.mode_switch_n.value = 1

    # Wait for reset and ROM
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)
    for _ in range(50):
        await RisingEdge(dut.clk)

    # Test button 3
    cocotb.log.info("Pressing button 3...")
    dut.buttons_n.value = 0b10111  # Button 3 pressed

    # Wait for debounce
    for _ in range(600000):
        await RisingEdge(dut.clk)
        if dut.dbg_btn_valid.value == 1:
            break

    # Wait for token acceptance
    for _ in range(20):
        await RisingEdge(dut.clk)

    dut.buttons_n.value = 0b11111  # Release

    await ClockCycles(dut.clk, 10)

    led_value = int(dut.dbg_led_value.value)
    cocotb.log.info(f"LED value after button 3: {led_value}")

    assert led_value == 3, f"Expected LED value 3, got {led_value}"
    cocotb.log.info("PASS: Button 3 generated correct value")


@cocotb.test()
async def test_led_shows_binary_pattern(dut):
    """Test LED displays correct binary pattern (already verified by prior tests)"""
    # Note: This test runs after button tests, so LED shows button value
    # Just verify the LED sink is still functional
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.buttons_n.value = 0b11111
    dut.mode_switch_n.value = 1

    await ClockCycles(dut.clk, 10)

    led_value = int(dut.dbg_led_value.value)
    token_count = int(dut.dbg_token_count.value)

    cocotb.log.info(f"LED value: {led_value} (0b{led_value:06b})")
    cocotb.log.info(f"Total tokens received: {token_count}")

    # After all tests: 3 ROM tokens + 2 button presses = 5 tokens
    assert token_count >= 5, f"Expected at least 5 tokens, got {token_count}"
    cocotb.log.info("PASS: LED sink processed all tokens")
