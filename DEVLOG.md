# FLUID FPGA Development Log

Lessons learned and debugging notes from bringing up the FPGA implementation.

---

## 2025-02-18: TRUE DATAFLOW Accumulator

### Goal

Replace state-machine accumulator with pure dataflow - no centralized scheduler.
Validate that PE firing rules and round-robin routing can coordinate operations.

### Architecture

```
Button → Fork → Constants → Router → Register/ALU
                              ↓
                         Router → ALU → Fork → Flag_set → Router → Register
                                          ↓
                                        LED Sink
```

**No state machine.** Coordination via:
- PE firing rules (ALU waits for all 3 ports)
- Round-robin routers (no priority, no serialization)
- Backpressure propagation (ready signals)

### New PEs Created

| PE | Function |
|----|----------|
| `pe_button_single` | Single button with debounce |
| `pe_fork` | Token duplicator (1→N, up to 4 outputs) |
| `pe_const` | Triggered constant generator |
| `pe_flag_set` | Changes token flags (for WRITE mode) |
| `router_multi` | 8-input, 4-output round-robin router |

### Key Design Decisions

1. **Single-token WRITE mode** instead of 3-port mode for register writes.
   - 3-port mode requires all tokens to arrive "simultaneously"
   - With round-robin router, tokens arrive sequentially
   - `pe_flag_set` converts ALU output to single-token WRITE (flags=0x01)

2. **LED mux as acceptable glue** - Simple 2-to-1 mux for CLEAR vs ADD LED output.
   Not a "scheduler" - just combines two sources to one sink.

### Test Results

```
TEST=accum: 5/5 PASS
  - test_reset: PASS
  - test_initial_value_zero: PASS
  - test_add_one_increments: PASS (0→1)
  - test_add_one_twice_increments_twice: PASS (1→2→3)
  - test_accumulate_five_times: PASS (3→4→5→6→7→8)
```

### Hardware Verification

Flashed to Tang Primer 20K, UART shows dataflow:
```
A:1000/01/02=0000000000000001  <- ALU port 1: add value
V:1000/00/02=0000000000000005  <- ALU port 0: register value
A:1000/00/02=0000000000000005  <- ALU port 2: op
O:6001/00/02=0000000000000006  <- ALU output: 5+1=6
R:4000/00/02=0000000000000006  <- Register WRITE
```

### Known Limitation: Overlapping Button Presses

**Issue:** `pe_port_collector` matches tokens by port number only, not by `seq_id`.
If two buttons are pressed simultaneously, tokens can interleave:

```
Button 1: READ_1, val=1, op=ADD
Button 2: READ_2, val=2, op=ADD
ALU gets: READ_1, val=2, op=ADD  ← WRONG COMBINATION
```

**Current behavior:** Works correctly when button presses are human-spaced
(~20ms debounce + operation time ensures one completes before next starts).

**Solutions for overlap-safety:**
1. Add `seq_id` matching in `pe_port_collector`
2. Add join PE that groups tokens by `seq_id` before ALU
3. Per-operation ALU instances (no sharing)

### Lessons Learned

1. **Debounce affects both press AND release** - Test must wait 600k cycles after
   releasing button before pressing again, otherwise no rising edge detected.

2. **Round-robin is sufficient** - No priority logic needed. Routers naturally
   serialize concurrent tokens; PE firing rules ensure correct grouping.

3. **Single-token mode simpler than 3-port** - When tokens arrive via router,
   3-port collection is tricky. Single-token WRITE avoids the issue.

---

## 2025-02-17: Register and Branch PEs

### Goal

Implement `pe_register` and `pe_branch` from emulator spec to enable:
- State storage for loops and accumulators
- Conditional routing for control flow

### pe_register: Dual-Mode Protocol

Implemented exactly matching emulator's `register.rs`:

**Mode 1: Single-Token Protocol**
```verilog
// READ: flags=0x00, sequence_id=reg_index
// WRITE: flags=0x01, sequence_id=reg_index, value=data
```

**Mode 2: 3-Port Protocol**
```verilog
// Port 0: Register index
// Port 1: Data value
// Port 2: Operation (0=READ, 1=WRITE)
```

3-port mode has priority (checked first).

### pe_branch: Conditional Routing

