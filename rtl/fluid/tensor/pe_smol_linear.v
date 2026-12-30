// Canonical 256-Bit FLUID Pipelined Streaming NF4_LUT7_G32 Linear PE (pe_smol_linear)
//
// ZERO smol_tensor_mem! ZERO hardcoded transformer FSM! ZERO self-looping baton!
//
// Instantiated IN TRUE HARDWARE PARALLEL in `fluid_smol_fabric`:
//   - u_lin0 (PE_ID_MATMUL_Q = 0xD200, MAC_LANES = 16, ROLE = 0):
//       Port 0: WQ    (576 ->  576, sub=0) -> PE_ID_ROPE:0
//               WGATE (576 -> 1536, sub=1) -> PE_ID_SWIGLU:0
//       Port 1: WO    (576 ->  576)        -> PE_ID_VEC_ADD:1
//       Port 3: WDOWN (1536 -> 576)        -> PE_ID_VEC_ADD:1
//       Port 4: LM    (576 -> VOCAB argmax)-> PE_SINK:0
//   - u_lin1 (PE_ID_MATMUL_K = 0xD201, MAC_LANES = 8,  ROLE = 1):
//       Port 0: WK+WV (576 ->  192+192, sub=0) -> PE_ID_ROPE:1 (K) & PE_ID_ATTN_KV:2 (V)
//               WUP   (576 -> 1536,     sub=1) -> PE_ID_SWIGLU:1
//
// High-Throughput 7-Stage Pipelined NF4_LUT7_G32 Engine (ZERO ALU54D / MULTADDALU18X18 / MULTALU36X18!):
//   - Zero-bubble overlapped beat pop: 2.00 cyc/beat on 16-MAC (605 MB/s, saturates DDR3!),
//     4.00 cyc/beat on 8-MAC (302 MB/s; 24 combined MAC/cyc = 907 MB/s during Q||KV & GATE||UP!)
//   - Deadlock-free 272-beat (16-superblock) DDR3 bursts for m_row >= 4 (17-beat for m_row < 4
//     so pe_smol_rope always gets DDR3 grant to load cos/sin before long bursts start!)
//   - Local overlapped scale/shift/accumulate pipeline (1x MULT18X18 + 1x MULT36X36 + 1-cyc barrel
//     shift + 24+24 split fabric acc): ZERO smol_mul_service calls during MACs!

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_linear #(
    parameter [15:0] PE_ID       = `PE_ID_MATMUL_Q,
    parameter        MAC_LANES   = 16,          // 16, 8, or 4
    parameter        ROLE        = 0,           // 0=LIN0, 1=LIN1, 2=LIN2
    parameter        NUM_LAYERS  = `SMOL_LAYERS,
    parameter        VOCAB_SIZE  = `SMOL_VOCAB,
    parameter        ENFORCE_CAP    = 1,
    parameter        TP_ONLY        = 0,
    parameter        TP_BAL_21      = 0,
    parameter        NO_LOCAL_QUANT = 0
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,
    input  wire in_cap_sealed,
    `PE_OUTPUT_PORTS,
    output wire out_cap_sealed,

    input  wire       err_flush_valid,
    input  wire [7:0] err_flush_req_id,
    input  wire [1:0] tp_mode,

    // Local quantizer mirror (u_lin0 -> u_lin1 when NO_LOCAL_QUANT=1: 1 shared 32b bus for sx & xq + qexp[63:32]!)
    output wire        qloc_sx_we,
    output wire        qloc_xq_we,
    output wire [5:0]  qloc_grp,
    output wire [2:0]  qloc_widx,
    output wire [31:0] qloc_data,
    output wire        qloc_done,
    input  wire        qloc_in_sx_we,
    input  wire        qloc_in_xq_we,
    input  wire [5:0]  qloc_in_grp,
    input  wire [2:0]  qloc_in_widx,
    input  wire [31:0] qloc_in_data,
    input  wire        qloc_in_done,

    // TP quantized SwiGLU export (ROLE==0 -> u_link; high 32b reuses qloc_data!) & remote group import
    output wire        qexp_valid,
    output wire [7:0]  qexp_tag,
    output wire [31:0] qexp_data_lo,
    input  wire        qimp_fire,
    input  wire        qimp_is_sx,
    input  wire [5:0]  qimp_grp,
    input  wire [2:0]  qimp_widx,
    input  wire [31:0] qimp_wdata,
    output wire        qimp_ready,
    input  wire        tp_qgrp_done,

    // Multi-port DDR3 service read port
    output reg          ddr_rd_start,
    input  wire         ddr_rd_grant,
    output wire [22:0]  ddr_rd_beat_addr,
    output wire [11:0]  ddr_rd_beat_cnt,
    output wire [22:0]  ddr_rd_cap_base,
    output wire [23:0]  ddr_rd_cap_bound,
    input  wire         ddr_rd_valid,
    input  wire [127:0] ddr_rd_data,
    output wire         ddr_rd_ready,
    output wire         ddr_rd_will_pop,
    output wire         ddr_rd_b0_stall,

    // Shared 3-port group-quantization divider service (quant multiplies reuse local MULT36X36 at 1 elem/cyc!)
    output reg         qdiv_req_valid,
    output wire [31:0] qdiv_req_amax,
    input  wire        qdiv_resp_valid,
    input  wire [35:0] qdiv_resp_inv_step,
    input  wire [31:0] qdiv_resp_sx,

    output wire dbg_busy,
    output wire dbg_mac_active,
    output wire dbg_sub_phase,
    output wire dbg_ddr_stall,
    output wire dbg_lm_active,
    output wire dbg_cap_err
);

    localparam BEAT_STEPS = 32 / MAC_LANES; // 2 (16-MAC), 4 (8-MAC), or 8 (4-MAC)
    localparam REM_W      = (TP_ONLY != 0 && TP_BAL_21 != 0 && ROLE == 1) ? 18 : 19;
    localparam ROW_W      = (TP_ONLY != 0 && TP_BAL_21 != 0) ? ((ROLE == 0) ? 14 : 13) : 15;
    localparam GRP_W      = 6;  // Both ROLE 0 & ROLE 1 support 48-group WDOWN (48 < 2^6)!
    localparam STP_W      = (MAC_LANES == 16) ? 1 : (MAC_LANES == 8) ? 2 : 3;
    localparam integer LM0_ROWS    = VOCAB_SIZE / 2;
    localparam integer LM1_ROWS    = VOCAB_SIZE - LM0_ROWS;
    // Balanced TP shard sizes (8-row superblock aligned): 2:1 when TP_BAL_21=1 (16+8 MAC), else 1:1:1:1 symmetric!
    localparam integer LM_TP0_ROWS = (TP_BAL_21 != 0) ? ((((LM0_ROWS * 2) / 3) / 8) * 8) : (VOCAB_SIZE / 4);
    localparam integer LM_TP1_ROWS = LM0_ROWS - LM_TP0_ROWS;
    localparam [22:0]  LM0_BEATS   = (LM0_ROWS * 18 / 16) * 17;
    localparam [22:0]  LM1_BEATS   = (LM1_ROWS * 18 / 16) * 17;
    localparam [22:0]  LM_TP0_BEATS= (LM_TP0_ROWS * 18 / 16) * 17;
    localparam [22:0]  LM_TP1_BEATS= (LM_TP1_ROWS * 18 / 16) * 17;
    localparam [ROW_W-1:0] LM_LAST_ROW = (ROLE == 0) ? (LM0_ROWS - 1) : (LM1_ROWS - 1);
    localparam [ROW_W-1:0] LM_TP_LAST  = (ROLE == 0) ? (LM_TP0_ROWS - 1) : (LM_TP1_ROWS - 1);

    wire tp_en   = (TP_ONLY != 0) ? 1'b1 : (tp_mode != 2'd0);
    wire tp_rank = tp_mode[1];
    wire [ROW_W-1:0] active_lm_last_row = tp_en ? LM_TP_LAST : LM_LAST_ROW;

    // 16-entry signed 7-bit NormalFloat4 codebook [-63..+63]
    function signed [6:0] nf4_dec;
        input [3:0] idx;
        begin
            case (idx)
                4'd0:  nf4_dec = -7'sd63;
                4'd1:  nf4_dec = -7'sd44;
                4'd2:  nf4_dec = -7'sd33;
                4'd3:  nf4_dec = -7'sd25;
                4'd4:  nf4_dec = -7'sd18;
                4'd5:  nf4_dec = -7'sd12;
                4'd6:  nf4_dec = -7'sd6;
                4'd7:  nf4_dec =  7'sd0;
                4'd8:  nf4_dec =  7'sd5;
                4'd9:  nf4_dec =  7'sd10;
                4'd10: nf4_dec =  7'sd16;
                4'd11: nf4_dec =  7'sd21;
                4'd12: nf4_dec =  7'sd28;
                4'd13: nf4_dec =  7'sd35;
                4'd14: nf4_dec =  7'sd46;
                default: nf4_dec = 7'sd63;
            endcase
        end
    endfunction

    // Combined local 32-elem group buffer [0:31] + Slot-0 sx [64:111] + Slot-1 sx [128:175] in 1 BSRAM!
    (* syn_ramstyle = "block_ram" *) reg [31:0] local_mem [0:255];
    wire        grp_we, sx_we;
    wire [4:0]  grp_waddr;
    wire signed [31:0] grp_wdata;
    wire        local_we;
    wire [7:0]  local_waddr;
    wire [31:0] local_wdata;
    wire [7:0]  local_raddr;
    reg  [31:0] local_rdata;
    wire signed [31:0] grp_rdata = $signed(local_rdata);
    wire [31:0]        sx_rdata  = local_rdata;

    always @(posedge clk) begin
        if (local_we) local_mem[local_waddr] <= local_wdata;
        local_rdata <= local_mem[local_raddr];
    end

    // Local INT8 quantized activation BSRAMs: 4 (16-MAC), 2 (8-MAC), or 1 (4-MAC) — holds BOTH Slot 0 & Slot 1 (0 extra BSRAMs!)
    (* syn_ramstyle = "block_ram" *) reg [31:0] xq_0 [0:511];
    (* syn_ramstyle = "block_ram" *) reg [31:0] xq_1 [0:511];
    (* syn_ramstyle = "block_ram" *) reg [31:0] xq_2 [0:255];
    (* syn_ramstyle = "block_ram" *) reg [31:0] xq_3 [0:255];

    wire [3:0]  xq_we_oh;
    wire [8:0]  xq_waddr;
    wire [31:0] xq_wdata;
    wire [8:0]  xq_raddr;
    reg  [31:0] xq_r0, xq_r1, xq_r2, xq_r3;

    always @(posedge clk) begin
        if (xq_we_oh[0]) xq_0[xq_waddr] <= xq_wdata;
        if (MAC_LANES >= 8) begin
            if (xq_we_oh[1]) xq_1[xq_waddr] <= xq_wdata;
        end
        if (MAC_LANES == 16) begin
            if (xq_we_oh[2]) xq_2[xq_waddr[7:0]] <= xq_wdata;
            if (xq_we_oh[3]) xq_3[xq_waddr[7:0]] <= xq_wdata;
        end
        xq_r0 <= xq_0[xq_raddr];
        if (MAC_LANES >= 8) xq_r1 <= xq_1[xq_raddr];
        if (MAC_LANES == 16) begin
            xq_r2 <= xq_2[xq_raddr[7:0]];
            xq_r3 <= xq_3[xq_raddr[7:0]];
        end
    end

    // Compact 4-bit FSM (15 states -> 1 LUT4 per state compare!)
    localparam S_COLLECT    = 4'd0;
    localparam S_WR_EVEN    = 4'd1;
    localparam S_WR_ODD     = 4'd2;
    localparam S_Q_DIVW     = 4'd3;
    localparam S_CHECK0     = 4'd4;
    localparam S_Q_MUL      = 4'd5;
    localparam S_Q_WAIT     = 4'd6;
    localparam S_CHECK      = 4'd7;
    localparam S_CHECK2     = 4'd8;
    localparam S_BURST      = 4'd9;
    localparam S_MAC_RUN    = 4'd10;
    localparam S_MAC_DRAIN  = 4'd11;
    localparam S_EMIT       = 4'd12;
    localparam S_CHECK3     = 4'd13;
    localparam S_WR_CMP     = 4'd14;
    localparam S_ERR        = 4'd15;

    reg [3:0]   state;
    reg         in_ready_r;
    // Compact lossless held token metadata
    reg [7:0]   h_req_id;
    reg [7:0]   h_flags;
    reg [127:0] h_cap_tail;
    reg         held_sealed;
    reg         mat_cap_ok_r;
    reg [3:0]   mat_cap_err_r;
    reg [2:0]   active_port;
    reg [3:0]   err_code_r;
    reg         cap_err_sticky;

    // Minimal output registers (3-bit registered out_dst_sel_r replaces combinational dest/port decode -> -4 LUT levels!)
    reg [2:0]   out_dst_sel_r;  // 0=ROPE, 1=ATTN(V), 2=SWIGLU, 3=VEC_ADD:1, 4=VEC_ADD:LM, 7=SINK(ERR)
    reg [9:0]   out_seq_r;
    reg         out_valid_r;
    reg         out_sealed_r;

    wire [7:0]  in_port  = `GET_PORT(in_token);
    wire [9:0]  in_seq   = in_token[`TOKEN_SEQ_ID_LO + 9 : `TOKEN_SEQ_ID_LO];
    wire [4:0]  h_layer  = h_flags[`SFLAG_LAYER_HI : `SFLAG_LAYER_LO];
    wire        h_sub    = h_flags[`SFLAG_SUB_BIT];
    wire [22:0] h_cbase  = h_cap_tail[`TOKEN_CAP_BASE_LO + 22 : `TOKEN_CAP_BASE_LO];
    wire [23:0] h_cbound = h_cap_tail[`TOKEN_CAP_BOUND_LO + 23 : `TOKEN_CAP_BOUND_LO];

    // Layer base beat address = cap_base + BEAT_OFF_LAYERS + layer * 117504 (= (layer * 459) << 8)
    // Registered multiplier latched before S_CHECK0 (replaces 30x14 LUT ROM -> -60 LUTs across u_lin0+u_lin1!)
    reg [13:0] lyr_x459_r;
    always @(posedge clk) lyr_x459_r <= h_layer * 9'd459;
    wire [22:0] layer_x117504 = {1'b0, lyr_x459_r, 8'd0};

    // Pure Graph Port Table decoder (folds BEAT_OFF_LAYERS + L_OFF_* into 1 constant -> saves 2x23 ALUs!)
    // Phase 3: 2-phase mat_phase2_r balances WGATE+WUP 2:1 (u_lin0 512+512 || u_lin1 256+256)
    //          AND splits WK+WV 2:1 across boards (Rank0 KV 0,1 || Rank1 KV 2)!
    reg               mat_phase2_r;
    reg               p2_wait_r;
    wire              gu_bal_21      = tp_en && (TP_BAL_21 != 0) && (active_port == 3'd0) && h_sub;
    wire              kv_split_21    = tp_en && (ROLE == 1) && (active_port == 3'd0) && !h_sub;
    wire              has_phase2     = gu_bal_21 || kv_split_21;
    wire              is_q_xchg_port = tp_en && ((active_port == 3'd3) || (active_port == 3'd1));

    reg [22:0]        dec_mat_off;
    reg [REM_W-1:0]   dec_tot_beats;
    reg               dec_is_argmax;

    always @(*) begin
        dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WQ;
        dec_tot_beats = `BEATS_WQ;
        dec_is_argmax = 1'b0;
        if (ROLE == 0) begin
            case (active_port)
                3'd0: begin // LIN0_PORT_WQ (sub=0; TP 2:1 head-split!) OR WGATE+WUP (sub=1; TP 2:1 balanced!)
                    if (!h_sub) begin
                        if (tp_en) begin
                            dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WQ + (tp_rank ? 23'd7344 : 23'd0);
                            dec_tot_beats = tp_rank ? 19'd3672 : 19'd7344;
                        end else begin
                            dec_mat_off = `BEAT_OFF_LAYERS + `L_OFF_WQ; dec_tot_beats = `BEATS_WQ;
                        end
                    end else if (gu_bal_21) begin
                        dec_mat_off   = `BEAT_OFF_LAYERS + (mat_phase2_r ? `L_OFF_WUP : `L_OFF_WGATE) +
                                        (tp_rank ? 23'd14688 : 23'd0);
                        dec_tot_beats = 19'd9792;
                    end else if (tp_en) begin
                        dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WGATE + (tp_rank ? 23'd14688 : 23'd0);
                        dec_tot_beats = 19'd14688;
                    end else begin
                        dec_mat_off = `BEAT_OFF_LAYERS + `L_OFF_WGATE; dec_tot_beats = `BEATS_WGATE;
                    end
                end
                3'd1: begin // LIN0_PORT_WO: standalone 0..287 (5508b), TP 2:1 (192r=3672b) / 1:1 (144r=2754b)
                    dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WO + ((tp_en && tp_rank) ? 23'd5508 : 23'd0);
                    dec_tot_beats = tp_en ? ((TP_BAL_21 != 0) ? 19'd3672 : 19'd2754) : 19'd5508;
                end
                3'd3: begin // LIN0_PORT_WDOWN: standalone 0..287 (14688b), TP 2:1 (192r=9792b) / 1:1 (144r=7344b)
                    dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WDOWN + ((tp_en && tp_rank) ? 23'd14688 : 23'd0);
                    dec_tot_beats = tp_en ? ((TP_BAL_21 != 0) ? 19'd9792 : 19'd7344) : 19'd14688;
                end
                default: begin // LIN0_PORT_LM: standalone 0..V/2-1, TP Rank0 0..TP0-1 / Rank1 V/2..V/2+TP0-1
                    dec_mat_off   = `BEAT_OFF_WTE + ((tp_en && tp_rank) ? LM0_BEATS : 23'd0);
                    dec_tot_beats = tp_en ? LM_TP0_BEATS[REM_W-1:0] : LM0_BEATS[REM_W-1:0];
                    dec_is_argmax = 1'b1;
                end
            endcase
        end else if (ROLE == 1) begin
            case (active_port)
                3'd0: begin
                    if (!h_sub) begin // LIN1_PORT_WK: TP 2:1 head-split (2-phase WK then WV), standalone contiguous!
                        if (tp_en) begin
                            dec_mat_off   = `BEAT_OFF_LAYERS + (mat_phase2_r ? `L_OFF_WV : `L_OFF_WK) +
                                            (tp_rank ? 23'd2448 : 23'd0);
                            dec_tot_beats = tp_rank ? 19'd1224 : 19'd2448;
                        end else begin
                            dec_mat_off = `BEAT_OFF_LAYERS + `L_OFF_WK; dec_tot_beats = `BEATS_WK + `BEATS_WV;
                        end
                    end else if (gu_bal_21) begin // TP 2:1 balanced WGATE[512..767] then WUP[512..767]
                        dec_mat_off   = `BEAT_OFF_LAYERS + (mat_phase2_r ? `L_OFF_WUP : `L_OFF_WGATE) +
                                        (tp_rank ? 23'd24480 : 23'd9792);
                        dec_tot_beats = 19'd4896;
                    end else if (tp_en) begin // TP WUP: Rank0 0..767 / Rank1 768..1535
                        dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WUP + (tp_rank ? 23'd14688 : 23'd0);
                        dec_tot_beats = 19'd14688;
                    end else begin // Standalone WUP 0..1535
                        dec_mat_off = `BEAT_OFF_LAYERS + `L_OFF_WUP; dec_tot_beats = `BEATS_WUP;
                    end
                end
                3'd1: begin // LIN1_PORT_WO: TP 2:1 (96r=1836b @ +3672/+9180) or 1:1 (144r=2754b @ +2754/+8262)
                    dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WO +
                                    (tp_en ? ((TP_BAL_21 != 0) ? (tp_rank ? 23'd9180 : 23'd3672)
                                                               : (tp_rank ? 23'd8262 : 23'd2754))
                                           : 23'd5508);
                    dec_tot_beats = tp_en ? ((TP_BAL_21 != 0) ? 19'd1836 : 19'd2754) : 19'd5508;
                end
                3'd3: begin // LIN1_PORT_WDOWN: TP 2:1 (96r=4896b @ +9792/+24480) or 1:1 (144r=7344b @ +7344/+22032)
                    dec_mat_off   = `BEAT_OFF_LAYERS + `L_OFF_WDOWN +
                                    (tp_en ? ((TP_BAL_21 != 0) ? (tp_rank ? 23'd24480 : 23'd9792)
                                                               : (tp_rank ? 23'd22032 : 23'd7344))
                                           : 23'd14688);
                    dec_tot_beats = tp_en ? ((TP_BAL_21 != 0) ? 19'd4896 : 19'd7344) : 19'd14688;
                end
                default: begin // LIN1_PORT_LM
                    dec_mat_off   = `BEAT_OFF_WTE + (tp_en ? (tp_rank ? (LM0_BEATS + LM_TP0_BEATS) : LM_TP0_BEATS) : LM0_BEATS);
                    dec_tot_beats = tp_en ? LM_TP1_BEATS[REM_W-1:0] : LM1_BEATS[REM_W-1:0];
                    dec_is_argmax = 1'b1;
                end
            endcase
        end else begin // ROLE == 2 (WV)
            dec_mat_off = `BEAT_OFF_LAYERS + `L_OFF_WV; dec_tot_beats = `BEATS_WV;
        end
    end
    reg [22:0] dec_mat_off_r;
    always @(posedge clk) dec_mat_off_r <= dec_mat_off;

    // Streaming DDR3 burst state (declared before u_cap_mat for zero-mux registered S_CHECK2!)
    // Background double-buffered streaming: req_rem tracks beats left to request; rem_beats = req_rem + burst_rem!
    reg [22:0]        burst_addr;
    reg [REM_W-1:0]   req_rem;
    reg               req_rem_z_r;
    reg [7:0]         req_chunk_r;
    wire [REM_W-1:0]  req_rem_next = req_rem - {{(REM_W-8){1'b0}}, req_chunk_r};

    // Single shared 23-bit burst address adder across S_CHECK, S_CHECK0 & ddr_rd_grant (-92 ALUs across u_lin0+u_lin1!)
    wire [22:0] ba_a   = (state == S_CHECK)  ? h_cbase       : burst_addr;
    wire [22:0] ba_b   = (state == S_CHECK)  ? dec_mat_off_r :
                         (state == S_CHECK0) ? (dec_is_argmax ? 23'd0 : layer_x117504) :
                                               {15'd0, req_chunk_r};
    wire [22:0] ba_sum = ba_a + ba_b;

    // Unified hardware-minted capability check (arrival in S_WR_EVEN + weight matrix in S_CHECK2, ZERO mux!)
    wire        mat_cap_ok;
    wire [63:0] mat_cap_err;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .ADDR_W(24), .BASE_MONOTONIC(1)) u_cap_mat (
        .tok         ({128'd0, h_cap_tail}),
        .cap_sealed  (held_sealed),
        .req_rights  (`CAP_RIGHT_EXEC | `CAP_RIGHT_READ),
        .check_bounds(state == S_CHECK2),
        .req_base    ({9'd0, burst_addr}),
        .req_len     ({{(32-REM_W){1'b0}}, req_rem}),
        .cap_ok      (mat_cap_ok),
        .err_code    (mat_cap_err)
    );

    // Group-32 streaming quantization state
    reg [5:0]         q_grp;
    reg               q_started_r;
    reg [31:0]        qexp_sx_even_r;
    reg [31:0]        qexp_xq_even_r;
    reg [3:0]         q_tok_cnt;
    reg [3:0]         wr_seq_r;
    reg [4:0]         q_elem;
    reg [4:0]         q_wr_idx;
    reg [31:0]        q_amax;
    reg [31:0]        abs_val_r;
    reg               cmp_odd_r;
    reg [35:0]        q_inv_step;
    reg [23:0]        q_pack24;
    reg signed [31:0] y_even_r;
    reg signed [31:0] y_odd_r;

    assign qdiv_req_amax = (NO_LOCAL_QUANT == 0) ? q_amax : 32'd0;

    wire signed [31:0] in_e = in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0];
    wire signed [31:0] in_o = in_token[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];
    reg                wr_odd_r;
    reg                abs_neg_r;
    wire signed [31:0] abs_in  = wr_odd_r ? y_odd_r : y_even_r;
    wire [31:0]        abs_val = abs_neg_r ? (~abs_in + 32'd1) : abs_in;
    // Shared 33-bit comparator across quant q_amax_diff & LM_HEAD argmax (-32 ALUs on u_lin0!)
    // Include S_BURST so Stage-9 y_q16_r completions during burst refill NEVER see cmp_lm_mode==0!
    wire               cmp_lm_mode = (NO_LOCAL_QUANT != 0) || (state == S_BURST) || (state == S_MAC_RUN) || (state == S_MAC_DRAIN);
    wire [32:0]        cmp_lhs     = cmp_lm_mode ? {y_odd_r[31], y_odd_r}   : {1'b0, q_amax};
    wire [32:0]        cmp_rhs     = cmp_lm_mode ? {y_q16_r[31], y_q16_r}   : {1'b0, abs_val_r};
    wire [32:0]        q_amax_diff = cmp_lhs - cmp_rhs;

    // Exact 8-bit clamp identity for ($signed(s6_prod[57:27]) + 1) >>> 1 to [-127..+127] (reuses local MULT36X36!)
    // Since |grp_rdata * q_inv_step| <= 127 * 2^28 < 2^35, s6_prod[57:0] has 22 bits of sign headroom!
    reg signed [57:0]  s6_prod;
    wire signed [29:0] q_v30  = $signed(s6_prod[57:28]);
    wire               q_povf = !q_v30[29] && ((|q_v30[28:7]) || (&q_v30[6:0]));
    wire               q_novf =  q_v30[29] && (!(&q_v30[28:7]) || (!(|q_v30[6:0]) && !s6_prod[27]));
    wire signed [7:0]  q_cl   = q_povf ?  8'sd127 :
                                q_novf ? -8'sd127 : ($signed(q_v30[7:0]) + {7'd0, s6_prod[27]});

    assign grp_we      = (NO_LOCAL_QUANT == 0) && ((state == S_WR_EVEN) || (state == S_WR_ODD));
    assign grp_waddr   = {wr_seq_r, wr_odd_r};
    assign grp_wdata   = wr_odd_r ? y_odd_r : y_even_r;
    assign sx_we       = (NO_LOCAL_QUANT == 0) && (state == S_Q_DIVW) && qdiv_resp_valid;
    reg    read_grp_r;
    wire   read_grp    = (NO_LOCAL_QUANT == 0) ? read_grp_r : 1'b0;

    // Registered unified local+remote quantizer mirror (u_lin0 -> u_lin1 & u_link: 0-LUT FF->BSRAM, ZERO qimp muxes in u_lin1!)
    wire   xq_do_wr    = (NO_LOCAL_QUANT == 0) && (state == S_Q_WAIT) && (q_wr_idx[1:0] == 2'd3);

    // Collision-free remote WO/WDOWN group import (gated strictly to quant/check phase on NO_LOCAL_QUANT==0!)
    // States 0..7 are S_COLLECT..S_CHECK and state 14 is S_WR_CMP -> single LUT4!
    wire   in_q_or_chk = !state[3] || (state == S_WR_CMP);
    wire   qimp_ok_win = (NO_LOCAL_QUANT == 0) && is_q_xchg_port && (q_started_r || (state == S_CHECK)) && in_q_or_chk;
    wire   qimp_sx_en  = (NO_LOCAL_QUANT == 0) && qimp_fire &&  qimp_is_sx;
    wire   qimp_xq_en  = (NO_LOCAL_QUANT == 0) && qimp_fire && !qimp_is_sx;
    assign qimp_ready  = (NO_LOCAL_QUANT != 0) ? 1'b1 :
                         (qimp_ok_win && !grp_we && (state != S_Q_DIVW) && !xq_do_wr);

    wire        q_mir_sx   = sx_we    || qimp_sx_en;
    wire        q_mir_xq   = xq_do_wr || qimp_xq_en;
    wire [5:0]  q_mir_grp  = (qimp_sx_en || qimp_xq_en) ? qimp_grp  : q_grp;
    wire [2:0]  q_mir_widx = qimp_xq_en                 ? qimp_widx : q_wr_idx[4:2];
    wire [31:0] q_mir_data = (qimp_sx_en || qimp_xq_en) ? qimp_wdata :
                             sx_we                      ? qdiv_resp_sx : {q_cl, q_pack24};
    wire        q_mir_done = (NO_LOCAL_QUANT == 0) && (state == S_Q_WAIT) && (q_wr_idx == 5'd31) && (q_grp == q_end_grp);

    reg         qloc_sx_we_r, qloc_xq_we_r, qloc_done_out_r;
    reg [5:0]   qloc_grp_r;
    reg [2:0]   qloc_widx_r;
    reg [31:0]  qloc_data_r;
    reg         qexp_valid_r, qexp_is_sx_r;
    reg [7:0]   qexp_tag_r;

    assign qloc_sx_we  = (ROLE == 0) ? qloc_sx_we_r    : 1'b0;
    assign qloc_xq_we  = (ROLE == 0) ? qloc_xq_we_r    : 1'b0;
    assign qloc_grp    = (ROLE == 0) ? qloc_grp_r      : 6'd0;
    assign qloc_widx   = (ROLE == 0) ? qloc_widx_r     : 3'd0;
    assign qloc_data   = (ROLE == 0) ? qloc_data_r     : 32'd0;
    assign qloc_done   = (ROLE == 0) ? qloc_done_out_r : 1'b0;

    reg        qloc_done_r;
    reg [9:0]  nlq_cnt;
    wire [9:0] nlq_last = (active_port == 3'd3) ? (tp_en ? 10'd383 : 10'd767) :
                          (active_port == 3'd1 && tp_en) ? (tp_rank ? 10'd95 : 10'd191) :
                                                           10'd287;
    wire       qloc_ready_w = qloc_done_r || qloc_in_done;

    assign local_we    = (NO_LOCAL_QUANT != 0) ? qloc_in_sx_we : (grp_we || q_mir_sx);
    assign local_waddr = (NO_LOCAL_QUANT != 0) ? {2'b01, qloc_in_grp} :
                         q_mir_sx              ? {2'b01, q_mir_grp}   : {3'b000, grp_waddr};
    assign local_wdata = (NO_LOCAL_QUANT != 0) ? qloc_in_data :
                         q_mir_sx              ? q_mir_data   : grp_wdata;

    // Sever u_qdiv_service/resp_valid_0 (sx_we) from xq_0..3 write data (-4.0 ns Setup!)
    assign xq_wdata    = (NO_LOCAL_QUANT != 0) ? qloc_in_data : (qimp_xq_en ? qimp_wdata : {q_cl, q_pack24});
    assign xq_waddr    = (NO_LOCAL_QUANT != 0) ? ((MAC_LANES == 16) ? {2'b00, qloc_in_grp, qloc_in_widx[2]} :
                                                  (MAC_LANES ==  8) ? {1'b0,  qloc_in_grp, qloc_in_widx[2:1]} :
                                                                      {       qloc_in_grp, qloc_in_widx[2:0]}) :
                         (MAC_LANES == 16)     ? {2'b00, q_mir_grp, q_mir_widx[2]} :
                         (MAC_LANES ==  8)     ? {1'b0,  q_mir_grp, q_mir_widx[2:1]} :
                                                 {       q_mir_grp, q_mir_widx[2:0]};
    assign xq_we_oh    = (NO_LOCAL_QUANT != 0) ? (!qloc_in_xq_we ? 4'b0000 :
                                                  (MAC_LANES == 16) ? (4'd1 << qloc_in_widx[1:0]) :
                                                  (MAC_LANES ==  8) ? (4'd1 << qloc_in_widx[0])   : 4'b0001) :
                         !q_mir_xq             ? 4'b0000 :
                         (MAC_LANES == 16)     ? (4'd1 << q_mir_widx[1:0]) :
                         (MAC_LANES ==  8)     ? (4'd1 << q_mir_widx[0])   : 4'b0001;

    // =========================================================================
    // 7-Stage Pipelined Streaming NF4_LUT7_G32 MAC + Local Scale/Shift Engine
    //   Supports Canonical B=1 (1x) AND Weight-Amortized B=2 (2x) in-place!
    // =========================================================================
    reg [7:0]         burst_rem;   // up to 136 beats (8 superblocks x 17 beats -> fits 256-beat bridge bank!)
    reg               burst_rem_nz_r; // registered (burst_rem != 0) for fast ddr_rd_ready -> rd_fifo timing!
    reg [4:0]         sc_rem;      // 0 = next beat is scale beat; 1..16 = weight beats left in superblock
    reg               sc_rem_z_r;  // registered (sc_rem == 0) for fast ddr_rd_ready -> rd_fifo timing!
    (* syn_preserve = 1 *) reg st_mac_run_r; // dedicated 1-FF (state == S_MAC_RUN) for fast ddr_rd_ready!
    reg [1:0]         sc_wr_cnt;   // BSRAM scale-beat writer (2 cyc @ 64b on 16-MAC, 4 cyc @ 32b on 8-MAC)
    reg               local_err_flush_r; // local 1-FF error flush breaks cross-chip err_flush_valid fanout!
    reg [3:0]         sc_idx;
    reg [127:0]       cur_wbeat;
    reg [7:0]         cur_sc_b;

    localparam integer SC_USE_BSRAM = (ROLE == 1) ? 1 : 0; // 0=128b reg (u_lin0, 1 cyc), 1=4x32b BSRAM (u_lin1, -180 CLS!)
    localparam [1:0]   SC_WR_LAST   = (SC_USE_BSRAM == 2) ? 2'd1 : (SC_USE_BSRAM == 1) ? 2'd3 : 2'd0;

    reg [2:0]         m_row_sat; // Saturates at 4 (replaces 16b/15b m_row -> -27 FFs, -90 Logic!)
    reg               m_row_odd;
    reg [GRP_W-1:0]   m_grp;
    reg [STP_W-1:0]   m_step;
    reg               m_need_beat;
    reg               err_abort_r;

    wire [5:0]        m_grp_last_6  = (active_port == 3'd3) ? 6'd47 : 6'd17;
    wire              m_grp_is_last = (m_grp == m_grp_last_6[GRP_W-1:0]);
    wire [GRP_W-1:0]  next_m_grp    = m_grp_is_last ? {GRP_W{1'b0}} : (m_grp + {{(GRP_W-1){1'b0}}, 1'b1});
    wire [2:0]        next_m_sat    = (m_grp_is_last && !m_row_sat[2]) ? (m_row_sat + 3'd1) : m_row_sat;
    wire              next_m_odd    = m_grp_is_last ? !m_row_odd : m_row_odd;
    wire              mac_fire      = (state == S_MAC_RUN) && !m_need_beat && !err_abort_r;
    wire              at_beat_last  = (m_step == (BEAT_STEPS - 1));
    wire              at_last_step  = mac_fire && at_beat_last;

    // Conservative 1-LUT backpressure guard (active_port-free!)
    wire       out_bp      = out_valid_r && !m_row_odd && (m_grp[5] || m_grp[4]);

    wire pop_abort   = (state == S_MAC_RUN) && err_abort_r && burst_rem_nz_r && ddr_rd_valid;
    wire sc_wr_en    = (state == S_MAC_RUN) && !err_abort_r && sc_rem_z_r && ddr_rd_valid &&
                       (m_need_beat || (at_last_step && burst_rem_nz_r));
    wire pop_sc_any  = sc_wr_en && ((SC_USE_BSRAM == 0) || (sc_wr_cnt == SC_WR_LAST));
    wire pop_wt_wait = (state == S_MAC_RUN) && !err_abort_r && m_need_beat && !sc_rem_z_r && !out_bp && ddr_rd_valid;
    wire pop_wt_ovl  = at_last_step && burst_rem_nz_r && !sc_rem_z_r && !out_bp && ddr_rd_valid;
    wire pop_wt_any  = pop_wt_wait || pop_wt_ovl;
    wire pop_any     = pop_sc_any  || pop_wt_any || pop_abort;

    // Hybrid BSRAM superblock scale buffer:
    //   SC_USE_BSRAM=0 on 16-MAC u_lin0: 128b reg with split 4x32b CE (saves 2 BSRAMs & ~80 LUTs vs 2x64b BSRAM!)
    //   SC_USE_BSRAM=1 on  8-MAC u_lin1: 4x32b BSRAM (4-cyc write, -128 FFs, -96 LUTs!)
    wire [7:0] sc_byte_sel;
    generate
        if (SC_USE_BSRAM == 0) begin : g_sc_reg
            reg [127:0] sc_buf;
            always @(posedge clk) begin
                if (pop_sc_any) sc_buf <= ddr_rd_data;
            end
            assign sc_byte_sel = sc_buf[sc_idx*8 +: 8];
        end else if (SC_USE_BSRAM == 2) begin : g_sc_64
            (* syn_ramstyle = "block_ram" *) reg [63:0] sc_mem [0:1];
            reg  [63:0] sc_w64_r;
            wire        sc_raddr1 = sc_rem_z_r ? 1'b0 : sc_idx[3];
            wire [63:0] sc_wd64   = sc_wr_cnt[0] ? ddr_rd_data[127:64] : ddr_rd_data[63:0];
            always @(posedge clk) begin
                if (sc_wr_en)
                    sc_mem[sc_wr_cnt[0]] <= sc_wd64;
                sc_w64_r <= sc_mem[sc_raddr1];
            end
            assign sc_byte_sel = sc_w64_r[sc_idx[2:0]*8 +: 8];
        end else begin : g_sc_32
            (* syn_ramstyle = "block_ram" *) reg [31:0] sc_mem [0:3];
            reg  [31:0] sc_w32_r;
            wire [1:0]  sc_raddr2 = sc_rem_z_r ? 2'd0 : sc_idx[3:2];
            wire [31:0] sc_wd32   = (sc_wr_cnt == 2'd0) ? ddr_rd_data[ 31: 0] :
                                    (sc_wr_cnt == 2'd1) ? ddr_rd_data[ 63:32] :
                                    (sc_wr_cnt == 2'd2) ? ddr_rd_data[ 95:64] :
                                                          ddr_rd_data[127:96];
            always @(posedge clk) begin
                if (sc_wr_en)
                    sc_mem[sc_wr_cnt] <= sc_wd32;
                sc_w32_r <= sc_mem[sc_raddr2];
            end
            assign sc_byte_sel = sc_w32_r[sc_idx[1:0]*8 +: 8];
        end
    endgenerate

    // Background double-buffered 85-beat (5x17 superblocks) DDR3 streaming:
    // Requests next 85b chunk while burst_rem < 64 (!burst_rem[7] && !burst_rem[6]):
    //   - Max buffered+inflight = 63 + 85 = 148 < 161 (bridge cur_qdiff3 threshold) -> ZERO rd_room_ok stalls!
    //   - Lookahead buffer = 63 beats = 126 cyc on u_lin0 > (85 + 16 tCAS = 101 cyc) -> ZERO empty-FIFO bubbles!
    wire req_gt_17   = (|req_rem[REM_W-1:5]) || (req_rem[4] && (|req_rem[3:1]));
    wire req_gt_85   = (|req_rem[REM_W-1:7]) || (req_rem[6] && (req_rem[5] ||
                        (req_rem[4] && (req_rem[3] || (req_rem[2] && req_rem[1])))));
    // Gate 17-beat bursts strictly to Bank-0 WQ rows 0..3 (ROLE==0, for pe_smol_rope cos/sin DDR3 load on row 1);
    // immediately use 85-beat double-buffered streaming for ALL Bank-1 (ROLE==1) & WV, WO, WGATE, WUP, WDOWN, LM_HEAD!
    wire use_long_init = (ROLE != 0) || (active_port != 3'd0) || h_sub || mat_phase2_r;
    wire use_long_b    = m_row_sat[2] || use_long_init;
    wire [7:0] init_burst_cnt = use_long_init ? (req_gt_85 ? 8'd85 : req_rem[7:0])
                                              : (req_gt_17 ? 8'd17 : req_rem[7:0]);
    wire [7:0] next_burst_cnt = use_long_b    ? (req_gt_85 ? 8'd85 : req_rem[7:0])
                                              : (req_gt_17 ? 8'd17 : req_rem[7:0]);
    wire bg_req_fire = (state == S_MAC_RUN) && !err_abort_r && !do_lin_flush && !ddr_rd_start &&
                       !req_rem_z_r && (use_long_b ? (!burst_rem[7] && !burst_rem[6]) : (burst_rem == 8'd0));
    wire [7:0] burst_rem_nxt = burst_rem + (ddr_rd_grant ? req_chunk_r : 8'd0) - {7'd0, pop_any};

    // 1-FF Bank-0 stall hint (fires at m_grp>=8 while out_valid_r=1, 8 groups BEFORE out_bp at m_grp>=16!)
    // Guarantees u_lin0 drains rd_ram_q and leaves it 100% free for Bank 1 (u_lin1) on any downstream backpressure!
    reg b0_stall_r;
    assign ddr_rd_b0_stall = (ROLE == 0) ? b0_stall_r : 1'b0;

    assign ddr_rd_beat_addr = burst_addr;
    assign ddr_rd_beat_cnt  = {4'd0, req_chunk_r};
    assign ddr_rd_ready     = (st_mac_run_r && err_abort_r && burst_rem_nz_r) ||
                              (st_mac_run_r && !err_abort_r &&
                               ((sc_rem_z_r && ((SC_USE_BSRAM == 0) || (sc_wr_cnt == SC_WR_LAST))) || (!sc_rem_z_r && !out_bp)) &&
                               (m_need_beat || (at_beat_last && burst_rem_nz_r)));
    // Registered 1-FF Bank-1 prefetch hint (severs u_lin1 -> u_ddr_bridge/pref_b1 -> rd_fifo/ADB by -5 ns!)
    // Asserted 1 cycle ahead on m_step==1 so pref_b1 fires on m_step==2 and rd_ram_q is ready on m_step==3 (0 bubbles!)
    wire at_pre_last = (m_step == (BEAT_STEPS - 2));
    wire at_step_m3  = (BEAT_STEPS >= 4) ? (m_step == (BEAT_STEPS - 3)) : 1'b0;
    wire b1_stall_w  = out_valid_r && !m_row_odd && (m_grp[5] || m_grp[4] || m_grp[3]);
    wire b1_pref_nxt =
        do_lin_flush ? 1'b0 :
        (state == S_BURST) ? ddr_rd_grant :
        (state != S_MAC_RUN) ? 1'b0 :
        err_abort_r ? burst_rem_nz_r :
        b1_stall_w ? 1'b0 :
        m_need_beat ? !pop_wt_wait :
        at_beat_last ? (!pop_wt_ovl && (!req_rem_z_r || burst_rem_nz_r)) :
        at_step_m3 ? 1'b1 :
        (at_pre_last && sc_rem_z_r);
    (* syn_preserve = 1 *) reg b1_pref_ok_r;
    assign ddr_rd_will_pop = (ROLE == 1) ? b1_pref_ok_r : 1'b0;

    // xq BSRAM read address aligned 1 cycle ahead of every MAC slice (zero-bubble next beat!)
    wire [5:0]        xq_rd_grp  = at_last_step ? {{(6-GRP_W){1'b0}}, next_m_grp} : {{(6-GRP_W){1'b0}}, m_grp};
    wire [STP_W-1:0]  xq_rd_step = (mac_fire && !at_beat_last) ? (m_step + {{(STP_W-1){1'b0}}, 1'b1}) : {STP_W{1'b0}};
    assign xq_raddr = (MAC_LANES == 16) ? {2'b00, xq_rd_grp, xq_rd_step[0]} :
                      (MAC_LANES ==  8) ? {1'b0, xq_rd_grp, xq_rd_step[STP_W-1:0]} :
                                          {xq_rd_grp, xq_rd_step[STP_W-1:0]};

    // Stage 1 -> Stage 2: static cur_wbeat mux for MAC_LANES==16 (4x low-fanout m_step0_rep!) & MAC_LANES==8 (32b 4:1)
    (* syn_preserve = 1 *) reg [3:0] m_step0_rep;
    wire [31:0] w_slice_8 = (m_step == 2'd0) ? cur_wbeat[ 31: 0] :
                            (m_step == 2'd1) ? cur_wbeat[ 63:32] :
                            (m_step == 2'd2) ? cur_wbeat[ 95:64] :
                                               cur_wbeat[127:96];
    wire [63:0] w_slice_16 = {
        m_step0_rep[3] ? cur_wbeat[127:112] : cur_wbeat[63:48],
        m_step0_rep[2] ? cur_wbeat[111: 96] : cur_wbeat[47:32],
        m_step0_rep[1] ? cur_wbeat[ 95: 80] : cur_wbeat[31:16],
        m_step0_rep[0] ? cur_wbeat[ 79: 64] : cur_wbeat[15: 0]
    };
    wire [63:0] cur_w_slice = (MAC_LANES == 16) ? w_slice_16 :
                              (MAC_LANES ==  8) ? {32'd0, w_slice_8} :
                                                  cur_wbeat[63:0];
    wire signed [13:0] pk [0:15];
    genvar lg;
    generate
        for (lg = 0; lg < 16; lg = lg + 1) begin : g_mac
            if (lg < MAC_LANES) begin : g_en
                wire signed [7:0] x_l =
                    (lg < 4)  ? xq_r0[(lg    )*8 +: 8] :
                    (lg < 8)  ? xq_r1[(lg - 4)*8 +: 8] :
                    (lg < 12) ? xq_r2[(lg - 8)*8 +: 8] :
                                xq_r3[(lg -12)*8 +: 8];
                wire signed [6:0] w_l = nf4_dec(cur_w_slice[lg*4 +: 4]);
                reg signed [13:0] p_r;
                always @(posedge clk) begin
                    p_r <= x_l * w_l;
                end
                (* syn_keep = 1 *) wire signed [13:0] prod_k = p_r;
                assign pk[lg] = prod_k;
            end else begin : g_off
                assign pk[lg] = 14'sd0;
            end
        end
    endgenerate

    // Stage 2 -> Stage 3: DSP-block-local 4-way sums (exact 15b->16b, CE=s2_valid blocks retiming without syn_preserve!)
    wire signed [14:0] s2_p01 = {pk[0][13],  pk[0]}  + {pk[1][13],  pk[1]};
    wire signed [14:0] s2_p23 = {pk[2][13],  pk[2]}  + {pk[3][13],  pk[3]};
    wire signed [14:0] s2_p45 = {pk[4][13],  pk[4]}  + {pk[5][13],  pk[5]};
    wire signed [14:0] s2_p67 = {pk[6][13],  pk[6]}  + {pk[7][13],  pk[7]};
    wire signed [14:0] s2_p89 = {pk[8][13],  pk[8]}  + {pk[9][13],  pk[9]};
    wire signed [14:0] s2_pab = {pk[10][13], pk[10]} + {pk[11][13], pk[11]};
    wire signed [14:0] s2_pcd = {pk[12][13], pk[12]} + {pk[13][13], pk[13]};
    wire signed [14:0] s2_pef = {pk[14][13], pk[14]} + {pk[15][13], pk[15]};
    reg signed [15:0] g0, g1, g2, g3;
    reg        s2_valid, s2_first_stp, s2_last_stp, s2_first_grp, s2_last_grp;
    reg [5:0]  s2_grp;
    reg [3:0]  s2_e, s2_m;

    // Stage 3 -> Stage 4: slice accumulation into 19-bit signed dot32_acc
    reg        s3_valid, s3_first_stp, s3_last_stp, s3_first_grp, s3_last_grp;
    reg [5:0]  s3_grp;
    reg [3:0]  s3_e, s3_m;

    wire signed [16:0] g01_s = {g0[15], g0} + ((MAC_LANES >= 8) ? {g1[15], g1} : 17'sd0);
    wire signed [16:0] g23_s = {g2[15], g2} + {g3[15], g3};
    wire signed [17:0] slice_sum =
        {g01_s[16], g01_s} + ((MAC_LANES == 16) ? {g23_s[16], g23_s} : 18'sd0);

    reg signed [18:0] dot32_acc;

    // Stage 4 -> Stage 5: 1x MULT18X18 (dot32_acc * (16 + m)) aligned with local_mem sx_rdata read!
    reg        s4_valid, s4_first_grp, s4_last_grp;
    reg [5:0]  s4_grp;
    reg [3:0]  s4_e, s4_m;

    assign local_raddr = read_grp ? {3'b000, q_elem} : {2'b01, s4_grp};

    wire [4:0]         s4_M_u  = {1'b1, s4_m};

    // Stage 4 -> Stage 5: Registered MULT18X18 OUT_REG (dm_hi_r) + 5b LSB term (splits DSP + 25b adder -> +5ns!)
    reg        s5_valid, s5_first_grp, s5_last_grp;
    reg [3:0]  s5_e;
    reg signed [23:0] dm_hi_r;
    (* syn_keep = 1 *) wire signed [23:0] dm_hi_k = dm_hi_r;
    reg [4:0]         s5_lsb_add;
    wire signed [24:0] s5_dot_m = {dm_hi_k, 1'b0} + $signed({20'd0, s5_lsb_add});

    // Stage 5 -> Stage 5b -> Stage 6: Registered IN_REG + OUT_REG 1x MULT36X36 (pipeline 4b exponent -> -48 FFs!)
    reg        s5b_valid, s5b_first_grp, s5b_last_grp;
    reg [3:0]  s5b_e;
    reg signed [35:0] m36_a_r;
    reg signed [32:0] m36_b_r;

    // Stage 6 -> Stage 7: 3x MULT18X18 registered zero-carry DSP barrel shift (packs inside DSP OUT_REG -> 0 fabric FFs!)
    reg        s6_valid, s6_first_grp, s6_last_grp;
    reg [3:0]  s6_e;
    wire [15:0] s6_pow2 = 16'h8000 >> s6_e;
    wire signed [35:0] m36_a = read_grp ? {1'b0, q_inv_step[34:0]} : {{11{s5_dot_m[24]}}, s5_dot_m};
    wire signed [32:0] m36_b = read_grp ? {grp_rdata[31], grp_rdata} : {1'b0, sx_rdata};

    wire signed [47:0] s6_sh10 = s6_prod[57:10];

    // Stage 7 -> Stage 8: 1-LUT zero-carry OR merge + 24+24 split fabric row_acc (ZERO ALU54D!)
    reg        s7_valid, s7_first_grp, s7_last_grp;
    reg signed [35:0] s7_p0, s7_p1, s7_p2;
    wire signed [47:0] s7_term = $signed({
        s7_p2[30:15],
        s7_p1[30:15] | {s7_p2[14:0], 1'b0},
        s7_p0[30:15] | {s7_p1[14:0], 1'b0}
    });
    reg signed [47:0] row_acc;

    wire signed [47:0] row_acc_lhs = s7_first_grp ? 48'sd8 : row_acc;
    wire [24:0] ra_lo   = {1'b0, row_acc_lhs[23:0]} + {1'b0, s7_term[23:0]};
    wire [24:0] ra_hi_c = {row_acc_lhs[47:24], ra_lo[24]} + {s7_term[47:24], ra_lo[24]};
    wire [23:0] ra_hi   = ra_hi_c[24:1];
    wire signed [47:0] row_acc_nxt = $signed({ra_hi, ra_lo[23:0]});

    // Stage 8 -> Stage 9: Clamp row_acc >>> 4 -> y_q16_r (breaks 17-level row_acc->clamp->argmax->CE path!)
    reg        s8_valid, s9_valid;
    reg [ROW_W-1:0] out_row;
    reg signed [31:0] y_q16_r;

    // Exact zero-ALU clamp of row_acc >>> 4 to +/- 2^30
    wire signed [43:0] y_sh    = row_acc[47:4];
    wire               y_povf  = !y_sh[43] && ((|y_sh[42:31]) || (y_sh[30] && (|y_sh[29:0])));
    wire               y_novf  =  y_sh[43] && !(&y_sh[42:30]);
    wire signed [31:0] y_q16   = y_povf ?  32'sd1073741824 :
                                 y_novf ? -32'sd1073741824 : y_sh[31:0];

    wire pipe_busy = s2_valid || s3_valid || s4_valid || s5_valid || s5b_valid || s6_valid || s7_valid || s8_valid || s9_valid;

    wire [5:0]  active_in_grps_m1 = (active_port == 3'd3) ? 6'd47 : 6'd17;
    wire [5:0]  q_end_grp         = (active_port == 3'd3) ? (tp_en ? (tp_rank ? 6'd47 : 6'd23) : 6'd47) :
                                    (active_port == 3'd1) ? (tp_en ? (tp_rank ? 6'd17 : 6'd11) : 6'd17) : 6'd17;
    wire [4:0]  q_rel_grp         = !tp_rank ? q_grp[4:0] :
                                    (active_port == 3'd3) ? (q_grp - 6'd24) : (q_grp - 6'd12);
    wire [ROW_W-1:0]   out_row_nxt  = out_row + {{(ROW_W-1){1'b0}}, 1'b1};
    wire               lm_is_better = (out_row == {ROW_W{1'b0}}) || q_amax_diff[32];

    // Unified 4-bit LM shard offset adder (2:1 TP_ONLY: 0/16384/24576/40960 -> +0/+4/+6/+10 << 12;
    // 1:1 TP: 0/12288/24576/36864 -> +0/+3/+6/+9 << 12!)
    wire [3:0] lm_off_hi = !tp_en ? ((ROLE == 1) ? 4'd6 : 4'd0) :
                           (TP_BAL_21 != 0) ? (tp_rank ? ((ROLE == 0) ? 4'd6 : 4'd10) : ((ROLE == 0) ? 4'd0 : 4'd4)) :
                                              (tp_rank ? ((ROLE == 0) ? 4'd6 : 4'd9)  : ((ROLE == 0) ? 4'd0 : 4'd3));
    wire [14:0] out_row15 = {{(15-ROW_W){1'b0}}, out_row};
    wire [15:0] lm_tok_id_w = (VOCAB_SIZE == 49152) ?
        {({1'b0, out_row15[14:12]} + lm_off_hi), out_row15[11:0]} :
        ((!tp_en ? ((ROLE == 1) ? LM0_ROWS : 0) :
          tp_rank ? ((ROLE == 0) ? LM0_ROWS : (LM0_ROWS + LM_TP0_ROWS)) :
                    ((ROLE == 0) ? 0 : LM_TP0_ROWS)) + {{(16-ROW_W){1'b0}}, out_row});

    // Registered ROLE==0 TP WO & SwiGLU quantized group export tap (severs MULT36X36->q_cl->u_link/tx_fifo path!)
    wire qexp_en_w = (ROLE == 0) && is_q_xchg_port;
    wire qexp_sx_w = qexp_en_w && sx_we    && q_grp[0];
    wire qexp_xq_w = qexp_en_w && xq_do_wr && q_wr_idx[2];
    assign qexp_valid   = (ROLE == 0) ? qexp_valid_r : 1'b0;
    assign qexp_tag     = (ROLE == 0) ? qexp_tag_r   : 8'd0;
    assign qexp_data_lo = (ROLE == 0) ? (qexp_is_sx_r ? qexp_sx_even_r : qexp_xq_even_r) : 32'd0;

    // Output chunk routing decoder (supports 1-board standalone, 2-board 2:1 balanced WGATE+WUP & 2:1 head-split QKV!)
    reg        chunk_is_v_w;
    reg [9:0]  chunk_seq_w;
    always @(*) begin
        if (ROLE == 1 && active_port == 3'd0 && !h_sub) begin
            if (tp_en) begin
                chunk_is_v_w = mat_phase2_r;
                chunk_seq_w  = out_row[10:1];
            end else if (out_row[8] || (out_row[7] && out_row[6])) begin
                chunk_is_v_w = 1'b1;
                chunk_seq_w  = out_row[10:1] - 10'd96;
            end else begin
                chunk_is_v_w = 1'b0;
                chunk_seq_w  = out_row[10:1];
            end
        end else if (gu_bal_21 && ROLE == 1) begin
            chunk_is_v_w = 1'b0;
            chunk_seq_w  = {1'b0, out_row[9:1]} + 10'd256;
        end else if (active_port == 3'd1 || active_port == 3'd3) begin
            chunk_is_v_w = 1'b0;
            if (tp_en) begin
                if (TP_BAL_21 != 0) begin
                    // 2:1 balanced TP: u_lin0 = 96 chunks (192 rows), u_lin1 = 48 chunks (96 rows)
                    chunk_seq_w = {2'd0, out_row[8:1]} +
                                  (tp_rank ? ((ROLE == 0) ? 10'd144 : 10'd240)
                                           : ((ROLE == 0) ? 10'd0   : 10'd96));
                end else begin
                    chunk_seq_w = {2'd0, out_row[8:1]} +
                                  (tp_rank ? ((ROLE == 0) ? 10'd144 : 10'd216)
                                           : ((ROLE == 0) ? 10'd0   : 10'd72));
                end
            end else begin
                chunk_seq_w = {2'd0, out_row[8:1]} + ((ROLE == 1) ? 10'd144 : 10'd0);
            end
        end else begin
            chunk_is_v_w = 1'b0;
            chunk_seq_w  = out_row[10:1];
        end
    end

    // 3-bit output destination selector encoded at emit time (1-LUT decode from FFs -> breaks Path 1 u_lin->u_router->u_attn!)
    wire [2:0] dec_dst_sel =
        (ROLE == 2)      ? 3'd1 :
        (active_port == 3'd0) ? (h_sub ? (gu_bal_21 ? (mat_phase2_r ? 3'd5 : 3'd2) : ((ROLE == 0) ? 3'd2 : 3'd5))
                                       : (chunk_is_v_w ? 3'd1 : 3'd0)) :
        (active_port == 3'd1 || active_port == 3'd3) ? 3'd3 : 3'd4;

    reg [15:0] out_dest_w;
    reg [7:0]  out_port_w;
    always @(*) begin
        case (out_dst_sel_r)
            3'd0:    begin out_dest_w = `PE_ID_ROPE;    out_port_w = (ROLE == 0) ? 8'd0 : 8'd1; end
            3'd1:    begin out_dest_w = `PE_ID_ATTN_KV; out_port_w = 8'd2;                      end
            3'd2:    begin out_dest_w = `PE_ID_SWIGLU;  out_port_w = 8'd0;                      end
            3'd5:    begin out_dest_w = `PE_ID_SWIGLU;  out_port_w = 8'd1;                      end
            3'd3:    begin out_dest_w = `PE_ID_VEC_ADD; out_port_w = 8'd1;                      end
            3'd4:    begin out_dest_w = `PE_ID_VEC_ADD; out_port_w = (ROLE == 0) ? 8'd2 : 8'd3; end
            default: begin out_dest_w = `PE_SINK;       out_port_w = 8'd0;                      end
        endcase
    end
    wire out_is_err_w = (out_dst_sel_r == 3'd7);

    assign in_ready         = in_ready_r;
    assign out_token        = {
        out_dest_w,                                             // [255:240]
        out_port_w,                                             // [239:232]
        out_is_err_w ? `TTYPE_ERROR : `TTYPE_UINT64,            // [231:224]
        h_req_id,                                               // [223:216]
        h_flags,                                                // [215:208]
        out_is_err_w ? 16'd0        : {6'd0, out_seq_r},        // [207:192]
        {y_odd_r, y_even_r},                                    // [191:128] (err_code loaded in S_ERR!)
        h_cap_tail                                               // [127:0] (DFFRE-cleared to 0 in S_ERR!)
    };
    assign out_valid        = out_valid_r;
    assign out_cap_sealed   = out_sealed_r;
    assign ddr_rd_cap_base  = h_cbase;
    assign ddr_rd_cap_bound = h_cbound;
    assign dbg_busy         = (state != S_COLLECT) || q_started_r;
    assign dbg_mac_active   = (state >= S_BURST) && (state <= S_EMIT);
    assign dbg_sub_phase    = h_flags[`SFLAG_SUB_BIT];
    assign dbg_ddr_stall    = (state == S_BURST) || ((state == S_MAC_RUN) && m_need_beat && !ddr_rd_valid);
    assign dbg_lm_active    = dbg_mac_active && dec_is_argmax;
    assign dbg_cap_err      = cap_err_sticky;

    wire do_lin_flush = local_err_flush_r && ((state != S_COLLECT) || q_started_r);

    // Dedicated no-reset 128-bit metadata, DDR3 shift/rotate buffers & pure datapath pipeline!
    always @(posedge clk) begin
        wr_odd_r  <= (state == S_WR_EVEN);
        abs_neg_r <= (state == S_WR_EVEN) ? y_odd_r[31] : in_e[31];
        abs_val_r <= abs_val;
        if (state == S_COLLECT && in_valid)
            h_cap_tail <= in_token[127:0];

        if (pop_sc_any) begin
            sc_idx <= 4'd0;
        end else if (pop_wt_any) begin
            sc_idx <= sc_idx + 4'd1;
        end

        if (pop_wt_any) begin
            cur_wbeat <= ddr_rd_data;
        end else if (MAC_LANES == 4 && mac_fire && !at_beat_last) begin
            // Circular rotate only for MAC_LANES == 4; 16 & 8 keep cur_wbeat static (-256 LUT3s!)
            cur_wbeat <= {cur_wbeat[15:0], cur_wbeat[127:16]};
        end

        // Stage 1 -> Stage 2 metadata
        s2_first_stp <= (m_step == {STP_W{1'b0}});
        s2_last_stp  <= at_beat_last;
        s2_first_grp <= (m_grp == {GRP_W{1'b0}});
        s2_last_grp  <= m_grp_is_last;
        s2_grp       <= {{(6-GRP_W){1'b0}}, m_grp};
        s2_e         <= cur_sc_b[7:4];
        s2_m         <= cur_sc_b[3:0];

        // Stage 2 -> Stage 3: DSP-block-local 4-way sums (CE=s2_valid blocks retiming without syn_preserve!)
        if (s2_valid) begin
            g0 <= {s2_p01[14], s2_p01} + {s2_p23[14], s2_p23};
            if (MAC_LANES >= 8)
                g1 <= {s2_p45[14], s2_p45} + {s2_p67[14], s2_p67};
            if (MAC_LANES == 16) begin
                g2 <= {s2_p89[14], s2_p89} + {s2_pab[14], s2_pab};
                g3 <= {s2_pcd[14], s2_pcd} + {s2_pef[14], s2_pef};
            end
        end
        s3_first_stp <= s2_first_stp;
        s3_last_stp  <= s2_last_stp;
        s3_first_grp <= s2_first_grp;
        s3_last_grp  <= s2_last_grp;
        s3_grp       <= s2_grp;
        s3_e         <= s2_e;
        s3_m         <= s2_m;

        // Stage 3 -> Stage 4: accumulate slice into dot32_acc
        if (s3_valid) begin
            dot32_acc <= s3_first_stp ? {{1{slice_sum[17]}}, slice_sum}
                                      : (dot32_acc + {{1{slice_sum[17]}}, slice_sum});
        end
        s4_first_grp <= s3_first_grp;
        s4_last_grp  <= s3_last_grp;
        s4_grp       <= s3_grp;
        s4_e         <= s3_e;
        s4_m         <= s3_m;

        // Stage 4 -> Stage 5: dot32[18:1] * (16 + m) registered in MULT18X18 OUT_REG, aligned with sx_rdata!
        dm_hi_r      <= $signed(dot32_acc[18:1]) * $signed({1'b0, s4_M_u});
        s5_lsb_add   <= dot32_acc[0] ? s4_M_u : 5'd0;
        s5_first_grp <= s4_first_grp;
        s5_last_grp  <= s4_last_grp;
        s5_e         <= s4_e;

        // Stage 5 -> Stage 5b: Register MULT36X36 inputs (packs inside DSP IN_REG -> +3.5ns setup gain!)
        m36_a_r       <= m36_a;
        m36_b_r       <= m36_b;
        s5b_first_grp <= s5_first_grp;
        s5b_last_grp  <= s5_last_grp;
        s5b_e         <= s5_e;

        // Stage 5b -> Stage 6: standalone registered 1x MULT36X36 (0 MULTALU36X18! Reused for 1-elem/cyc quant!)
        s6_prod      <= m36_a_r * m36_b_r;
        s6_first_grp <= s5b_first_grp;
        s6_last_grp  <= s5b_last_grp;
        s6_e         <= s5b_e;

        // Stage 6 -> Stage 7: 3x MULT18X18 registered zero-carry DSP barrel shift (packs inside DSP OUT_REG!)
        s7_p0        <= $signed({2'b00, s6_sh10[15:0]})             * $signed({2'b00, s6_pow2});
        s7_p1        <= $signed({2'b00, s6_sh10[31:16]})            * $signed({2'b00, s6_pow2});
        s7_p2        <= $signed({{2{s6_sh10[47]}}, s6_sh10[47:32]}) * $signed({2'b00, s6_pow2});
        s7_first_grp <= s6_first_grp;
        s7_last_grp  <= s6_last_grp;

        // Stage 7 -> Stage 8: 1-LUT OR merge + 24+24 split fabric row_acc (0 ALU54D!)
        if (s7_valid)
            row_acc <= row_acc_nxt;

        // Pure no-reset datapath registers (BSRAM sc_mem byte read -> -256 FFs, -190 LUTs!)
        if (pop_wt_any)
            cur_sc_b <= sc_byte_sel;
        if (NO_LOCAL_QUANT == 0) begin
            if (state == S_Q_DIVW && qdiv_resp_valid)
                q_inv_step <= qdiv_resp_inv_step;
            if (state == S_Q_WAIT) begin
                case (q_wr_idx[1:0])
                    2'd0: q_pack24[ 7: 0] <= q_cl;
                    2'd1: q_pack24[15: 8] <= q_cl;
                    2'd2: q_pack24[23:16] <= q_cl;
                    default: ;
                endcase
            end
        end

        // Stage 8 -> Stage 9: registered clamped row output (cuts ~7.5 ns off LM argmax CE path!)
        if (s8_valid)
            y_q16_r <= y_q16;

        // Dedicated no-reset y_even_r / y_odd_r (-128 async-reset loads + -128 LUTs via S_ERR load!)
        if (state == S_ERR && !out_valid_r) begin
            y_even_r <= {28'd0, err_code_r};
            y_odd_r  <= 32'd0;
        end else if (s9_valid && !err_abort_r) begin
            if (dec_is_argmax) begin
                if (lm_is_better) begin
                    y_odd_r  <= y_q16_r;
                    y_even_r <= {16'd0, lm_tok_id_w};
                end
            end else if (!out_row[0]) begin
                y_even_r <= y_q16_r;
            end else begin
                y_odd_r  <= y_q16_r;
            end
        end else if (NO_LOCAL_QUANT == 0 && in_ready_r && in_valid) begin
            y_even_r <= in_e;
            y_odd_r  <= in_o;
        end

        // ROLE==0 TP WO & SwiGLU quantized group export + unified qloc mirror datapath registers (no-reset)
        if (ROLE == 0) begin
            if (is_q_xchg_port) begin
                if (sx_we && !q_grp[0])
                    qexp_sx_even_r <= qdiv_resp_sx;
                if (xq_do_wr && !q_wr_idx[2])
                    qexp_xq_even_r <= {q_cl, q_pack24};
                if (qexp_sx_w || qexp_xq_w) begin
                    qexp_is_sx_r <= qexp_sx_w;
                    qexp_tag_r   <= qexp_sx_w ? (8'd240 + {4'd0, q_rel_grp[4:1]})
                                              : (8'd144 + {1'b0, q_rel_grp, q_wr_idx[4:3]});
                end
            end
            if (q_mir_sx || q_mir_xq) begin
                qloc_grp_r  <= q_mir_grp;
                qloc_widx_r <= q_mir_widx;
                qloc_data_r <= q_mir_data;
            end
        end

        // No-async-reset initialized metadata & counters (-311 DFFC across u_lin0+u_lin1 for CLS packing!)
        if (ddr_rd_grant) begin
            burst_addr  <= ba_sum;
            req_rem     <= req_rem_next;
            req_rem_z_r <= (req_rem_next == {REM_W{1'b0}});
        end else if (!do_lin_flush) begin
            if (state == S_CHECK) begin
                burst_addr  <= ba_sum;
                req_rem     <= dec_tot_beats;
                req_rem_z_r <= 1'b0;
            end else if (state == S_CHECK0) begin
                burst_addr  <= ba_sum;
            end
        end

        if (!do_lin_flush && state == S_CHECK3 && mat_cap_ok_r) begin
            burst_rem   <= 8'd0;
            req_chunk_r <= init_burst_cnt;
        end else begin
            if (ddr_rd_grant || pop_any)
                burst_rem <= burst_rem_nxt;
            if (bg_req_fire)
                req_chunk_r <= next_burst_cnt;
        end

        if (pop_sc_any)
            sc_rem <= 5'd16;
        else if (pop_wt_any)
            sc_rem <= sc_rem - 5'd1;
        else if (!do_lin_flush && state == S_CHECK3 && mat_cap_ok_r)
            sc_rem <= 5'd0;

        if (s9_valid && !err_abort_r) begin
            out_row <= out_row_nxt;
            if (dec_is_argmax) begin
                if (out_row == active_lm_last_row) begin
                    out_seq_r     <= 10'd0;
                end
            end else if (!out_row[0]) begin
                // Pre-load out_dst_sel_r on even rows (>=36 cycles before odd row asserts out_valid_r! Covers WK->WV row 192!)
                out_dst_sel_r <= dec_dst_sel;
            end else begin
                out_seq_r     <= chunk_seq_w;
            end
        end else if (!do_lin_flush) begin
            if (state == S_CHECK3) begin
                if (mat_cap_ok_r) begin
                    out_row       <= {ROW_W{1'b0}};
                    out_dst_sel_r <= dec_is_argmax ? 3'd4 : dec_dst_sel;
                end else begin
                    out_dst_sel_r <= 3'd7;
                end
            end else if (state == S_WR_ODD && !mat_cap_ok_r) begin
                out_dst_sel_r <= 3'd7;
            end
        end

        if (state == S_COLLECT && in_valid) begin
            h_req_id <= `GET_REQ_ID(in_token);
            h_flags  <= `GET_FLAGS(in_token);
            if (NO_LOCAL_QUANT == 0)
                wr_seq_r <= in_seq[3:0];
        end
        if (state == S_WR_EVEN || state == S_CHECK2)
            mat_cap_err_r <= mat_cap_err[3:0];
        if ((state == S_WR_ODD || state == S_CHECK3) && !mat_cap_ok_r)
            err_code_r <= mat_cap_err_r;
        if (NO_LOCAL_QUANT == 0) begin
            if (state == S_COLLECT && cmp_odd_r && q_amax_diff[32])
                q_amax <= abs_val_r;
            else if (state == S_WR_ODD && mat_cap_ok_r && (q_tok_cnt == 4'd0 || q_amax_diff[32]))
                q_amax <= abs_val_r;
            else if (state == S_WR_CMP && q_amax_diff[32])
                q_amax <= abs_val_r;
            else if ((state == S_Q_MUL && err_abort_r) || (state == S_Q_WAIT && q_wr_idx == 5'd31) ||
                     (state == S_ERR && !out_valid_r))
                q_amax <= 32'd0;

            if (state == S_Q_DIVW && qdiv_resp_valid) begin
                q_elem   <= 5'd0;
                q_wr_idx <= 5'd0;
            end else if (state == S_Q_MUL && !err_abort_r) begin
                q_elem <= (q_elem == 5'd2) ? 5'd3 : (q_elem + 5'd1);
                if (q_elem == 5'd2) q_wr_idx <= 5'd0;
            end else if (state == S_Q_WAIT) begin
                q_elem <= q_elem + 5'd1;
                if (q_wr_idx != 5'd31) q_wr_idx <= q_wr_idx + 5'd1;
            end
        end
        if (state == S_CHECK3 && mat_cap_ok_r) begin
            m_row_sat   <= 3'd0;
            m_row_odd   <= 1'b0;
            m_grp       <= {GRP_W{1'b0}};
            m_step      <= {STP_W{1'b0}};
            m_step0_rep <= 4'b0000;
        end else if (state == S_MAC_RUN && !err_abort_r) begin
            if (m_need_beat) begin
                if (pop_wt_wait) begin
                    m_step      <= {STP_W{1'b0}};
                    m_step0_rep <= 4'b0000;
                end
            end else if (!at_beat_last) begin
                m_step      <= m_step + {{(STP_W-1){1'b0}}, 1'b1};
                m_step0_rep <= {4{!m_step[0]}};
            end else begin
                m_step      <= {STP_W{1'b0}};
                m_step0_rep <= 4'b0000;
                m_grp       <= next_m_grp;
                m_row_sat   <= next_m_sat;
                m_row_odd   <= next_m_odd;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            qloc_sx_we_r     <= 1'b0;
            qloc_xq_we_r     <= 1'b0;
            qloc_done_out_r  <= 1'b0;
            qexp_valid_r     <= 1'b0;
            state            <= S_COLLECT;
            in_ready_r       <= 1'b1;
            held_sealed      <= 1'b0;
            mat_cap_ok_r     <= 1'b0;
            active_port      <= 3'd0;
            mat_phase2_r     <= 1'b0;
            p2_wait_r        <= 1'b0;
            cap_err_sticky   <= 1'b0;
            out_valid_r      <= 1'b0;
            out_sealed_r     <= 1'b0;
            q_grp            <= 6'd0;
            q_started_r      <= 1'b0;
            qloc_done_r      <= 1'b0;
            nlq_cnt          <= 10'd0;
            q_tok_cnt        <= 4'd0;
            cmp_odd_r        <= 1'b0;
            qdiv_req_valid   <= 1'b0;
            ddr_rd_start     <= 1'b0;
            burst_rem_nz_r   <= 1'b0;
            sc_rem_z_r       <= 1'b1;
            st_mac_run_r     <= 1'b0;
            sc_wr_cnt        <= 2'd0;
            local_err_flush_r<= 1'b0;
            b0_stall_r       <= 1'b0;
            b1_pref_ok_r     <= 1'b0;
            read_grp_r       <= 1'b0;
            m_need_beat      <= 1'b0;
            err_abort_r      <= 1'b0;
            s2_valid         <= 1'b0;
            s3_valid         <= 1'b0;
            s4_valid         <= 1'b0;
            s5_valid         <= 1'b0;
            s5b_valid        <= 1'b0;
            s6_valid         <= 1'b0;
            s7_valid         <= 1'b0;
            s8_valid         <= 1'b0;
            s9_valid         <= 1'b0;
        end else begin
            if (out_valid_r && out_ready) begin
                out_valid_r  <= 1'b0;
                out_sealed_r <= 1'b0;
            end

            // Pipeline valid progression (always ticks cleanly during S_MAC_RUN & S_MAC_DRAIN!)
            s2_valid  <= mac_fire;
            s3_valid  <= s2_valid;
            s4_valid  <= s3_valid && s3_last_stp;
            s5_valid  <= s4_valid;
            s5b_valid <= s5_valid;
            s6_valid  <= s5b_valid;
            s7_valid  <= s6_valid;
            s8_valid  <= s7_valid && s7_last_grp;
            s9_valid  <= s8_valid;

            // Beat pop & background burst grant bookkeeping (shared across wait & zero-bubble overlap!)
            if (ddr_rd_grant)
                ddr_rd_start <= 1'b0;
            else if (bg_req_fire)
                ddr_rd_start <= 1'b1;
            if (ddr_rd_grant || pop_any)
                burst_rem_nz_r <= ddr_rd_grant || (burst_rem != (pop_any ? 8'd1 : 8'd0));
            if (pop_sc_any)
                sc_rem_z_r <= 1'b0;
            else if (pop_wt_any)
                sc_rem_z_r <= (sc_rem == 5'd1);
            if (do_lin_flush || (state == S_CHECK3 && mat_cap_ok_r))
                sc_wr_cnt <= 2'd0;
            else if (sc_wr_en)
                sc_wr_cnt <= (sc_wr_cnt == SC_WR_LAST) ? 2'd0 : (sc_wr_cnt + 2'd1);
            local_err_flush_r <= err_flush_valid && (h_req_id == err_flush_req_id);
            b0_stall_r        <= st_mac_run_r && !err_abort_r && out_valid_r && !m_row_odd && (m_grp[5] || m_grp[4] || m_grp[3]);
            b1_pref_ok_r      <= (ROLE == 1) ? b1_pref_nxt : 1'b0;
            if (ROLE == 0) begin
                qloc_sx_we_r    <= q_mir_sx;
                qloc_xq_we_r    <= q_mir_xq;
                qloc_done_out_r <= q_mir_done;
                qexp_valid_r    <= qexp_sx_w || qexp_xq_w;
            end
            if (NO_LOCAL_QUANT != 0) begin
                if (err_flush_valid)
                    qloc_done_r <= 1'b0;
                else if (qloc_in_done)
                    qloc_done_r <= 1'b1;
            end

            // Stage 9 row completion: stream 2xQ15.16 chunks (or update LM argmax)!
            if (s9_valid && !err_abort_r) begin
                if (dec_is_argmax) begin
                    if (out_row == active_lm_last_row) begin
                        out_valid_r   <= 1'b1;
                        out_sealed_r  <= held_sealed;
                    end
                end else if (out_row[0]) begin
                    out_valid_r   <= 1'b1;
                    out_sealed_r  <= held_sealed;
                end
            end

            // Mid-graph error eviction: cleanly abort in-flight work for err_flush_req_id
            // (drains any active DDR3 burst at 1 beat/cyc so ddr3_smol_bridge NEVER stalls!)
            if (do_lin_flush) begin
                out_valid_r  <= 1'b0;
                out_sealed_r <= 1'b0;
                if (state == S_COLLECT || state == S_WR_EVEN || state == S_WR_ODD || state == S_WR_CMP ||
                    state == S_Q_MUL || state == S_Q_WAIT ||
                    state == S_CHECK || state == S_CHECK0 || state == S_CHECK2 || state == S_CHECK3 ||
                    state == S_EMIT || state == S_ERR) begin
                    q_grp        <= 6'd0;
                    q_started_r  <= 1'b0;
                    mat_phase2_r <= 1'b0;
                    p2_wait_r    <= 1'b0;
                    nlq_cnt      <= 10'd0;
                    qloc_done_r  <= 1'b0;
                    q_tok_cnt    <= 4'd0;
                    cmp_odd_r    <= 1'b0;
                    read_grp_r   <= 1'b0;
                    ddr_rd_start <= 1'b0;
                    err_abort_r  <= 1'b0;
                    state        <= S_COLLECT;
                    in_ready_r   <= 1'b1;
                end else if (state == S_BURST) begin
                    // Never drop ddr_rd_start before ddr_rd_grant: avoids 1-cycle pe_rd_acc -> pe_rd_grant_r race!
                    err_abort_r  <= 1'b1;
                    m_need_beat  <= 1'b1;
                    if (ddr_rd_grant) begin
                        ddr_rd_start <= 1'b0;
                        state        <= S_MAC_RUN;
                        st_mac_run_r <= 1'b1;
                    end
                end else begin
                    err_abort_r <= 1'b1;
                end
            end else begin
                case (state)
                    S_COLLECT: begin
                        out_valid_r  <= 1'b0;
                        out_sealed_r <= 1'b0;
                        ddr_rd_start <= 1'b0;
                        err_abort_r  <= 1'b0;
                        if (NO_LOCAL_QUANT != 0) begin
                            if (in_valid) begin
                                held_sealed <= in_cap_sealed;
                                if (!q_started_r) begin
                                    active_port <= in_port[2:0];
                                    q_started_r <= 1'b1;
                                    nlq_cnt     <= 10'd1;
                                    state       <= S_WR_EVEN;
                                    in_ready_r  <= 1'b0;
                                end else if (nlq_cnt == nlq_last) begin
                                    nlq_cnt     <= 10'd0;
                                    q_started_r <= 1'b0;
                                    state       <= S_CHECK;
                                    in_ready_r  <= 1'b0;
                                end else begin
                                    nlq_cnt     <= nlq_cnt + 10'd1;
                                end
                            end
                        end else begin
                            if (cmp_odd_r)
                                cmp_odd_r <= 1'b0;
                            if (in_valid) begin
                                if (!q_started_r) begin
                                    active_port <= in_port[2:0];
                                    q_grp       <= (tp_en && tp_rank && (in_port[2:0] == 3'd3)) ? 6'd24 :
                                                   (tp_en && tp_rank && (in_port[2:0] == 3'd1)) ? 6'd12 : 6'd0;
                                    q_started_r <= 1'b1;
                                end
                                held_sealed <= in_cap_sealed;
                                state       <= S_WR_EVEN;
                                in_ready_r  <= 1'b0;
                            end
                        end
                    end

                    S_WR_EVEN: begin
                        mat_cap_ok_r <= mat_cap_ok;
                        state        <= S_WR_ODD;
                    end

                    S_WR_ODD: begin
                        if (!mat_cap_ok_r) begin
                            cap_err_sticky <= 1'b1;
                            state          <= S_ERR;
                        end else if (NO_LOCAL_QUANT != 0) begin
                            state      <= S_COLLECT;
                            in_ready_r <= 1'b1;
                        end else begin
                            if (q_tok_cnt == 4'd15) begin
                                state <= S_WR_CMP;
                            end else begin
                                cmp_odd_r  <= 1'b1;
                                q_tok_cnt  <= q_tok_cnt + 4'd1;
                                state      <= S_COLLECT;
                                in_ready_r <= 1'b1;
                            end
                        end
                    end

                    S_WR_CMP: begin
                        if (NO_LOCAL_QUANT == 0) begin
                            q_tok_cnt      <= 4'd0;
                            qdiv_req_valid <= 1'b1;
                            state          <= S_Q_DIVW;
                        end
                    end

                    S_Q_DIVW: begin
                        if (NO_LOCAL_QUANT == 0 && qdiv_resp_valid) begin
                            qdiv_req_valid <= 1'b0;
                            read_grp_r     <= 1'b1;
                            state          <= S_Q_MUL;
                        end
                    end

                    S_Q_MUL: begin
                        if (NO_LOCAL_QUANT == 0) begin
                            if (err_abort_r) begin
                                q_grp       <= 6'd0;
                                q_started_r <= 1'b0;
                                read_grp_r  <= 1'b0;
                                err_abort_r <= 1'b0;
                                state       <= S_COLLECT;
                                in_ready_r  <= 1'b1;
                            end else if (q_elem == 5'd2) begin
                                state <= S_Q_WAIT;
                            end
                        end
                    end

                    S_Q_WAIT: begin
                        if (NO_LOCAL_QUANT == 0) begin
                            if (q_wr_idx == 5'd31) begin
                                read_grp_r <= 1'b0;
                                if (q_grp == q_end_grp) begin
                                    q_grp       <= 6'd0;
                                    q_started_r <= 1'b0;
                                    state       <= S_CHECK;
                                end else begin
                                    q_grp      <= q_grp + 6'd1;
                                    state      <= S_COLLECT;
                                    in_ready_r <= 1'b1;
                                end
                            end
                        end
                    end

                    S_CHECK: begin
                        if (p2_wait_r) begin
                            p2_wait_r <= 1'b0;
                        end else if (mat_phase2_r ||
                                     (((NO_LOCAL_QUANT == 0) || qloc_ready_w) &&
                                      (!is_q_xchg_port || tp_qgrp_done))) begin
                            qloc_done_r <= 1'b0;
                            state       <= S_CHECK0;
                        end
                    end

                    S_CHECK0: begin
                        state <= S_CHECK2;
                    end

                    S_CHECK2: begin
                        mat_cap_ok_r <= mat_cap_ok;
                        state        <= S_CHECK3;
                    end

                    S_CHECK3: begin
                        if (!mat_cap_ok_r) begin
                            cap_err_sticky <= 1'b1;
                            state          <= S_ERR;
                        end else begin
                            sc_rem_z_r     <= 1'b1;
                            m_need_beat    <= 1'b1;
                            burst_rem_nz_r <= 1'b0;
                            ddr_rd_start   <= 1'b1;
                            state          <= S_BURST;
                        end
                    end

                    S_BURST: begin
                        if (ddr_rd_grant) begin
                            ddr_rd_start <= 1'b0;
                            m_need_beat  <= 1'b1;
                            state        <= S_MAC_RUN;
                            st_mac_run_r <= 1'b1;
                        end
                    end

                    S_MAC_RUN: begin
                        if (err_abort_r) begin
                            if (!ddr_rd_start && (burst_rem == 8'd0 || (burst_rem == 8'd1 && pop_abort))) begin
                                m_need_beat  <= 1'b1;
                                state        <= S_MAC_DRAIN;
                                st_mac_run_r <= 1'b0;
                            end
                        end else if (m_need_beat) begin
                            if (pop_wt_wait)
                                m_need_beat <= 1'b0;
                        end else if (at_beat_last) begin
                            if (req_rem_z_r && !burst_rem_nz_r) begin
                                m_need_beat  <= 1'b1;
                                st_mac_run_r <= 1'b0;
                                state        <= S_MAC_DRAIN;
                            end else if (pop_wt_ovl) begin
                                m_need_beat <= 1'b0; // zero-bubble next beat!
                            end else begin
                                m_need_beat <= 1'b1;
                            end
                        end
                    end

                    S_MAC_DRAIN: begin
                        if (!pipe_busy) begin
                            if (err_abort_r) begin
                                err_abort_r  <= 1'b0;
                                mat_phase2_r <= 1'b0;
                                p2_wait_r    <= 1'b0;
                                state        <= S_COLLECT;
                                in_ready_r   <= 1'b1;
                            end else begin
                                state <= S_EMIT;
                            end
                        end
                    end

                    S_EMIT: begin
                        if (!out_valid_r || out_ready) begin
                            if (has_phase2 && !mat_phase2_r) begin
                                mat_phase2_r <= 1'b1;
                                p2_wait_r    <= 1'b1;
                                state        <= S_CHECK;
                            end else begin
                                mat_phase2_r <= 1'b0;
                                p2_wait_r    <= 1'b0;
                                state        <= S_COLLECT;
                                in_ready_r   <= 1'b1;
                            end
                        end
                    end

                    S_ERR: begin
                        if (!out_valid_r) begin
                            q_grp         <= 6'd0;
                            q_started_r   <= 1'b0;
                            mat_phase2_r  <= 1'b0;
                            p2_wait_r     <= 1'b0;
                            nlq_cnt       <= 10'd0;
                            qloc_done_r   <= 1'b0;
                            q_tok_cnt     <= 4'd0;
                            cmp_odd_r     <= 1'b0;
                            out_valid_r   <= 1'b1;
                            out_sealed_r  <= 1'b0;
                        end else if (out_ready) begin
                            out_valid_r  <= 1'b0;
                            out_sealed_r <= 1'b0;
                            err_abort_r  <= 1'b0;
                            state        <= S_COLLECT;
                            in_ready_r   <= 1'b1;
                        end
                    end

                    default: begin
                        state      <= S_COLLECT;
                        in_ready_r <= 1'b1;
                    end
                endcase
            end
        end
    end

endmodule
