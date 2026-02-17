# FLUID FPGA

RTL implementation of the FLUID dataflow architecture for Tang Primer 20K.

**Status: Working!** The `add.json` demo (2 + 3 = 5) runs correctly on hardware.

## Quick Start

```bash
# On build machine (strix-halo @ 192.168.1.69)
cd ~/fluid-fpga

# Build add.json demo
make demo-add

# Flash to FPGA
make flash

# Capture debug output (115200 baud)
sudo stty -F /dev/ttyUSB1 115200 raw -echo
sudo timeout 5 cat /dev/ttyUSB1
```

Expected UART output:
```
!:BEEF/00/00=DEADCAFE12345678    <- Start marker
R:1000/00/02=0000000000000002    <- ROM: operand A = 2
A:1000/00/02=0000000000000002    <- ALU received operand A
O:FFFF/00/02=0000000000000005    <- ALU output: 2 + 3 = 5
S:FFFF/00/02=0000000000000005    <- Sink received result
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
make          # Run all tests
```

Tests verify:
- Reset generation
- Token ROM injection (3 tokens)
- Router routing decisions
- ALU computation (2 + 3 = 5)
- Result in sink

## Project Structure

```
fpga/
├── README.md
├── Makefile
├── rtl/
│   ├── blink.v                 # Toolchain validation
│   └── fluid/
│       ├── token_defs.vh       # Token format (256-bit)
│       ├── token_rom.v         # Hardcoded test tokens
│       ├── router.v            # Token router
│       ├── pe_alu.v            # ALU processing element
│       ├── pe_sink.v           # Output collector
│       ├── debug_uart.v        # UART debug monitor
│       └── top_add.v           # add.json demo top-level
├── constraints/
│   └── tang_primer_20k_fluid.cst
├── scripts/
│   ├── build_add.tcl           # Gowin build script
│   └── gowin_build.sh          # Build wrapper
└── test/
    ├── Makefile
    └── test_fluid.py           # Cocotb tests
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
