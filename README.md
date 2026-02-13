# FLUID FPGA

RTL implementation of the FLUID dataflow architecture for Tang Primer 20K.

## Quick Start

```bash
# On strix-halo (192.168.1.69)
cd ~/fluid-fpga

# Build and flash blink demo (toolchain validation)
make
make flash

# Check LEDs are counting in binary
```

## Hardware

**Tang Primer 20K** with **Dock** ext-board:

| Resource | Available |
|----------|-----------|
| LUT4 | 20,736 |
| FF | 15,552 |
| BSRAM | 828 Kb |
| DSP (18×18) | 48 |
| PLL | 4 |
| DDR3 | 128 MB |

### Connections

```
USB-C ──► FTDI FT2232 ──► JTAG (programming)
                     ──► UART (/dev/ttyUSB1, 115200 baud)

Clock: 27 MHz on pin H11
LEDs:  L16, L14, N14, N16, A13*, C13*  (* = dedicated pins, need set_option)
```

### DIP Switches

Set switches **1, 2, 3 to DOWN** for LED access.

## Toolchain

**Gowin IDE Education Edition** (not open-source tools - they lack GW2A-18 support).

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
```

### Environment (Debian Trixie library fixes)

```bash
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6
export QT_QPA_PLATFORM=offscreen
```

## Build Commands

```bash
make              # Build bitstream
make flash        # Flash to SRAM (volatile)
make flash-persistent  # Flash to NOR (persistent)
make detect       # Check FPGA connection
make clean        # Remove build artifacts
```

## Project Structure

```
fpga/
├── README.md
├── Makefile
├── rtl/
│   ├── blink.v                 # Toolchain validation
│   └── fluid/                  # FLUID dataflow RTL
│       ├── pkg_token.sv        # Token format (256-bit)
│       ├── router.sv           # Token router (crossbar)
│       ├── pe_alu.sv           # ALU processing element
│       ├── pe_sink.sv          # Output collector
│       └── top_add.sv          # add.json demo top-level
├── constraints/
│   └── tang_primer_20k.cst
├── scripts/
│   ├── build.tcl               # Gowin build script
│   └── gowin_build.sh          # Build wrapper
├── testbench/
│   └── tb_add.sv               # add.json testbench
└── vectors/
    └── add.hex                 # Test vectors
```

## FLUID Minimal Demo: add.json

Validates basic dataflow execution: `2 + 3 = 5`

### Architecture

```
┌─────────────┐      ┌─────────────┐      ┌─────────────┐
│  Token ROM  │─────▶│   Router    │─────▶│     ALU     │
│  (3 tokens) │      │             │      │  (0x1000)   │
└─────────────┘      │             │      └──────┬──────┘
                     │             │◀────────────┘
                     │             │
                     │             │─────▶┌─────────────┐
                     └─────────────┘      │    Sink     │
                                          │  (0xFFFF)   │
                                          └──────┬──────┘
                                                 │
                                                 ▼
                                          ┌─────────────┐
                                          │   UART TX   │───▶ Host
                                          └─────────────┘
```

### Token Format (256-bit, big-endian)

```
Bits   Field          Description
─────────────────────────────────────
255:240  destination   Target PE ID (u16)
239:232  port          Input port (u8)
231:224  type_tag      Token type (u8): 0x02 = Uint64
223:216  request_id    Request/response tag (u8)
215:208  flags         Control flags (u8)
207:192  sequence_id   Ordering tag (u16)
191:128  value         64-bit payload (u64)
127:120  cap_tag       Capability type (u8)
119:112  cap_rights    Rights bits (u8)
111:80   cap_base      Base address (u32)
79:48    cap_bound     Bound address (u32)
47:32    cap_reserved  Reserved (u16)
31:0     reserved      Process ID etc (u32)
```

### Test Vectors

**Input (3 tokens to ALU):**
```
Token 0: dest=0x1000, port=0, value=2  (operand A)
Token 1: dest=0x1000, port=1, value=3  (operand B)
Token 2: dest=0x1000, port=2, value=0  (OP_ADD)
```

**Expected output:**
```
Token:   dest=0xFFFF, port=0, value=5  (result)
```

### Validation

```bash
# Build add demo
make demo-add

# Flash and run
make flash

# Read result via UART
head -c 32 /dev/ttyUSB1 | xxd
# Expected: ff ff 00 02 00 00 00 00 00 00 00 00 00 00 00 05 ...
#                                               └─ value = 5 ✓
```

## Troubleshooting

### PR2017: dedicated pin error

A13 (READY) and C13 (DONE) are dedicated pins. Add to `build.tcl`:
```tcl
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
```

### FT_Done_MM_Var symbol error

```bash
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6
```

### Qt platform plugin error

```bash
export QT_QPA_PLATFORM=offscreen
```

## References

- [Tang Primer 20K Wiki](https://wiki.sipeed.com/hardware/en/tang/tang-primer-20k/primer-20k.html)
- [Gowin Tcl Commands (SUG1220)](https://cdn.gowinsemi.com.cn/SUG1220E.pdf)
- [FLUID Emulator](../emulator/) - Software reference implementation
