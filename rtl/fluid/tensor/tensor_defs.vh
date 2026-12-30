// FLUID-SmolLM2-135M Canonical 256-Bit Definitions (tensor_defs.vh)
//
// ZERO custom packet format! Uses the EXACT canonical 256-bit FLUID token from
// `fpga/rtl/fluid/token_defs.vh` via `fluid_llm_defs.vh`:
//   - [255:240] destination  (16-bit canonical PE ID from pe_interface.vh + 0xD000 Tensor class)
//   - [239:232] port         (8-bit PE input port / logical graph node on multi-node linear PE)
//   - [231:224] type_tag     (TTYPE_UINT64 / TTYPE_CAP_RESP / TTYPE_ERROR)
//   - [223:216] request_id   (8-bit tagged request ID, preserved losslessly across all hops)
//   - [215:208] flags        (bit 0=reset_ctx, bit 1=skip_lm, bits [6:2]=layer_id 0..30, bit 7=sub_phase)
//   - [207:192] sequence_id  (16-bit chunk index: 0..287 for d=576, 0..95 for d_kv=192, 0..767 for d_ff=1536)
//   - [191:128] value        (64-bit ACTUAL TENSOR DATA CHUNK = 2 x signed Q15.16 elements!)
//   - [127:120] cap_tag      (8-bit capability tag, 1=MEM)
//   - [119:112] cap_rights   (8-bit R/W/X rights)
//   - [111:80]  cap_base     (32-bit DDR3 beat base)
//   - [79:48]   cap_bound    (32-bit DDR3 beat bound, exclusive)
//   - [47:32]   owner_pid    (16-bit hardware-minted owner PID)
//   - [31:16]   caller_pid   (16-bit caller PID)
//   - [15:0]    instance_id  (16-bit graph node / temporal PE instance ID)

`ifndef TENSOR_DEFS_VH
`define TENSOR_DEFS_VH

`include "fluid_cap_defs.vh"

// =============================================================================
// Canonical FLUID Tensor / Fork / I/O PE IDs (aligned with pe_interface.vh)
// =============================================================================
`define PE_CLASS_TENSOR  16'hD000
`define PE_ID_EMBED      16'hD000
`define PE_ID_RMSNORM    16'hD100
`define PE_ID_MATMUL_Q   16'hD200
`define PE_ID_MATMUL_K   16'hD201
`define PE_ID_MATMUL_V   16'hD202
`define PE_ID_MATMUL_WO  16'hD203
`define PE_ID_MATMUL_W1  16'hD204
`define PE_ID_MATMUL_W2  16'hD205
`define PE_ID_ATTN_KV    16'hD300
`define PE_ID_VEC_ADD    16'hD400
`define PE_ID_LM_HEAD    16'hD500
`define PE_ID_ROPE       16'hD600
`define PE_ID_SWIGLU     16'hD700

`define PE_ID_FORK_RES   16'h6000
`define PE_ID_FORK_QKV   16'h6001
`define PE_ID_FORK_GU    16'h6002
`define PE_ID_UART_OUT   16'hC000

// =============================================================================
// SmolLM2-135M Geometry Constants (DDR3 AWQ + NF4_LUT7_G32 Packing)
// =============================================================================
`define TENSOR_LAYERS    30
`define TENSOR_D         576
`define TENSOR_D_KV      192
`define TENSOR_D_FF      1536
`define TENSOR_HEADS     9
`define TENSOR_KV_HEADS  3
`define TENSOR_HEAD_DIM  64
`define TENSOR_VOCAB     49152
`define TENSOR_MAX_SEQ   512

// Chunk counts (2 x Q15.16 32-bit elements per 64-bit FLUID token value!)
`define TENSOR_D_CHUNKS    288
`define TENSOR_KV_CHUNKS   96
`define TENSOR_FF_CHUNKS   768

// Canonical token.flags[7:0] layout for SmolLM2 tagged-token dataflow
`define SFLAG_RST_BIT    0
`define SFLAG_SKIPLM_BIT 1
`define SFLAG_LAYER_LO   2
`define SFLAG_LAYER_HI   6
`define SFLAG_SUB_BIT    7   // 0 = Attention block (LN1/QKV), 1 = FFN block (LN2/GateUp)

