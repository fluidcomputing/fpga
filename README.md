# FLUID FPGA

RTL implementation of the FLUID dataflow architecture for Tang Primer 20K.

**Status: Working!** Multiple demos verified on hardware.

## Examples

| Example | Description | What it proves |
|---------|-------------|----------------|
| [add](examples/add/) | ALU computation: 2 + 3 = 5 | Token routing, multi-port PEs, computation |
| [io](examples/io/) | Button → LED interactive | Input/output PEs, debouncing, dataflow sinks |
| [accum](examples/accum/) | Accumulator with CLEAR/ADD | pe_register, read-modify-write, state storage |
| [reactive](rtl/fluid/reactive/) | **Unit-inspired Reactive FLUID fabric** (`WaitAll`, `ReactiveAlu`, `ReactiveBranch`, `ReactiveMemory`, `pe_capmint`) | Epoch-versioned stale rejection, `INVALIDATE`/`PULL`/`DROP`, speculative store-buffer rollback & commit-on-`PULL`, 256-bit hardware capabilities (zero CPU, zero DSP) |
| [smollm2](smollm2/) | **2-Board `SmolLM2-135M` LLM Cluster (`15.00 tok/s` decode / `18.36 tok/s` prefill)** wired from main FLUID PEs (`rtl/fluid/` + `rtl/fluid/tensor/`) + Apache-2.0 `QuickDDR3` | Full 30-layer 135M-parameter LLM dataflow graph across 2× $35 FPGAs over `PMOD0+PMOD1`, unified 2-board capability & abort domain (`13/13` live), autonomous dual-MicroSD boot, `40/40` LSB bit-exact, `0.000 TNS` @ `81 MHz`, zero CPU, zero proprietary IP |

## Reactive FLUID Fabric (Unit-Inspired)

