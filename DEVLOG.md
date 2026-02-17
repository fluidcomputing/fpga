# FLUID FPGA Development Log

Lessons learned and debugging notes from bringing up the FPGA implementation.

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

2. **Capture all ROM tokens** - Currently only captures 1 of 3 ROM tokens. FIFO timing issue?

3. **Add more PEs** - Next milestone: Branch PE, Memory PE for more complex graphs.

4. **Performance measurement** - Add cycle counter to measure tokens/cycle throughput.