`define GET_SFLAG_RST(tok)    tok[`TOKEN_FLAGS_LO + `SFLAG_RST_BIT]
`define GET_SFLAG_SKIPLM(tok) tok[`TOKEN_FLAGS_LO + `SFLAG_SKIPLM_BIT]
`define GET_SFLAG_LAYER(tok)  tok[`TOKEN_FLAGS_LO + `SFLAG_LAYER_HI : `TOKEN_FLAGS_LO + `SFLAG_LAYER_LO]
`define GET_SFLAG_SUB(tok)    tok[`TOKEN_FLAGS_LO + `SFLAG_SUB_BIT]

// =============================================================================
// DDR3 128-Bit Beat Offsets (AWQ + NF4_LUT7_G32: 68.26 MB = 4,473,832 beats)
// Exact bit-identical layout with existing flashed DDR3 weights & sim_data!
// =============================================================================
`define BEAT_OFF_GAMMA     23'd8          // 8-beat file header + 61 x 72 = 4,392 beats (int16 Q3.12 gamma)
`define BEAT_OFF_ROPE      23'd4400       // 512 x 8 = 4,096 beats (int16 Q1.14 cos/sin)
`define BEAT_OFF_LAYERS    23'd8496       // 30 x 117,504 = 3,525,120 beats

`define LAYER_BEATS        23'd117504
`define L_OFF_WQ           23'd0          // 576 x 576  = 11,016 beats (648 superblocks)
`define L_OFF_WK           23'd11016      // 192 x 576  =  3,672 beats (216 superblocks)
`define L_OFF_WV           23'd14688      // 192 x 576  =  3,672 beats (216 superblocks)
`define L_OFF_WO           23'd18360      // 576 x 576  = 11,016 beats (648 superblocks)
`define L_OFF_WGATE        23'd29376      // 1536 x 576 = 29,376 beats (1,728 superblocks)
`define L_OFF_WUP          23'd58752      // 1536 x 576 = 29,376 beats (1,728 superblocks)
`define L_OFF_WDOWN        23'd88128      // 576 x 1536 = 29,376 beats (1,728 superblocks)

`define BEAT_OFF_WTE       23'd3533616    // 49,152 x 576 NF4_G32 = 940,032 beats
`define BEAT_OFF_KV_K      23'd4489216    // 30 x 3 x 512 x 4 = 184,320 beats
`define BEAT_OFF_KV_V      23'd4673536    // 184,320 beats
`define BEAT_OFF_KV_SC     23'd4857856    // 30 x 3 x 512 x 1 =  46,080 beats
`define TENSOR_SLOT_BEATS    23'd4903936    // Total model + private KV-cache beats (74.83 MB)
`define TENSOR_DDR_MAX_BEATS 23'd8388608    // 128 MB DDR3 / 16 B per beat

// Total beats per matrix (NF4_LUT7_G32)
`define BEATS_WQ           22'd11016
`define BEATS_WK           22'd3672
`define BEATS_WV           22'd3672
`define BEATS_WO           22'd11016
`define BEATS_WGATE        22'd29376
`define BEATS_WUP          22'd29376
`define BEATS_WDOWN        22'd29376

// Canonical Boot, Storage I/O & Inter-Board Link PE IDs
`define PE_ID_BOOT         16'hA000
`define PE_ID_SD_IO        16'hC100
`define PE_ID_LINK         16'hC200

// PE_SD_IO / PE_BOOT status codes
`define SD_STAT_OK         4'd0
`define SD_STAT_NOCARD     4'd1
`define SD_STAT_INIT       4'd2
`define SD_STAT_MAGIC      4'd3
`define SD_STAT_READ       4'd4
`define SD_STAT_CAP        4'd5
`define SD_STAT_CRC        4'd6

// Multi-port linear PE logical node ports (Graph Table mapping!)
//   pe_smol_linear_0 (PE_ID_MATMUL_Q = 0xD200, 16 MAC/cyc):
`define LIN0_PORT_WQ       8'd0
`define LIN0_PORT_WO       8'd1
`define LIN0_PORT_WGATE    8'd2
`define LIN0_PORT_WDOWN    8'd3
`define LIN0_PORT_LM       8'd4
//   pe_smol_linear_1 (PE_ID_MATMUL_K = 0xD201,  8 MAC/cyc):
`define LIN1_PORT_WK       8'd0
`define LIN1_PORT_WUP      8'd1
//   pe_smol_linear_2 (PE_ID_MATMUL_V = 0xD202,  8 MAC/cyc):
`define LIN2_PORT_WV       8'd0

`endif
