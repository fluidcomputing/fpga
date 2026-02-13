// FLUID Token Format Definitions
// 256-bit token, big-endian wire format
//
// Byte layout (matches emulator token.rs):
//   Bytes 0-1:   destination (u16)
//   Byte 2:      port (u8)
//   Byte 3:      type_tag (u8)
//   Byte 4:      request_id (u8)
//   Byte 5:      flags (u8)
//   Bytes 6-7:   sequence_id (u16)
//   Bytes 8-15:  value (u64)
//   Byte 16:     cap_tag (u8)
//   Byte 17:     cap_rights (u8)
//   Bytes 18-21: cap_base (u32)
//   Bytes 22-25: cap_bound (u32)
//   Bytes 26-27: cap_reserved (u16)
//   Bytes 28-31: reserved (u32)

`ifndef TOKEN_DEFS_VH
`define TOKEN_DEFS_VH

// Token width
`define TOKEN_WIDTH     256

// Field bit positions (big-endian: MSB is byte 0)
// Byte 0 is bits [255:248], Byte 31 is bits [7:0]
`define TOKEN_DEST_HI       255
`define TOKEN_DEST_LO       240
`define TOKEN_PORT_HI       239
`define TOKEN_PORT_LO       232
`define TOKEN_TYPE_HI       231
`define TOKEN_TYPE_LO       224
`define TOKEN_REQ_ID_HI     223
`define TOKEN_REQ_ID_LO     216
`define TOKEN_FLAGS_HI      215
`define TOKEN_FLAGS_LO      208
`define TOKEN_SEQ_ID_HI     207
`define TOKEN_SEQ_ID_LO     192
`define TOKEN_VALUE_HI      191
`define TOKEN_VALUE_LO      128
`define TOKEN_CAP_TAG_HI    127
`define TOKEN_CAP_TAG_LO    120
`define TOKEN_CAP_RIGHTS_HI 119
`define TOKEN_CAP_RIGHTS_LO 112
`define TOKEN_CAP_BASE_HI   111
`define TOKEN_CAP_BASE_LO   80
`define TOKEN_CAP_BOUND_HI  79
`define TOKEN_CAP_BOUND_LO  48
`define TOKEN_CAP_RSV_HI    47
`define TOKEN_CAP_RSV_LO    32
`define TOKEN_RSV_HI        31
`define TOKEN_RSV_LO        0

// Token types (matches TokenType enum in emulator)
`define TTYPE_NULL      8'h00
`define TTYPE_INT64     8'h01
`define TTYPE_UINT64    8'h02
`define TTYPE_FLOAT64   8'h03
`define TTYPE_PTR       8'h04
`define TTYPE_SPIKE     8'h05
`define TTYPE_CAP_REQ   8'h06
`define TTYPE_CAP_RESP  8'h07
`define TTYPE_ERROR     8'h08
`define TTYPE_ANALOG    8'h09
`define TTYPE_OPTICAL   8'h0A

// PE class IDs (upper 4 bits of 16-bit PE ID)
`define PE_CLASS_ALU        16'h1000
`define PE_CLASS_BRANCH     16'h2000
`define PE_CLASS_MEMORY     16'h3000
`define PE_CLASS_REGISTER   16'h4000
`define PE_CLASS_DISPATCHER 16'h5000
`define PE_CLASS_FORK       16'h6000
`define PE_CLASS_FSM        16'h7000
`define PE_CLASS_SINK       16'hF000

// Special PE IDs
`define PE_SINK             16'hFFFF

// ALU operations (matches AluOp enum)
`define ALU_OP_ADD      8'd0
`define ALU_OP_SUB      8'd1
`define ALU_OP_AND      8'd2
`define ALU_OP_OR       8'd3
`define ALU_OP_XOR      8'd4
`define ALU_OP_SHL      8'd5
`define ALU_OP_SHR      8'd6
`define ALU_OP_SRA      8'd7
`define ALU_OP_EQ       8'd8
`define ALU_OP_NE       8'd9
`define ALU_OP_LT       8'd10
`define ALU_OP_LTU      8'd11
`define ALU_OP_GE       8'd12
`define ALU_OP_GEU      8'd13
`define ALU_OP_MUL      8'd14
`define ALU_OP_DIV      8'd15
`define ALU_OP_DIVU     8'd16
`define ALU_OP_MOD      8'd17
`define ALU_OP_MODU     8'd18

// Helper macros for field extraction
`define GET_DEST(tok)      tok[`TOKEN_DEST_HI:`TOKEN_DEST_LO]
`define GET_PORT(tok)      tok[`TOKEN_PORT_HI:`TOKEN_PORT_LO]
`define GET_TYPE(tok)      tok[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO]
`define GET_REQ_ID(tok)    tok[`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO]
`define GET_FLAGS(tok)     tok[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO]
`define GET_SEQ_ID(tok)    tok[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO]
`define GET_VALUE(tok)     tok[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO]

`endif
