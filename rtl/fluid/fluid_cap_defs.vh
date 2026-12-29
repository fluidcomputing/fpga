// Canonical FLUID 256-Bit Inline Capability Definitions
// Compatible with fpga/rtl/fluid/token_defs.vh

`ifndef FLUID_CAP_DEFS_VH
`define FLUID_CAP_DEFS_VH

`include "token_defs.vh"

// Canonical Capability Mint PE ID
`define PE_ID_CAPMINT       16'hB000

// Inline capability rights & error codes (aligned with emulator/src/token.rs)
`define CAP_RIGHT_READ      8'h01
`define CAP_RIGHT_WRITE     8'h02
`define CAP_RIGHT_EXEC      8'h04

`define ERR_INVALID_CAP     64'h01
`define ERR_RIGHTS_DENIED   64'h02
`define ERR_OUT_OF_BOUNDS   64'h03
`define ERR_PROC_MISMATCH   64'h0C

// Inline capability field extractors on a 256-bit canonical FLUID token
`define GET_CAP_TAG(tok)    tok[`TOKEN_CAP_TAG_HI:`TOKEN_CAP_TAG_LO]
`define GET_CAP_RIGHTS(tok) tok[`TOKEN_CAP_RIGHTS_HI:`TOKEN_CAP_RIGHTS_LO]
`define GET_CAP_BASE(tok)   tok[`TOKEN_CAP_BASE_HI:`TOKEN_CAP_BASE_LO]
`define GET_CAP_BOUND(tok)  tok[`TOKEN_CAP_BOUND_HI:`TOKEN_CAP_BOUND_LO]
`define GET_OWNER_PID(tok)  tok[`TOKEN_CAP_RSV_HI:`TOKEN_CAP_RSV_LO]
`define GET_CALLER_PID(tok) tok[31:16]

`endif // FLUID_CAP_DEFS_VH
