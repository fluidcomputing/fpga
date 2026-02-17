# PE Development Guide

How to create new Processing Elements using the modular FLUID FPGA architecture.

## Architecture Overview

Each PE is composed of three reusable building blocks:

```
┌─────────────────────────────────────────────────────────────┐
│                         pe_xxx.v                            │
│  ┌──────────────┐   ┌──────────────┐   ┌────────────────┐  │
│  │    Port      │   │     Core     │   │    Output      │  │
│  │  Collector   │──▶│    Logic     │──▶│    Stage       │  │
│  │              │   │              │   │                │  │
│  └──────────────┘   └──────────────┘   └────────────────┘  │
│   (reusable)         (PE-specific)       (reusable)        │
└─────────────────────────────────────────────────────────────┘
```

| Module | Purpose | Reusable? |
|--------|---------|-----------|
| `pe_port_collector` | Gathers N input tokens, signals when ready to fire | Yes |
| `pe_xxx_core` | PE-specific computation logic | No (you write this) |
| `pe_output_stage` | Packages result into output token | Yes |

## Quick Start: Create a New PE

### Step 1: Define the Core Logic

Create `pe_xxx_core.v` with pure combinational logic:

```verilog
// pe_branch_core.v - Example: conditional branching
`include "token_defs.vh"