Implemented matching emulator's `branch.rs`:
- Port 0: Condition (0=false, non-zero=true)
- Port 1: Data to route
- Routes to `true_dest` or `false_dest` based on condition
- Preserves data token's type, capability, request_id

### Accumulator Demo

Created `top_accum.v` demonstrating pe_register in action:
- Button 0: CLEAR (write 0)
- Button 1: ADD 1
- Button 2: ADD 2
- Button 3: ADD 4

Uses state machine for read-modify-write orchestration. LEDs show accumulated value.

### Test Results

```
TEST=register: 7/7 PASS
  - Register READ returns 0 initially
  - WRITE then READ returns written value
  - Branch routes true path (condition=1)
  - Branch routes false path (condition=0)
  - request_id preserved

TEST=accum: 7/7 PASS
  - ADD 1, ADD 2, ADD 4 work
  - CLEAR works
  - Accumulation sequence (1+2+4=7) verified
```

### Hardware Verification

Flashed to Tang Primer 20K, tested all buttons:
- CLEAR (S1): Sets LEDs to 000000
- ADD 1 (S2): Increments correctly
- ADD 2 (S3): Adds 2 correctly
- ADD 4 (S4): Adds 4 correctly

UART output confirms read-modify-write sequence working.

### Lessons Learned

1. **Dual-mode protocol** - Single-token is cleaner for orchestration, 3-port for direct ALU feedback
2. **State machine approach** - Simpler than full dataflow for demo, proves PE functionality
3. **Matching emulator spec** - Following exact protocol makes emulator/FPGA comparison straightforward

---

## 2025-02-17: Interactive I/O PEs

### Goal

Replace broken sticky debug registers with proper dataflow I/O:
- LEDs as a real sink PE (not debug wiring)
- Buttons as input source PEs
- Clean separation of debug vs. production output

### The Problem with Sticky Registers

Previous approach used sticky registers to track if signals ever fired:
```verilog
// This mysteriously didn't work on hardware
if (fire_ack) dbg_fire_ever <= 1'b1;
assign led = ~dbg_fire_ever;
```
UART proved execution worked (2+3=5), but LEDs stayed off. Never diagnosed why.

### Solution: Proper Dataflow I/O

Created three new I/O PEs:

| PE | Function | Verified |
|----|----------|----------|
| `pe_button` | Debounced buttons → tokens | Yes |
| `pe_led_sink` | Token value → LED display | Yes |
| `pe_uart_io` | Switchable debug/output UART | Yes |

### Button PE Details

```verilog
pe_button #(
    .NUM_BUTTONS(4),
    .DEBOUNCE_MS(20),
    .CLK_FREQ_HZ(27000000)
) u_button (
    .buttons_n(btn_n),      // Active-low from hardware
    .out_token(btn_token),  // Token with button ID as value
    .out_valid(btn_valid),
    .out_ready(btn_ready)
);
```

Features:
- 20ms debounce (540,000 cycles at 27MHz)
- Edge detection (one token per press)
- Configurable destination PE

### LED Sink PE Details

```verilog
pe_led_sink #(
    .PE_ID(16'hF100),
    .NUM_LEDS(6)
) u_led_sink (
    .in_token(token),
    .in_valid(valid),
    .in_ready(ready),
    .led_value(led_value)  // Lower 6 bits of token value
);
```

Unlike debug wiring, this is a real dataflow sink:
- Accepts tokens via valid/ready handshake
- Latches value until next token
- No mysterious synthesis issues

### Tang Primer 20K Dock Button Pins

