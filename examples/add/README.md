# Example: add (ALU Computation)

**Status: Verified on hardware!**

Demonstrates the FLUID dataflow architecture with a simple computation: **2 + 3 = 5**

## Dataflow Graph

```
┌─────────────┐
│  Token ROM  │ ─── Injects 3 tokens at startup
└─────────────┘
       │
       ▼
   ┌───────┐
   │Router │ ─── Routes tokens by destination PE ID
   └───────┘
       │
       ▼
   ┌───────┐
   │  ALU  │ ─── 3-port: operand_a=2, operand_b=3, op=ADD
   └───────┘
       │
       ▼
   ┌───────┐
   │ Sink  │ ─── Collects result (value=5)
   └───────┘
       │
       ▼
   ┌───────┐
   │ UART  │ ─── Debug output shows token flow
   └───────┘
```

## Token Sequence

| # | Destination | Port | Value | Purpose |
|---|-------------|------|-------|---------|
| 1 | 0x1000 (ALU) | 0 | 2 | Operand A |
| 2 | 0x1000 (ALU) | 1 | 3 | Operand B |
| 3 | 0x1000 (ALU) | 2 | 0 | Operation (ADD) |

## PEs Used

| PE | ID | Function |
|----|----|----------|
| `token_rom` | - | Injects hardcoded tokens on start |
| `router` | - | Routes tokens to ALU or Sink |
| `pe_alu` | 0x1000 | 3-port ALU (A, B, op) → result |
| `pe_sink` | 0xFFFF | Collects output tokens |
| `debug_uart` | - | Sniffs buses, outputs to UART |

## Build & Flash

```bash
cd fpga/scripts
./gowin_build.sh add
openFPGALoader -b tangprimer20k impl/pnr/project.fs
```

## Expected Output

Connect to UART at 115200 baud:

```
R:1000/00/02=0000000000000002   # ROM → ALU port 0: value 2
R:1000/01/02=0000000000000003   # ROM → ALU port 1: value 3
R:1000/02/02=0000000000000000   # ROM → ALU port 2: op ADD
O:FFFF/00/02=0000000000000005   # ALU → Sink: result 5
```

Format: `X:DDDD/PP/TT=VALUE`
- X = Source (R=ROM, A=ALU_in, O=ALU_out, S=Sink)
- DDDD = Destination PE ID
- PP = Port number
- TT = Token type (02=UINT64)
- VALUE = 64-bit value in hex

## Files

- `../../rtl/fluid/top_add.v` - Top module
- `../../rtl/fluid/token_rom.v` - Token injection
- `../../rtl/fluid/pe_alu.v` - ALU PE
- `../../rtl/fluid/router.v` - Token router
- `../../scripts/build_add.tcl` - Build script
- `../../constraints/tang_primer_20k_fluid.cst` - Pin constraints

## What This Proves

1. **Token format** - 256-bit tokens with destination routing work
2. **Multi-port PEs** - ALU waits for all 3 ports before firing
3. **Router** - Correctly routes tokens by PE ID
4. **Computation** - ALU executes ADD operation correctly