module pe_branch_core (
    input  wire [63:0] value,      // Value to route
    input  wire [63:0] condition,  // Condition (0 = false, else true)

    output wire [63:0] result,     // Pass-through value
    output wire        take_branch // Which output to use
);
    assign result = value;
    assign take_branch = (condition != 64'd0);
endmodule
```

### Step 2: Compose the PE

Create `pe_xxx.v` that wires everything together:

```verilog
// pe_branch.v
`include "token_defs.vh"
`include "pe_interface.vh"

module pe_branch #(
    parameter [15:0] PE_ID         = 16'h2000,
    parameter [15:0] OUTPUT_TRUE   = 16'hFFFF,  // Destination if true
    parameter [15:0] OUTPUT_FALSE  = 16'hFFFF,  // Destination if false
    parameter [7:0]  OUTPUT_PORT   = 8'd0
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,

    output wire [`TOKEN_WIDTH-1:0] out_token,
    output wire                    out_valid,
    input  wire                    out_ready
);

    // 1. Port Collector (2 ports: value, condition)
    wire [2*64-1:0] port_values;
    wire [1:0]      port_valid;
    wire [7:0]      meta_req_id;
    wire [7:0]      meta_flags;
    wire [15:0]     meta_seq_id;
    wire            fire_ready;
    wire            fire_ack;

    pe_port_collector #(
        .NUM_PORTS(2),
        .FIRE_POLICY(`FIRE_ALL_PORTS)
    ) collector (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(in_token),
        .in_valid(in_valid),
        .in_ready(in_ready),
        .port_values(port_values),
        .port_valid(port_valid),
        .meta_req_id(meta_req_id),
        .meta_flags(meta_flags),
        .meta_seq_id(meta_seq_id),
        .fire_ready(fire_ready),
        .fire_ack(fire_ack),
        .dbg_any_valid()
    );

    wire [63:0] value     = port_values[0*64 +: 64];
    wire [63:0] condition = port_values[1*64 +: 64];

    // 2. Core Logic
    wire [63:0] result;
    wire        take_branch;

    pe_branch_core core (
        .value(value),
        .condition(condition),
        .result(result),
        .take_branch(take_branch)
    );

    // 3. Output Stage (select destination based on condition)
    wire [15:0] dest = take_branch ? OUTPUT_TRUE : OUTPUT_FALSE;
    wire output_busy;

    pe_output_stage #(
        .OUTPUT_PORT(OUTPUT_PORT),
        .OUTPUT_TYPE(`TTYPE_UINT64)
    ) output_stage (
        .clk(clk),
        .rst_n(rst_n),
        .result_value(result),
        .result_valid(fire_ready && !output_busy),
        .result_ack(fire_ack),
        .meta_req_id(meta_req_id),
        .meta_flags(meta_flags),
        .meta_seq_id(meta_seq_id),
        .out_token(out_token),
        .out_valid(out_valid),
        .out_ready(out_ready),
        .busy(output_busy)
    );

    // Note: For dynamic destination, modify output_stage or build token manually

endmodule
```

### Step 3: Add to Build

Update `scripts/build_add.tcl`:
```tcl
add_file -type verilog ../rtl/fluid/pe_branch_core.v
add_file -type verilog ../rtl/fluid/pe_branch.v
```

Update `test/Makefile`:
```makefile
VERILOG_SOURCES += $(PWD)/../rtl/fluid/pe_branch_core.v
VERILOG_SOURCES += $(PWD)/../rtl/fluid/pe_branch.v
```

## Port Collector Reference

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `NUM_PORTS` | 3 | Number of input ports (1-8) |
| `FIRE_POLICY` | `FIRE_ALL_PORTS` | When to signal ready |

### Fire Policies

| Policy | Behavior | Use Case |
|--------|----------|----------|
| `FIRE_ALL_PORTS` | Wait for all ports to have tokens | ALU, Branch |
| `FIRE_ANY_PORT` | Fire on any token arrival | Sink, Fork input |

### Interface

```verilog
// Outputs to your core logic
output wire [NUM_PORTS*64-1:0] port_values,  // Packed values
output wire [NUM_PORTS-1:0]    port_valid,   // Which ports have data
output wire [7:0]              meta_req_id,  // Preserved from port 0
output wire [7:0]              meta_flags,
output wire [15:0]             meta_seq_id,
output wire                    fire_ready,   // All required ports ready

// Input from your core logic
input  wire                    fire_ack,     // You consumed the data
```

### Extracting Port Values

```verilog
wire [63:0] port0 = port_values[0*64 +: 64];
wire [63:0] port1 = port_values[1*64 +: 64];
wire [63:0] port2 = port_values[2*64 +: 64];
```

## Output Stage Reference

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `OUTPUT_DEST` | `PE_ID_SINK` | Destination PE ID |
| `OUTPUT_PORT` | 0 | Port on destination |
| `OUTPUT_TYPE` | `TTYPE_UINT64` | Token type tag |

### Interface

```verilog
// From your core logic
input  wire [63:0] result_value,   // Computation result
input  wire        result_valid,   // Pulse high when ready
output wire        result_ack,     // Result was accepted

// Status
output wire        busy            // Holding undelivered token
```

### Dynamic Destination

For PEs that need runtime-determined destinations (Branch, Dispatcher):

```verilog
// Option 1: Instantiate multiple output stages
pe_output_stage #(.OUTPUT_DEST(DEST_A)) out_a (...);
pe_output_stage #(.OUTPUT_DEST(DEST_B)) out_b (...);

// Option 2: Build token manually
always @(posedge clk) begin
    if (fire_ready) begin
        out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= selected_dest;
        // ... rest of token fields
    end
end
```

## PE Classes (from pe_interface.vh)

| Class | ID Prefix | Description |
|-------|-----------|-------------|
| `PE_CLASS_ALU` | 0x1xxx | Arithmetic/Logic |
| `PE_CLASS_BRANCH` | 0x2xxx | Conditional routing |
| `PE_CLASS_MEMORY` | 0x3xxx | Load/Store |
| `PE_CLASS_REGISTER` | 0x4xxx | Register file |
| `PE_CLASS_DISPATCHER` | 0x5xxx | Request fan-out |
| `PE_CLASS_FORK` | 0x6xxx | Token duplicator |
| `PE_CLASS_FSM` | 0x7xxx | State machine |
| `PE_CLASS_LOOP` | 0x8xxx | Loop controller |
| `PE_CLASS_TIMER` | 0x9xxx | Delay/timing |
| `PE_CLASS_SCHEDULER` | 0xAxxx | Multi-graph |
| `PE_CLASS_CAPMINT` | 0xBxxx | Capability mint |
| `PE_CLASS_UART` | 0xCxxx | Serial I/O |
| `PE_CLASS_SINK` | 0xFxxx | Output collector |

## Debug Support

Add sticky debug signals to track PE activity:

```verilog
// In your PE
reg dbg_ever_fired;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n)
        dbg_ever_fired <= 1'b0;
    else if (fire_ack)
        dbg_ever_fired <= 1'b1;
end

output wire dbg_fire;
assign dbg_fire = dbg_ever_fired;
```

## Testing

### Simulation (Cocotb)

```python
@cocotb.test()
async def test_branch_true(dut):
    """Test branch takes true path"""
    # Send value=42 to port 0
    # Send condition=1 to port 1
    # Verify output goes to OUTPUT_TRUE destination
```

### Hardware (UART Debug)

The `debug_uart.v` module captures token flow. Look for your PE's class ID in the output:
```
A:2000/00/02=...  <- Token to Branch PE (0x2xxx)
```

## Checklist for New PEs

- [ ] Create `pe_xxx_core.v` with pure logic
- [ ] Create `pe_xxx.v` composing collector + core + output
- [ ] Add to `build_add.tcl`
- [ ] Add to `test/Makefile`
- [ ] Add debug signals
- [ ] Write simulation test
- [ ] Update router if new routing patterns needed
- [ ] Document in this guide

## Examples

| PE | Ports | Fire Policy | Notes | Status |
|----|-------|-------------|-------|--------|
| ALU | 3 (A, B, op) | ALL | Output to single dest | ✓ Implemented |
| Branch | 2 (cond, data) | ALL | Dynamic dest selection | ✓ Implemented |
| Register | 1 or 3 | ALL | Dual-mode protocol | ✓ Implemented |
| Fork | 1 (input) | ANY | Multiple outputs | Planned |
| Sink | 1 (input) | ANY | No output | ✓ Implemented |
| Memory | 3 (addr, data, op) | ALL | May need multi-cycle | Planned |

## Implemented PEs

### pe_register (Dual-Mode)

Supports two protocols:
- **Single-token**: `flags bit 0 = READ/WRITE`, `sequence_id = reg index`
- **3-port**: port 0 = index, port 1 = data, port 2 = operation

Does NOT use pe_port_collector (custom dual-mode logic).

### pe_branch (Conditional Routing)

- Port 0: Condition (0=false, non-zero=true)
- Port 1: Data to route
- Routes to `true_dest` or `false_dest` based on condition
- Preserves data token's type, capability, request_id

Does NOT use pe_port_collector/pe_output_stage (builds token directly for dynamic dest).