Found via [Sipeed examples](https://github.com/sipeed/TangPrimer-20K-example):
- S1 = T3 (LVCMOS15)
- S2 = T2 (LVCMOS15)
- S3 = D7 (LVCMOS15)
- S4 = C7 (LVCMOS15)

Important: Buttons use **LVCMOS15**, not LVCMOS33!

### Verification

UART output on button presses:
```
B:F100/00/02=0000000000000000   <- Button 0 (S1)
B:F100/00/02=0000000000000001   <- Button 1 (S2)
B:F100/00/02=0000000000000002   <- Button 2 (S3)
B:F100/00/02=0000000000000003   <- Button 3 (S4)
```

LEDs correctly show button index in binary.

### Lessons Learned

1. **Don't fight synthesis** - If debug signals don't work, use real dataflow instead
2. **Voltage levels matter** - LVCMOS15 vs LVCMOS33 caused initial failures
3. **Proper I/O PEs** - Match emulator architecture, don't hack debug wiring
4. **Test incrementally** - UART debug invaluable for verifying token flow

---

## 2025-02-17: Modular PE Architecture

### Goal

Create reusable building blocks for PEs, mirroring the emulator's `ProcessingElement` trait.
Enable rapid development of new PE types (Branch, Memory, Fork, etc.).

### New Module Structure

```
rtl/fluid/
├── pe_interface.vh      # Standard port definitions, PE class IDs
├── pe_port_collector.v  # Reusable N-port token collector
├── pe_output_stage.v    # Reusable output token packaging
├── pe_alu_core.v        # Pure combinational ALU logic
└── pe_alu.v             # Composed: collector + core + output
```

### pe_interface.vh

Defines standard interface macros matching emulator:
```verilog
`define PE_INPUT_PORTS \
    input  wire [`TOKEN_WIDTH-1:0] in_token, \
    input  wire                    in_valid, \
    output wire                    in_ready

`define PE_OUTPUT_PORTS \
    output wire [`TOKEN_WIDTH-1:0] out_token, \
    output wire                    out_valid, \
    input  wire                    out_ready
```

Plus PE class constants (`PE_CLASS_ALU`, `PE_CLASS_BRANCH`, etc.) and firing policies.

### pe_port_collector.v

Reusable N-port token collector with configurable firing:
- `FIRE_ALL_PORTS` - Wait for all ports (ALU, Branch)
- `FIRE_ANY_PORT` - Fire on any input (Sink)

Handles:
- Token acceptance based on port availability
- Metadata preservation (req_id, flags, seq_id from port 0)
- Fire signaling and port clearing

### pe_output_stage.v

Reusable output token packaging:
- Takes 64-bit result + metadata
- Packages into 256-bit token with destination routing
- Handles backpressure from router

### pe_alu_core.v

Pure combinational ALU - no state, no handshaking:
```verilog
module pe_alu_core (
    input  [63:0] operand_a,
    input  [63:0] operand_b,
    input  [7:0]  operation,
    output [63:0] result
);
```

### Composing a PE

New pe_alu.v is now just composition:
```verilog
module pe_alu (...);
    pe_port_collector #(.NUM_PORTS(3)) collector (...);
    pe_alu_core core (...);
    pe_output_stage output_stage (...);
endmodule
```

### Adding New PEs

To add pe_branch.v:
1. Create `pe_branch_core.v` with comparison logic
2. Compose with 2-port collector + output stage
3. Done - routing, debug, handshaking all inherited

### Verification

- Simulation: 6/7 tests pass, Result = 5 correct
- Hardware: UART shows same token flow, 2+3=5 works

### Lessons Learned

1. **Separation of concerns works** - Core logic is now testable in isolation
2. **Verilog include macros** - `PE_INPUT_PORTS` keeps interfaces consistent
3. **Parameterized firing** - Same collector works for ALU (all ports) and Sink (any port)

---

## 2025-02-17: add.json Demo Working

### The Journey

Started with LEDs showing wrong behavior - simulation passed but hardware failed.
After extensive debugging, discovered the design DOES work - proven via UART debug output showing `2 + 3 = 5`.

### LED Mystery (Still Under Investigation)

**Observed behavior:**
- LED5 (heartbeat): Blinks correctly
- LED4 (rom_done): ON - correct
- LED3-0 (debug signals): OFF - unexpected

**But UART shows correct token flow:**
```
R:1000/00/02=0000000000000002  <- ROM outputs value 2
A:1000/00/02=0000000000000002  <- ALU receives it
O:FFFF/00/02=0000000000000005  <- ALU outputs 5 (2+3)
S:FFFF/00/02=0000000000000005  <- Sink receives result
```

**Possible explanations:**
1. Sticky debug registers not synthesizing correctly
2. LED pin timing/drive issues
3. Signals valid but too brief to latch

**Next steps:**
- Add longer hold time on sticky registers
- Check synthesis reports for register optimization
- Try different debug signal sources

### Lessons Learned

#### 1. Gowin Synthesis Aggressively Optimizes Constants

**Problem:** Token ROM with `localparam` tokens produced only 60 registers instead of ~2000.

**Solution:** Use `wire` assignments instead of `localparam`:
```verilog
// BAD - gets optimized away
localparam [`TOKEN_WIDTH-1:0] TOKEN0 = {...};

// GOOD - preserved
wire [`TOKEN_WIDTH-1:0] token0 = {...};
```

Also useful: `(* syn_keep = 1, syn_preserve = 1 *)` attributes.

#### 2. LED Pin Mapping Can Be Confusing

**Problem:** LED0 blinked when code assigned heartbeat to LED5.

**Root cause:** Physical LED numbering vs. schematic naming mismatch.

**Solution:** Map LEDs explicitly in constraints:
```
IO_LOC "led[5]" L16;  // Physical LED5
IO_LOC "led[0]" C13;  // Physical LED0
```

#### 3. Active-Low LEDs

Tang Primer 20K LEDs are **active-low**: `0 = ON, 1 = OFF`.

```verilog
assign led[5] = ~heartbeat[26];  // Invert for correct display
```

#### 4. Dedicated Pins Need Options

A13 (READY) and C13 (DONE) are dedicated pins. Must enable:
```tcl
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
```

#### 5. Simulation is Essential But Not Sufficient

Cocotb tests passed (Result = 5) but hardware initially appeared broken.
The UART debug monitor proved hardware was actually working - LEDs were the issue.

**Lesson:** Multiple debug methods (LEDs, UART, logic analyzer) provide redundancy.

#### 6. UART Debug Monitor is Invaluable

Created `debug_uart.v` that sniffs token transfers and sends ASCII:
```
X:DDDD/PP/TT=VVVVVVVVVVVVVVVV
```

Benefits:
- Works with any terminal (minicom, screen, cat)
- Human-readable without decoding
- Captures transient events that LEDs miss
- Low resource overhead (~200 LUTs)

#### 7. Library Compatibility on Debian Trixie

Gowin IDE has library conflicts. Fix:
```bash
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6
export QT_QPA_PLATFORM=offscreen
```

The `gowin_build.sh` wrapper handles this automatically.

---

## 2025-02-13: Initial Bringup

### Toolchain Setup

1. Downloaded Gowin IDE Education Edition
2. Installed openFPGALoader for programming
3. Verified with blink demo

### First Issues

- USB permissions: needed udev rules for FTDI chip
- Qt errors: needed offscreen platform for headless builds

### Blink Demo Working

Simple counter driving LEDs confirmed:
- Clock input (27 MHz)
- LED outputs
- Basic synthesis flow

---

## Hardware Notes

### Tang Primer 20K Dock

- **FPGA:** Gowin GW2A-LV18PG256C8/I7
- **Clock:** 27 MHz crystal on H11
- **LEDs:** Active-low, accent-driven via DIP switches
- **UART:** FTDI FT2232 dual-channel (JTAG + UART)
- **Programming:** `/dev/ttyUSB0` (JTAG), `/dev/ttyUSB1` (UART)

### Resource Usage (add.json demo)

| Resource | Used | Available | % |
|----------|------|-----------|---|
| LUT | 2,046 | 20,736 | 10% |
| FF | 576 | 15,552 | 4% |
| BSRAM | 8 | 46 | 17% |

Plenty of room for more complex dataflow graphs.

---

## TODO / Open Questions

1. **LED debug signals not showing** - Why do sticky registers not work? Hardware works (proven via UART) but LEDs show unexpected state.

2. **Capture all ROM tokens** - Currently only captures 1 of 3 ROM tokens in UART debug. FIFO timing issue?

3. ~~**Add more PEs**~~ - Architecture now supports rapid PE development. Next: implement pe_branch, pe_memory.

4. **Performance measurement** - Add cycle counter to measure tokens/cycle throughput.

5. **Graph loader** - Load dataflow graphs from configuration instead of hardcoded ROM.

6. **Multi-PE routing** - Test router with multiple ALU instances.

## Completed

- [x] add.json demo (2+3=5) working on hardware
- [x] UART debug monitor for token flow visibility
- [x] Cocotb simulation test suite
- [x] Modular PE architecture (collector + core + output)
