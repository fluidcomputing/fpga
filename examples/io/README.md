# Example: io (Interactive Button/LED)

**Status: Verified on hardware!**

Demonstrates interactive I/O with the FLUID dataflow architecture: **Button press → LED display**

## Dataflow Graph

```
┌──────────────┐
│  pe_button   │ ─── Generates token on button press
│  (S1-S4)     │     Value = button index (0-3)
└──────────────┘
       │
       ▼
┌──────────────┐
│ pe_led_sink  │ ─── Displays token value on LEDs
│  (6 LEDs)    │     Shows lower 6 bits in binary
└──────────────┘

       │ (parallel sniff)
       ▼
┌──────────────┐
│ pe_uart_io   │ ─── Debug output shows all transfers
└──────────────┘
```

## Button Mapping

| Button | Pin | Token Value | LED Pattern |
|--------|-----|-------------|-------------|
| S1 | T3 | 0 | `000000` |
| S2 | T2 | 1 | `000001` |
| S3 | D7 | 2 | `000010` |
| S4 | C7 | 3 | `000011` |

Note: Buttons use LVCMOS15 voltage level on Tang Primer 20K Dock.

## PEs Used

| PE | ID | Function |
|----|----|----------|
| `pe_button` | 0xD000 | Debounced buttons → tokens |
| `pe_led_sink` | 0xF100 | Token value → LED display |
| `pe_uart_io` | 0xC000 | Debug UART output |

## Build & Flash

```bash
cd fpga/scripts

# Build
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6  # Debian fix
export QT_QPA_PLATFORM=offscreen
gw_sh build_io.tcl

# Flash
openFPGALoader -b tangprimer20k impl/pnr/project.fs
```

## Expected Output

Connect to UART at 115200 baud (`/dev/ttyUSB1`):

```
B:F100/00/02=0000000000000000   # Button 0 (S1) pressed
B:F100/00/02=0000000000000001   # Button 1 (S2) pressed
B:F100/00/02=0000000000000002   # Button 2 (S3) pressed
B:F100/00/02=0000000000000003   # Button 3 (S4) pressed
```

Format: `B:DDDD/PP/TT=VALUE`
- B = Button source
- DDDD = Destination (F100 = LED sink)
- PP = Port (00)
- TT = Type (02 = UINT64)
- VALUE = Button index

## LED Behavior

- LEDs are **active-low** on Tang Primer 20K (accent inverted in hardware)
- Display shows button index in binary
- Value persists until next button press

## Files

- `../../rtl/fluid/top_io.v` - Top module
- `../../rtl/fluid/pe_button.v` - Button input PE
- `../../rtl/fluid/pe_led_sink.v` - LED output PE
- `../../rtl/fluid/pe_uart_io.v` - UART debug/output PE
- `../../scripts/build_io.tcl` - Build script
- `../../constraints/tang_primer_20k_io.cst` - Pin constraints

## What This Proves

1. **Input PEs** - Physical buttons generate valid tokens
2. **Output PEs** - LED sink properly receives and displays values
3. **Debouncing** - Button PE handles mechanical bounce (20ms)
4. **Clean I/O** - No sticky debug registers, proper dataflow sinks
5. **UART debug** - Token flow visible without affecting execution

## vs. Sticky Debug Registers

Previous approach used sticky registers wired to LEDs:
```verilog
// OLD (didn't work on hardware)
if (fire_ack) dbg_fire_ever <= 1'b1;
assign led = ~dbg_fire_ever;
```

New approach uses proper dataflow sinks:
```verilog
// NEW (works!)
pe_led_sink receives token → displays value
```

The dataflow approach is more reliable and matches the emulator architecture.
