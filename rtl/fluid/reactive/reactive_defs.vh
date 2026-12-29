// Canonical 256-Bit Reactive FLUID Wire Definitions
// Strictly overlays fpga/rtl/fluid/token_defs.vh (ZERO width change!)
// Bit-for-bit aligned with emulator/src/token.rs

`ifndef REACTIVE_DEFS_VH
`define REACTIVE_DEFS_VH

`include "fluid_cap_defs.vh"

// Reactive flag bits in TOKEN_FLAGS (bits [215:208])
`define FLAG_CONTROL            8'h01
`define FLAG_SEQ_VALID          8'h10
`define FLAG_REACTIVE_INV       8'h40
`define FLAG_REACTIVE_PULL      8'h80
`define FLAG_REACTIVE_MASK      8'hC1

`define FLAGS_REACTIVE_DATA     8'h10
`define FLAGS_REACTIVE_INV      8'h51  // CONTROL | REACTIVE_INV | SEQ_VALID
`define FLAGS_REACTIVE_PULL     8'h91  // CONTROL | REACTIVE_PULL | SEQ_VALID
`define FLAGS_REACTIVE_DROP     8'hD1  // CONTROL | REACTIVE_INV | REACTIVE_PULL | SEQ_VALID

// Reactive PE IDs in the demo fabric (strictly aligned with pe_interface.vh classes)
`define PE_ID_RALU0             16'h1000
`define PE_ID_RBRANCH0          16'h2000
`define PE_ID_RMEM0             16'h3000
`define PE_ID_RFORK0            16'h6000
`define PE_ID_RWAIT0            16'h7100

// Reactive ALU opcodes (matching emulator AluOp)
`define RALU_OP_ADD             4'd0
`define RALU_OP_SUB             4'd1
`define RALU_OP_AND             4'd2
`define RALU_OP_OR              4'd3
`define RALU_OP_XOR             4'd4
`define RALU_OP_DIVCHK          4'd15  // Safe shift/div-by-zero check (0 DSPs!)

// Reactive Memory opcodes
`define RMEM_OP_READ            1'b0
`define RMEM_OP_WRITE           1'b1

// Extra error codes (matching emulator token.rs)
`define ERR_DIV_ZERO            64'h0A

// Helper predicates on a 256-bit canonical token
`define IS_R_INV(tok)   ((`GET_FLAGS(tok) & `FLAG_REACTIVE_MASK) == 8'h41)
`define IS_R_PULL(tok)  ((`GET_FLAGS(tok) & `FLAG_REACTIVE_MASK) == 8'h81)
`define IS_R_DROP(tok)  ((`GET_FLAGS(tok) & `FLAG_REACTIVE_MASK) == 8'hC1)
`define IS_R_CTRL(tok)  (`IS_R_INV(tok) || `IS_R_PULL(tok) || `IS_R_DROP(tok))
`define HAS_EPOCH(tok)  ((`GET_FLAGS(tok) & `FLAG_SEQ_VALID) != 8'h00)

`endif // REACTIVE_DEFS_VH
