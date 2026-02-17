"""
FLUID Register/Branch PE Tests
Run with: make -C test TEST=register
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles


@cocotb.test()
async def test_reset(dut):
    """Test reset generation completes"""
    clock = Clock(dut.clk, 37, units="ns")  # 27 MHz
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for internal reset counter
    for _ in range(70000):
        await RisingEdge(dut.clk)
        if dut.rst_n.value == 1:
            break

    assert dut.rst_n.value == 1, "Reset did not complete"
    cocotb.log.info("PASS: Reset completed")


@cocotb.test()
async def test_register_read_initial(dut):
    """Test register READ returns 0 initially"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for first token (READ) to be processed
    for _ in range(100):
        await RisingEdge(dut.clk)
        if int(dut.dbg_reg_sink_count.value) >= 1:
            break

    count = int(dut.dbg_reg_sink_count.value)
    value = int(dut.dbg_reg_sink_value.value)
    req_id = int(dut.dbg_reg_sink_req_id.value)

    cocotb.log.info(f"Register sink: count={count}, value={value}, req_id={req_id}")

    assert count >= 1, f"Expected at least 1 token, got {count}"
    assert value == 0, f"Expected initial READ to return 0, got {value}"
    assert req_id == 1, f"Expected req_id=1, got {req_id}"
    cocotb.log.info("PASS: Register READ returns 0 initially")


@cocotb.test()
async def test_register_write_read(dut):
    """Test register WRITE then READ returns written value"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for all 3 register tokens to be processed
    for _ in range(200):
        await RisingEdge(dut.clk)
        if int(dut.dbg_reg_sink_count.value) >= 3:
            break

    count = int(dut.dbg_reg_sink_count.value)
    value = int(dut.dbg_reg_sink_value.value)
    reg0_value = int(dut.dbg_register_0.value)

    cocotb.log.info(f"Register sink: count={count}, last_value={value}")
    cocotb.log.info(f"Register[0] internal value: {reg0_value}")

    assert count >= 3, f"Expected 3 tokens (READ, WRITE, READ), got {count}"
    assert value == 42, f"Expected final READ to return 42, got {value}"
    assert reg0_value == 42, f"Expected register[0] = 42, got {reg0_value}"
    cocotb.log.info("PASS: Register WRITE/READ sequence works")


@cocotb.test()
async def test_branch_true_path(dut):
    """Test branch routes to true sink when condition != 0"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for branch tokens to be processed (tokens 3,4)
    for _ in range(300):
        await RisingEdge(dut.clk)
        if int(dut.dbg_true_sink_count.value) >= 1:
            break

    true_count = int(dut.dbg_true_sink_count.value)
    true_value = int(dut.dbg_true_sink_value.value)

    cocotb.log.info(f"True sink: count={true_count}, value={true_value}")

    assert true_count >= 1, f"Expected 1 token in true sink, got {true_count}"
    assert true_value == 99, f"Expected value=99 in true sink, got {true_value}"
    cocotb.log.info("PASS: Branch routes to true sink when condition=1")


@cocotb.test()
async def test_branch_false_path(dut):
    """Test branch routes to false sink when condition == 0"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for all tokens to be processed (including tokens 5,6)
    for _ in range(400):
        await RisingEdge(dut.clk)
        if int(dut.dbg_false_sink_count.value) >= 1:
            break

    false_count = int(dut.dbg_false_sink_count.value)
    false_value = int(dut.dbg_false_sink_value.value)

    cocotb.log.info(f"False sink: count={false_count}, value={false_value}")

    assert false_count >= 1, f"Expected 1 token in false sink, got {false_count}"
    assert false_value == 77, f"Expected value=77 in false sink, got {false_value}"
    cocotb.log.info("PASS: Branch routes to false sink when condition=0")


@cocotb.test()
async def test_all_tokens_processed(dut):
    """Test all tokens are processed successfully"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for ROM to finish
    for _ in range(500):
        await RisingEdge(dut.clk)
        if dut.dbg_rom_done.value == 1:
            break

    assert dut.dbg_rom_done.value == 1, "ROM did not complete"

    # Check final counts
    await ClockCycles(dut.clk, 50)  # Extra cycles for processing

    reg_count = int(dut.dbg_reg_sink_count.value)
    true_count = int(dut.dbg_true_sink_count.value)
    false_count = int(dut.dbg_false_sink_count.value)
    total = reg_count + true_count + false_count

    cocotb.log.info(f"Final counts: reg={reg_count}, true={true_count}, false={false_count}")

    assert reg_count == 3, f"Expected 3 register outputs, got {reg_count}"
    assert true_count == 1, f"Expected 1 true branch output, got {true_count}"
    assert false_count == 1, f"Expected 1 false branch output, got {false_count}"
    assert total == 5, f"Expected 5 total outputs, got {total}"

    cocotb.log.info("PASS: All tokens processed correctly")


@cocotb.test()
async def test_request_id_preservation(dut):
    """Test request_id is echoed in register outputs"""
    clock = Clock(dut.clk, 37, units="ns")
    cocotb.start_soon(clock.start())

    dut.rst_n_ext.value = 1

    # Wait for reset
    while dut.rst_n.value != 1:
        await RisingEdge(dut.clk)

    # Wait for all register tokens
    for _ in range(300):
        await RisingEdge(dut.clk)
        if int(dut.dbg_reg_sink_count.value) >= 3:
            break

    # Last request_id should be 3 (from third token)
    req_id = int(dut.dbg_reg_sink_req_id.value)

    cocotb.log.info(f"Last request_id: {req_id}")

    assert req_id == 3, f"Expected req_id=3 for final READ, got {req_id}"
    cocotb.log.info("PASS: request_id preserved correctly")
