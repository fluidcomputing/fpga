# Example: accum (Accumulator with pe_register)

**Status: Verified on hardware!**

Demonstrates `pe_register` in an accumulator with CLEAR and ADD operations.

## Operation

| Button | Pin | Action |
|--------|-----|--------|
| S1 | T3 | CLEAR (set to 0) |
| S2 | T2 | ADD 1 |
| S3 | D7 | ADD 2 |
| S4 | C7 | ADD 4 |

LEDs show the accumulated value in binary (6 bits, range 0-63).

## Architecture

```
┌──────────────┐
│  pe_button   │ ─── Button press generates token (value = button index)
└──────────────┘
       │
       ▼
┌──────────────┐
│ Orchestrator │ ─── State machine sequences operations
│ (top_accum)  │
└──────────────┘
       │
       ▼
┌──────────────┐
│ pe_register  │ ─── Stores accumulated value
│  (reg[0])    │     Single-token protocol: READ/WRITE via flags
└──────────────┘
       │
       ▼
┌──────────────┐
│    LEDs      │ ─── Display register value (6-bit binary)
└──────────────┘
```

## pe_register Protocol

This example uses **single-token mode**:

```
READ:  flags=0x00, sequence_id=reg_index → returns current value
WRITE: flags=0x01, sequence_id=reg_index, value=data → stores and echoes value
```

## Accumulator Logic

For CLEAR (button 0):
```
Register WRITE: flags=0x01, value=0
```

For ADD (buttons 1,2,3):
```
1. Register READ → get current value
2. Add button_value (1, 2, or 4)
3. Register WRITE → store new value
```

## PEs Used

| PE | ID | Function |
|----|----|----------|
| `pe_button` | 0xD000 | Debounced button input |
| `pe_register` | 0x4000 | Value storage (single register) |
| `pe_uart_io` | 0xC000 | UART debug output |

## Build & Flash

```bash
cd fpga/scripts

# Build
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6  # Debian fix
export QT_QPA_PLATFORM=offscreen
gw_sh build_accum.tcl

# Flash
openFPGALoader -b tangprimer20k impl/pnr/project.fs
```

## Expected UART Output (115200 baud)

```
B:0000/00/02=0000000000000001   # Button 1 pressed
G:4000/00/02=0000000000000000   # Generated READ token
R:0000/00/02=0000000000000000   # Register returns 0
G:4000/00/02=0000000000000001   # Generated WRITE token (0 + 1 = 1)
R:0000/00/02=0000000000000001   # Register echoes written value
```

Labels:
- B = Button
- G = Generated (by orchestrator)
- R = Register output

## Simulation

```bash
cd fpga/test
make TEST=accum
```

Tests:
- Reset completes
- Register starts at 0
- ADD 1 works
- ADD 2 works
- ADD 4 works
- CLEAR works
- Full accumulation sequence (1+2+4=7)

## Files

- `../../rtl/fluid/top_accum.v` - Hardware top module
- `../../rtl/fluid/top_accum_test.v` - Simulation top module
- `../../rtl/fluid/pe_register.v` - Register PE
- `../../rtl/fluid/pe_button.v` - Button input PE
- `../../scripts/build_accum.tcl` - Build script
- `../../test/test_accum.py` - Simulation tests

## What This Proves

1. **pe_register** - Single-token READ/WRITE protocol works
2. **State machine orchestration** - Read-modify-write sequence
3. **Accumulation** - Multiple operations on shared state
4. **Button debouncing** - Clean input from mechanical switches

## Future: Full Dataflow

This demo uses a state machine for orchestration. A pure dataflow version would require:

1. **pe_fork** - Duplicate button token for READ trigger and ADD operand
2. **pe_dispatcher** - Sequence operations without explicit state machine
3. **pe_alu** - Perform addition in dataflow

The state machine approach demonstrates the PE functionality while keeping the example simple.