Inspired by [Unit](https://github.com/samuelmtimbo/unit) ([unit.software](https://unit.software)), [`rtl/fluid/reactive/`](rtl/fluid/reactive/) implements reactive dataflow invariants directly in canonical 256-bit capability-checked FLUID hardware — with **zero CPU** and **zero soft core**:

- **Canonical Core:** Unmodified `router_fluid_256.v` (6×6 lossless 256-bit crossbar), `pe_capmint.v` (`0xB000`, hardware LFSR nonce + per-PID partition table), and `fluid_cap_check.v` enforced on every PE ingress (forged/unauthorized tokens emit `TTYPE_ERROR` with lower 128 bits zeroed).
- **Reactive PEs:**
  - `pe_wait_all.v` (`0x7100`) — 2-input atomic join barrier.
  - `pe_reactive_alu.v` (`0x1000`) — epoch-versioned ALU with `REQUIRE_EPOCH_MATCH`, stale-epoch rejection, unconsumed-output `REACTIVE_INVALIDATE`, and backward `REACTIVE_PULL`.
  - `pe_reactive_branch.v` (`0x2000`) — reactive branch emitting `REACTIVE_DROP` to retract the untaken path on condition flips.
  - `pe_reactive_mem_sb.v` (`0x3000`) — 16×64-bit RAM + speculative store buffer that rolls back on `DROP`/`INVALIDATE` and commits only on downstream `PULL`, behind bounds-checked hardware capabilities.

### Simulate, Build & Verify on Silicon

```bash
# 1. RTL simulation (iverilog + vvp — 12/12 tests)
./scripts/sim_reactive.sh

# 2. Synthesize & PnR for Tang Primer 20K (strict 27 MHz SDC, 0.000 ns TNS)
cd scripts
gw_sh build_reactive.tcl

# 3. Flash Tang Primer 20K & run 12 live silicon tests over UART (115200 8N1)
openFPGALoader -b tangprimer20k impl/pnr/project.fs
python3 test_reactive_silicon.py --port /dev/ttyUSB1
```

### Tang Primer 20K (`GW2A-LV18PG256C8/I7`) Silicon Results

| Metric | Measured Result |
|--------|-----------------|
| Logic (`LUT + ALU + SSRAM`) | **5,786 / 20,736 (28%)** (5,198 LUT, 492 ALU, 16 RAM16) |
| Registers | **4,093 / 16,173 (26%)** (0 latches) |
| BSRAM (`SDPB`) | **8 / 46 (18%)** |
| DSPs / CPUs | **0 DSPs, 0 CPUs** |
| Timing (`clk` @ 27 MHz) | **47.48 MHz Fmax**, **+15.975 ns** Setup WNS / **0.000 ns TNS**, **+0.313 ns** Hold WNS / **0.000 ns TNS** |
| Total Power | **162.3 mW** (122.8 mW static + 39.5 mW dynamic) |
| Live Silicon Verification | **12/12 PASS** over UART (forged cap reject, LFSR nonce mint, cross-PID block, `WaitAll -> ReactiveAlu` invalidation & stale reject, `ReactiveBranch -> ReactiveMemory` speculative `0xDEAD` rollback + `0xCAFE` commit-on-`PULL`, read-only cap enforcement) |

## Quick Start

```bash
# On build machine with Gowin tools
cd fpga/scripts

# Build & flash add demo (ALU: 2 + 3 = 5)
gw_sh build_add.tcl
openFPGALoader -b tangprimer20k impl/pnr/project.fs

# Build & flash io demo (buttons → LEDs)
gw_sh build_io.tcl
openFPGALoader -b tangprimer20k impl/pnr/project.fs

# Build & flash accum demo (CLEAR/ADD buttons)
gw_sh build_accum.tcl
openFPGALoader -b tangprimer20k impl/pnr/project.fs
```

### UART Debug Output (115200 baud)

**add demo:**
```
R:1000/00/02=0000000000000002    <- ROM: operand A = 2
O:FFFF/00/02=0000000000000005    <- ALU output: 2 + 3 = 5
S:FFFF/00/02=0000000000000005    <- Sink received result
```

**io demo:** Press buttons S1-S4 to see:
```
B:F100/00/02=0000000000000000    <- Button 0 (S1) pressed
B:F100/00/02=0000000000000001    <- Button 1 (S2) pressed
B:F100/00/02=0000000000000002    <- Button 2 (S3) pressed
B:F100/00/02=0000000000000003    <- Button 3 (S4) pressed
```

**accum demo:** Press S2 (ADD 1), shows read-modify-write:
```
B:0000/00/02=0000000000000001    <- Button 1 pressed
G:4000/00/02=0000000000000000    <- READ register
R:0000/00/02=0000000000000000    <- Register returns 0
G:4000/00/02=0000000000000001    <- WRITE 0+1=1
R:0000/00/02=0000000000000001    <- Register echoes 1
```

## Hardware

**Tang Primer 20K** with **Dock** ext-board:

| Resource | Available | Used (add demo) |
|----------|-----------|-----------------|
| LUT4 | 20,736 | ~2,000 |
| FF | 15,552 | ~600 |
| BSRAM | 828 Kb | 8 blocks |

### Connections

```
USB-C ──► FTDI FT2232 ──► JTAG (programming)
                     ──► UART (/dev/ttyUSB1, 115200 baud)

Clock: 27 MHz on pin H11
LEDs:  Active-low (accent: 0 = ON)
       L16 (LED5) - Heartbeat
       L14 (LED4) - ROM done
       N14 (LED3) - Debug signal
       N16 (LED2) - Debug signal
       A13 (LED1) - Debug signal (dedicated pin)
       C13 (LED0) - Debug signal (dedicated pin)
```

### DIP Switches

Set switches **1, 2, 3 to DOWN** for LED access.

## Toolchain

**Gowin IDE Education Edition** (required - open-source tools lack GW2A-18 support).

### Setup on Debian Trixie

```bash
# Download Gowin IDE
wget https://cdn.gowinsemi.com.cn/Gowin_V1.9.11.03_Education_Linux.tar.gz
tar -xzf Gowin_V1.9.11.03_Education_Linux.tar.gz
mv IDE ~/gowin/IDE

# Install programmer
sudo apt install openfpgaloader

# USB permissions
echo 'SUBSYSTEM=="usb", ATTR{idVendor}=="0403", ATTR{idProduct}=="6010", MODE="0666"' | \
  sudo tee /etc/udev/rules.d/99-openfpgaloader.rules
sudo udevadm control --reload-rules

# Serial port access
sudo usermod -a -G dialout $USER
```

### Library Fixes (Debian Trixie)

The build script handles these automatically:
```bash
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6
export QT_QPA_PLATFORM=offscreen
```

## Build Commands

```bash
make blink         # LED blink demo (toolchain test)
make demo-add      # FLUID add.json demo
make flash         # Flash to SRAM (volatile)
make flash-persistent  # Flash to NOR (persistent)
make detect        # Check FPGA connection
make clean         # Remove build artifacts
```

## Testing

Cocotb-based simulation tests:

```bash
cd test

# Test add demo (ALU computation)
make TEST=add

# Test io demo (buttons/LEDs)
make TEST=io

# Test register/branch PEs
make TEST=register

# Test accumulator
make TEST=accum
```

**add tests:** Reset, ROM injection, router, ALU computation, result = 5
**io tests:** Reset, LED sink receives tokens, button generates tokens, LED shows value
**register tests:** Register READ/WRITE, Branch true/false routing
**accum tests:** CLEAR, ADD 1/2/4, accumulation sequence

## Project Structure

```
fpga/
├── README.md
├── DEVLOG.md                   # Development notes
├── Makefile
├── examples/
│   ├── add/README.md           # ALU demo documentation
│   ├── io/README.md            # I/O demo documentation
│   └── accum/README.md         # Accumulator demo documentation
├── rtl/
│   ├── blink.v                 # Toolchain validation
│   └── fluid/
│       ├── token_defs.vh       # Token format (256-bit)
│       ├── pe_interface.vh     # PE interface macros
│       ├── pe_port_collector.v # Reusable N-port collector
│       ├── pe_output_stage.v   # Reusable output packaging
│       ├── pe_alu_core.v       # Pure combinational ALU
│       ├── pe_alu.v            # ALU PE (composed)
│       ├── pe_register.v       # Register PE (dual-mode)
│       ├── pe_branch.v         # Branch PE (conditional routing)
│       ├── pe_button.v         # Button input PE
│       ├── pe_led_sink.v       # LED output PE
│       ├── pe_uart_io.v        # UART debug/output PE
│       ├── pe_sink.v           # Generic output collector
│       ├── token_rom.v         # Hardcoded test tokens
│       ├── router.v            # Token router
│       ├── debug_uart.v        # UART debug monitor
│       ├── top_add.v           # add demo top-level
│       ├── top_io.v            # io demo top-level
│       ├── top_accum.v         # accum demo top-level
│       └── PE_DEVELOPMENT.md   # Guide for creating new PEs
├── constraints/
│   ├── tang_primer_20k_fluid.cst   # add demo pins
│   └── tang_primer_20k_io.cst      # io demo pins
├── scripts/
│   ├── build_add.tcl           # add demo build
│   ├── build_io.tcl            # io demo build
│   ├── build_accum.tcl         # accum demo build
│   └── gowin_build.sh          # Build wrapper
└── test/
    ├── Makefile
    ├── test_fluid.py           # add demo tests
    ├── test_io.py              # io demo tests
    ├── test_register.py        # register/branch PE tests
    └── test_accum.py           # accumulator tests
```

## FLUID Demo: add.json

Validates basic dataflow execution: `2 + 3 = 5`

### Architecture

```
┌─────────────┐      ┌─────────────┐      ┌─────────────┐
│  Token ROM  │─────►│   Router    │─────►│     ALU     │
│  (3 tokens) │      │             │      │  (0x1000)   │
└─────────────┘      │             │      └──────┬──────┘
                     │             │◄────────────┘
                     │             │
                     │             │─────►┌─────────────┐
                     └─────────────┘      │    Sink     │
                                          │  (0xFFFF)   │
                                          └──────┬──────┘
                                                 │
                                                 ▼
                                          ┌─────────────┐
                                          │ Debug UART  │───► Host
                                          └─────────────┘
```

### Token Format (256-bit, big-endian)

```
Bits     Field         Description
───────────────────────────────────
255:240  destination   Target PE ID (u16)
239:232  port          Input port (u8)
231:224  type_tag      Token type (u8): 0x02 = Uint64
223:216  request_id    Request/response tag (u8)
215:208  flags         Control flags (u8)
207:192  sequence_id   Ordering tag (u16)
191:128  value         64-bit payload (u64)
127:0    capability    Reserved for capability data
```

### Test Vectors

**Input (3 tokens to ALU 0x1000):**
| Token | Port | Value | Purpose |
|-------|------|-------|---------|
| 0 | 0 | 2 | Operand A |
| 1 | 1 | 3 | Operand B |
| 2 | 2 | 0 | OP_ADD |

**Output (to Sink 0xFFFF):**
| Port | Value | Result |
|------|-------|--------|
| 0 | 5 | 2 + 3 = 5 |

### Debug UART Format

The debug monitor captures token transfers and sends ASCII:
```
X:DDDD/PP/TT=VVVVVVVVVVVVVVVV\r\n
│ │    │  │  └─ 64-bit value (hex)
│ │    │  └─ type tag (hex)
│ │    └─ port (hex)
│ └─ destination PE ID (hex)
└─ Source: R=ROM, A=ALU_in, O=ALU_out, S=Sink, !=Start
```

## Troubleshooting

### PR2017: dedicated pin error
A13 (READY) and C13 (DONE) are dedicated pins. Build scripts handle this:
```tcl
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
```

### No UART output
1. Check correct port: usually `/dev/ttyUSB1`
2. Ensure dialout group membership: `sudo usermod -a -G dialout $USER`
3. Re-flash to trigger startup messages

### Simulation passes but hardware fails
Check synthesis register count in reports. Gowin aggressively optimizes constants.
Use `(* syn_keep = 1 *)` attribute to preserve signals.

## Development Log

### 2025-02-17: pe_register and Accumulator Demo

- Implemented `pe_register` (dual-mode: single-token and 3-port protocols)
- Implemented `pe_branch` (conditional routing)
- Created accumulator demo: CLEAR/ADD 1/ADD 2/ADD 4 buttons
- All simulation tests pass (7/7 register, 7/7 accum)
- Hardware verified: LEDs show correct accumulated values

### 2025-02-17: add.json Demo Working

**Breakthrough:** Full dataflow execution confirmed on hardware via UART debug.

Key fixes during development:
1. LED pin mapping was reversed in constraints
2. Synthesis optimizing away token constants - fixed with wire declarations
3. Added sticky debug signals to capture transient states
4. Created debug_uart module for real-time token flow visibility

UART capture showing successful computation:
```
R:1000/00/02=0000000000000002  <- ROM sends value 2
A:1000/00/02=0000000000000002  <- ALU receives it
O:FFFF/00/02=0000000000000005  <- ALU outputs 5
S:FFFF/00/02=0000000000000005  <- Sink receives result
```

### 2025-02-13: Initial Setup

- Tang Primer 20K toolchain setup (Gowin IDE + openFPGALoader)
- Blink demo working
- Basic RTL structure created

## References

- [Tang Primer 20K Wiki](https://wiki.sipeed.com/hardware/en/tang/tang-primer-20k/primer-20k.html)
- [Gowin Tcl Commands (SUG1220)](https://cdn.gowinsemi.com.cn/SUG1220E.pdf)
- [FLUID Emulator](../emulator/) - Software reference implementation
