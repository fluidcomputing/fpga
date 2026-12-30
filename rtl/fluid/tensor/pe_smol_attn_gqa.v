// Canonical 256-Bit FLUID 3-Port Join GQA Attention + Capability-Protected DDR3 KV-Cache PE
// (pe_smol_attn_gqa, PE_ID = 0xD300)
//
// Phase 3 Upgrade:
//   - 3x GQA KV-Tile Reuse: fetches each K and V beat ONCE per KV head from DDR3 and reuses
//     it across all 3 Q heads (q_sub = 0, 1, 2) via zero-overhead cyclic 16b beat_buf rotation!
//     Cuts KV-cache DDR3 reads by 3x in BOTH 1-board and 2-board modes!
//   - 2:1 Head-Split Attention in 2-Board TP Mode (zero weight-file change!):
//       * tp_mode == 0 (1-board): 3 KV heads (9 Q heads, 480 in -> 288 out)
//       * tp_mode == 1 (Rank 0):  2 KV heads (6 Q heads, 320 in -> 192 out)
//       * tp_mode == 2 (Rank 1):  1 KV head  (3 Q heads, 160 in ->  96 out)
//   - 100% LSB bit-exact against golden reference; full hardware `fluid_cap_check` enforced!

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_attn_gqa #(
    parameter [15:0] PE_ID       = `PE_ID_ATTN_KV,
    parameter [15:0] OUT_DEST    = `PE_ID_MATMUL_Q,
    parameter [7:0]  OUT_PORT    = `LIN0_PORT_WO,
    parameter        ENFORCE_CAP = 1,
    parameter        EXP_FILE    = "exp_lut.mem",
    parameter        K_WIDE      = 2
)(
    input  wire                     clk,
    input  wire                     rst_n,

    `PE_INPUT_PORTS,
    input  wire                     in_cap_sealed,
    `PE_OUTPUT_PORTS,
    output wire                     out_cap_sealed,

    input  wire                     err_flush_valid,
    input  wire [7:0]               err_flush_req_id,
    input  wire [1:0]               tp_mode,

    // DDR3 single-beat WRITE port (passes inline capability bounds!)
    output reg                      ddr_wr_valid,
    output reg  [22:0]              ddr_wr_beat,
    output wire [127:0]             ddr_wr_data,
    output wire [22:0]              ddr_wr_cap_base,
    output wire [23:0]              ddr_wr_cap_bound,
    input  wire                     ddr_wr_ready,

    // Multi-port DDR3 service READ port (passes inline capability bounds!)
    output reg                      ddr_rd_start,
    input  wire                     ddr_rd_grant,
    output wire [22:0]              ddr_rd_beat_addr,
    output wire [11:0]              ddr_rd_beat_cnt,
    output wire [22:0]              ddr_rd_cap_base,
    output wire [23:0]              ddr_rd_cap_bound,
    input  wire                     ddr_rd_valid,
    input  wire [127:0]             ddr_rd_data,
    output wire                     ddr_rd_ready,

    // Arbitrated 5-cycle 48x37 DSP multiply service port
    output reg                      mul_req_valid,
    input  wire                     mul_req_ready,
    output wire signed [47:0]       mul_req_a,
    output wire signed [36:0]       mul_req_b,
    input  wire                     mul_resp_valid,
    input  wire signed [63:0]       mul_resp_res,

    // Shared 39-bit group-quantization + softmax-inv20 divider service port
    output reg                      qdiv_req_valid,
    output wire                     qdiv_req_inv20,
    output wire [31:0]              qdiv_req_amax,
    input  wire                     qdiv_resp_valid,
    input  wire [35:0]              qdiv_resp_inv_step,
    input  wire [31:0]              qdiv_resp_sx,

    output wire                     dbg_busy,
    output reg                      dbg_cap_err
);

    wire rst = !rst_n;

    // 2:1 Head-Split geometry: 1-board (3 KVH / 9 QH), Rank 0 (2 KVH / 6 QH), Rank 1 (1 KVH / 3 QH)
    wire [8:0] rx_last_w   = (tp_mode == 2'd1) ? 9'd319 : (tp_mode == 2'd2) ? 9'd159 : 9'd479;
    wire [8:0] emit_last_w = (tp_mode == 2'd1) ? 9'd191 : (tp_mode == 2'd2) ? 9'd95  : 9'd287;
    wire [1:0] kvh_last_w  = (tp_mode == 2'd1) ? 2'd1   : (tp_mode == 2'd2) ? 2'd0   : 2'd2;

    // Local private 2-bank Q/Out buffer (288x32 even + 288x32 odd = 2 BSRAMs)
    // + K/V buffer [0:383] (1 BSRAM) + 3-head 2-wide vacc_lo/vacc_o_lo/vacc_o_hi (3 BSRAMs when K_WIDE==2!)
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] q_even    [0:287];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] q_odd     [0:287];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] kv_mem    [0:383];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] vacc_lo   [0:255];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] vacc_o_lo [0:127];
    (* syn_ramstyle = "block_ram" *) reg signed [15:0] vacc_o_hi [0:127];

    wire        q_we_e, q_we_o, kv_we_loc;
    wire [8:0]  q_waddr_fin;
    wire [8:0]  kv_waddr_loc;
    wire signed [31:0] q_wdata_e, q_wdata_o, kv_wdata_loc;
    reg  signed [31:0] q_even_r, q_odd_r, kv_rdata, vacc_lo_r, vacc_o_lo_r;
    reg  signed [15:0] vacc_o_hi_r;

    wire [8:0]  q_raddr_mux;
    wire [8:0]  bufb_raddr;
    wire        vacc_rd_active;
    wire [7:0]  vacc_raddr_8;
    wire [7:0]  vacc_waddr_8 = (K_WIDE == 2) ? {1'b0, m3_qsub, m3_addr[4:0]} : {m3_qsub, m3_addr};
    wire [24:0] va1_lo;
    wire [23:0] va1_hi;

    always @(posedge clk) begin
        if (q_we_e)    q_even[q_waddr_fin]            <= q_wdata_e;
        if (q_we_o)    q_odd [q_waddr_fin]            <= q_wdata_o;
        if (kv_we_loc) kv_mem[kv_waddr_loc]           <= kv_wdata_loc;
        if (m3_v_v)    vacc_lo[vacc_waddr_8]          <= $signed({va0_hi[7:0], va0_lo[23:0]});
        if (K_WIDE == 2) begin
            if (m3_v_v) begin
                vacc_o_lo[{m3_qsub, m3_addr[4:0]}] <= $signed({va1_hi[7:0], va1_lo[23:0]});
                vacc_o_hi[{m3_qsub, m3_addr[4:0]}] <= $signed(va1_hi[23:8]);
            end
            vacc_o_lo_r <= vacc_o_lo[vacc_raddr_8[6:0]];
            vacc_o_hi_r <= vacc_o_hi[vacc_raddr_8[6:0]];
        end
        q_even_r  <= q_even[q_raddr_mux];
        q_odd_r   <= q_odd [q_raddr_mux];
        kv_rdata  <= kv_mem[bufb_raddr];
        vacc_lo_r <= vacc_lo[vacc_raddr_8];
    end

    // Universal 256 x 8-bit exp(-d/16) LUT (1 pROM BSRAM)
    (* syn_ramstyle = "block_ram" *) reg [7:0] exp_lut [0:255];
    initial $readmemh(EXP_FILE, exp_lut);

    // Per-KV-head scale cache (2 BSRAMs)
    (* syn_ramstyle = "block_ram" *) reg [31:0] sc_k_mem [0:511];
    (* syn_ramstyle = "block_ram" *) reg [31:0] sc_v_mem [0:511];

    // Combined 3-head score_buf [0:1535] + layer_pos [1536:1567] + 3-head vacc_hi [1792:1983] in 2 SDPB BSRAMs!
    (* syn_ramstyle = "block_ram" *) reg signed [15:0] score_buf [0:2047];
`ifndef SYNTHESIS
    integer li;
    initial begin
        for (li = 1536; li < 1568; li = li + 1)
            score_buf[li] = 16'd0;
    end
`endif

    wire       sc_we;
    reg [31:0] sc_rk, sc_rv;

    wire       score_we;
    reg  [8:0] sw_raddr;
    wire [1:0] sw_rqsub;
    wire signed [15:0] score_wdata;
    reg  signed [15:0] score_rdata;

    wire               pos_wr_en       = (state == S_NORM_DRAIN) && mul_resp_valid && (pipe_wr_idx == 6'd63) &&
                                         (q_sub == 2'd2) && (kvh == kvh_last_w);
    wire               score_we_any    = score_we || m3_v_v || pos_wr_en;
    wire [10:0]        score_waddr_any = pos_wr_en ? {6'b110000, t_layer} :
                                         m3_v_v    ? {3'b111, vacc_waddr_8} : {score_wqsub_w, score_widx_w};
    wire signed [15:0] score_wdata_any = pos_wr_en ? $signed({7'd0, (cur_pos == 9'd511) ? 9'd0 : (cur_pos + 9'd1)}) :
                                         m3_v_v    ? $signed(va0_hi[23:8]) : score_wdata;
    wire [4:0]         pos_rlyr_w      = (state == S_IDLE) ? in_token[`TOKEN_FLAGS_LO + `SFLAG_LAYER_HI : `TOKEN_FLAGS_LO + `SFLAG_LAYER_LO] : t_layer;
    wire [10:0]        score_raddr_any = (state == S_IDLE || state == S_WR_ODD) ? {6'b110000, pos_rlyr_w} :
                                         vacc_rd_active    ? {3'b111, vacc_raddr_8} : {sw_rqsub, sw_raddr};
    wire signed [47:0] vacc_r0         = $signed({score_rdata, vacc_lo_r});
    wire signed [47:0] vacc_r1         = $signed({vacc_o_hi_r, vacc_o_lo_r});

    wire [8:0]         sc_raddr_mux    = (state == S_K_MAC || state == S_K_WAIT_B || state == S_K_DRAIN) ? k_sc_tidx_r : sw_raddr;

    always @(posedge clk) begin
        if (sc_we) begin
            sc_k_mem[t_idx] <= ddr_rd_data[31:0];
            sc_v_mem[t_idx] <= ddr_rd_data[63:32];
        end
        sc_rk <= sc_k_mem[sc_raddr_mux];
        sc_rv <= sc_v_mem[sc_raddr_mux];

        if (score_we_any) score_buf[score_waddr_any] <= score_wdata_any;
        score_rdata <= score_buf[score_raddr_any];
    end

    // Compact 5-bit FSM (exact 32 states, 0..31 -> single-LUT4 state decode!)
    localparam S_IDLE        = 5'd0;
    localparam S_WR_ODD      = 5'd1;
    localparam S_CHECK       = 5'd2;
    localparam S_CHECK2      = 5'd3;
    localparam S_CHECK3      = 5'd4;
    localparam S_KVQ_MAX_RUN = 5'd5;
    localparam S_KVQ_MAX_CHK = 5'd6;
    localparam S_KVQ_DIV_INV = 5'd7;
    localparam S_KVQ_EL_RUN  = 5'd8;
    localparam S_KVQ_EL_DRAIN= 5'd9;
    localparam S_KVQ_WR_WAIT = 5'd10;
    localparam S_KVQ_WR_SC   = 5'd11;
    localparam S_SC_LOAD_REQ = 5'd12;
    localparam S_SC_LOAD_RD  = 5'd13;
    localparam S_K_REQ       = 5'd14;
    localparam S_K_WAIT_B    = 5'd15;
    localparam S_K_MAC       = 5'd16;
    localparam S_K_DRAIN     = 5'd17;
    localparam S_EXP_RUN     = 5'd18;
    localparam S_EXP_DRAIN   = 5'd19;
    localparam S_DIV_WAIT    = 5'd20;
    localparam S_V_REQ       = 5'd21;
    localparam S_V_WV_MUL    = 5'd22;
    localparam S_V_WV_WT     = 5'd23;
    localparam S_V_SKIP      = 5'd24;
    localparam S_V_WAIT_B    = 5'd25;
    localparam S_V_MAC       = 5'd26;
    localparam S_V_DRAIN     = 5'd27;
    localparam S_NORM_RUN    = 5'd28;
    localparam S_NORM_DRAIN  = 5'd29;
    localparam S_EMIT_TOK    = 5'd30;
    localparam S_ERR         = 5'd31;

    reg [4:0]               state;
    reg                     in_ready_r;
    reg [7:0]               h_req_id;
    reg [7:0]               h_flags;
    reg [127:0]             h_cap_tail;
    reg                     held_sealed;
    reg [8:0]               rx_tot_cnt;
    reg                     wr_is_v_r;
    reg [7:0]               wr_seq_r;
    reg [8:0]               emit_seq;
    reg                     out_is_err_r;
    (* syn_preserve = 1 *) reg out_is_err_hdr_r;
    reg [22:0]              ddr_rd_addr_r;
    reg [11:0]              ddr_rd_cnt_r;
    reg                     out_valid_r;
    reg                     out_sealed_r;
    reg                     cap_ok_r;
    reg [3:0]               cap_err_r;
    reg                     q_cap_chk_r;
    reg                     q_cap_chk2_r;
    reg                     local_err_flush_r;
    reg                     qdiv_inv20_r;
    reg                     ddr_rd_rdy_r;
    reg [3:0]               out_err_code_r;
    reg [1:0]               mul_sel_r;

    wire [4:0]  t_layer     = h_flags[`SFLAG_LAYER_HI : `SFLAG_LAYER_LO];
    wire        t_rst_ctx   = h_flags[`SFLAG_RST_BIT];
    wire [8:0]  cur_pos_w   = t_rst_ctx ? 9'd0 : score_rdata[8:0];
    reg  [8:0]  cur_pos;
    wire [22:0] t_cap_base  = h_cap_tail[`TOKEN_CAP_BASE_LO + 22 : `TOKEN_CAP_BASE_LO];
    wire [23:0] t_cap_bound = h_cap_tail[`TOKEN_CAP_BOUND_LO + 23 : `TOKEN_CAP_BOUND_LO];
    wire [22:0] kv_ten_base = t_cap_base;

    // Exact DDR3 KV-cache span for this (layer, cur_pos): (722 - 9*layer)<<9 + (pos+1) (-55 ALUs!)
    wire [6:0]  lh_base      = {t_layer, 1'b0} + {2'd0, t_layer}; // 3 * layer
    wire [9:0]  pos_p1_w     = {1'b0, (state == S_CHECK) ? cur_pos_w : cur_pos} + 10'd1;
    wire [9:0]  kv_hi10      = (10'd722 - ({2'd0, t_layer, 3'd0} + {5'd0, t_layer})) + {9'd0, pos_p1_w[9]};
    wire [22:0] kv_layer_cnt = {4'd0, kv_hi10, pos_p1_w[8:0]};

    reg [22:0]  kv_cnt_r;

    // Unified hardware-minted capability validation on REGISTERED h_cap_tail
    wire        cap_ok;
    wire [63:0] cap_err_code;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .ADDR_W(24), .BASE_MONOTONIC(1)) u_cap (
        .tok         ({128'd0, h_cap_tail}),
        .cap_sealed  (held_sealed),
        .req_rights  (`CAP_RIGHT_EXEC | `CAP_RIGHT_READ | `CAP_RIGHT_WRITE),
        .check_bounds(state == S_CHECK2),
        .req_base    ({9'd0, ddr_wr_beat}),
        .req_len     ({9'd0, kv_cnt_r}),
        .cap_ok      (cap_ok),
        .err_code    (cap_err_code)
    );

    reg [1:0]  kvh;
    reg [1:0]  q_sub;
    wire [3:0] cur_h_base = {2'd0, kvh} + {1'd0, kvh, 1'b0}; // 3 * kvh
    wire [3:0] cur_h      = cur_h_base + {2'd0, q_sub};
    wire [6:0] lh_idx     = lh_base + ((state == S_CHECK) ? 7'd0 : {5'd0, kvh});

    // KV quantization & DDR3 write state
    reg        kv_is_v;
    reg [5:0]  el_idx;
    reg [5:0]  pipe_wr_idx;
    reg [31:0] kv_amax;
    reg [31:0] bufb_abs_r;
    reg [35:0] kv_inv_step;
    reg [31:0] k_sc_latch, v_sc_latch;
    reg [7:0]  kv_even_b;
    reg [127:0] beat_buf;

    assign qdiv_req_inv20 = qdiv_inv20_r;
    assign qdiv_req_amax  = qdiv_inv20_r ? {14'd0, sum_w} : kv_amax;

    // 3x GQA KV-Tile Reuse registers (3 Q heads share each single K and V DDR3 fetch!)
    reg [8:0]  t_idx;
    reg [1:0]  kv_b_idx;
    reg [3:0]  sub_idx;
    reg [1:0]  drain_cnt;
    reg signed [47:0] dot_acc_0, dot_acc_1, dot_acc_2;
    reg signed [15:0] max_score_0, max_score_1, max_score_2;
    reg signed [15:0] sc_q4_r;
    reg [7:0]  diff_cl_r;
    reg [17:0] sum_w;
    reg [20:0] inv_sum_0, inv_sum_1, inv_sum_2;
    reg [32:0] wv_cur_0, wv_cur_1, wv_cur_2;
    reg [2:0]  v_act_mask;
    reg        wv_rd_wait_r;

    wire [1:0] v_first_qsub   = v_act_mask[0] ? 2'd0 : (v_act_mask[1] ? 2'd1 : 2'd2);
    wire       v_has_next_q   = (q_sub == 2'd0) ? (v_act_mask[1] || v_act_mask[2]) :
                                (q_sub == 2'd1) ? v_act_mask[2] : 1'b0;
    wire [1:0] v_next_qsub    = (q_sub == 2'd0) ? (v_act_mask[1] ? 2'd1 : 2'd2) : 2'd2;
    wire [32:0] wv_cur_sel    = (q_sub == 2'd0) ? wv_cur_0 : (q_sub == 2'd1) ? wv_cur_1 : wv_cur_2;
    wire [20:0] inv_sum_sel   = (q_sub == 2'd0) ? inv_sum_0 : (q_sub == 2'd1) ? inv_sum_1 : inv_sum_2;
    wire signed [15:0] max_score_sel = (q_sub == 2'd0) ? max_score_0 : (q_sub == 2'd1) ? max_score_1 : max_score_2;
    wire        v_wv_nz       = (t_idx == 9'd0) || (score_rdata[7:0] != 8'd0);

    // 2-Wide K-Dot AND 2-Wide V-MAC Shared Local 34x8 DSP Pipeline (4xMULT18X18 = 2 DSP macros, 0 forbidden DSPs!)
    wire        emit_fire   = (state == S_EMIT_TOK) && out_valid_r && out_ready;
    wire [8:0]  emit_seq_p1 = emit_seq + 9'd1;
    wire [5:0]  v_vec_idx   = (K_WIDE == 2) ? {1'b0, kv_b_idx, sub_idx[2:0]} : {kv_b_idx, sub_idx};
    wire [4:0]  k_pair_cur  = {kv_b_idx, sub_idx[3:1]};
    wire        k_sub_last    = (K_WIDE == 2) ? (sub_idx[2:0] == 3'd7) : (sub_idx == 4'd15);
    wire        k_sub_prelast = (K_WIDE == 2) ? (sub_idx[2:0] == 3'd6) : (sub_idx == 4'd14);
    wire        v_sub_last    = (K_WIDE == 2) ? (sub_idx[2:0] == 3'd7) : (sub_idx == 4'd15);
    wire        v_sub_prelast = (K_WIDE == 2) ? (sub_idx[2:0] == 3'd6) : (sub_idx == 4'd14);
    wire        k_qsub_last   = (q_sub == 2'd2);
    wire        k_beat_done   = k_sub_last && k_qsub_last;
    wire        v_beat_done   = v_sub_last && !v_has_next_q;

    wire [3:0]  k_rd_h_nxt  = k_sub_last ? (k_qsub_last ? cur_h_base : (cur_h + 4'd1)) : cur_h;
    wire [4:0]  k_rd_p_nxt  = k_sub_last ? (k_qsub_last ? {kv_b_idx + 2'd1, 3'd0} : {kv_b_idx, 3'd0}) :
                              (K_WIDE == 2) ? ({kv_b_idx, sub_idx[2:0]} + 5'd1) :
                              sub_idx[0]    ? (k_pair_cur + 5'd1) : k_pair_cur;
    assign q_raddr_mux = (state == S_NORM_DRAIN) ? 9'd0 :
                         (state == S_EMIT_TOK)   ? (emit_fire ? emit_seq_p1 : emit_seq) :
                         (state == S_K_MAC)      ? {k_rd_h_nxt, k_rd_p_nxt} :
                                                   {cur_h, kv_b_idx, 3'd0};
    (* syn_preserve = 1 *) reg st_v_mac_r;
    (* syn_preserve = 1 *) reg st_kvq_max_r;
    wire        mac_is_v = st_v_mac_r;

    wire signed [31:0] k_q_sel = (K_WIDE == 1 && sub_idx[0]) ? q_odd_r : q_even_r;
    wire signed [33:0] la0 = mac_is_v ? $signed({1'b0, wv_cur_sel}) : {{2{k_q_sel[31]}}, k_q_sel};
    wire signed [7:0]  lb0 = (K_WIDE == 1 && sub_idx[0]) ? $signed(beat_buf[15:8]) : $signed(beat_buf[7:0]);
    wire signed [33:0] la1 = mac_is_v ? $signed({1'b0, wv_cur_sel}) : {{2{q_odd_r[31]}}, q_odd_r};
    wire signed [7:0]  lb1 = $signed(beat_buf[15:8]);

    reg        m1_k_v, m1_k_first, m1_k_last, m1_v_v, m1_v_first;
    reg [8:0]  m1_k_tidx;
    reg [5:0]  m1_addr;
    reg [1:0]  m1_qsub;
    reg signed [25:0] l0_lo;
    reg signed [24:0] l0_hi;

    // Stage M1 -> M2: Merge partial products FIRST in fabric (syn_keep blocks MULTADDALU18X18 -> 0 forbidden DSPs!)
    (* syn_keep = 1 *) wire signed [25:0] l0_lo_k = l0_lo;
    (* syn_keep = 1 *) wire signed [24:0] l0_hi_k = l0_hi;
    wire signed [26:0] m2_lo_nxt;
    wire signed [25:0] m2_hi_nxt;
    wire signed [42:0] m3_vp1_sum_w;
    generate
        if (K_WIDE == 2) begin : g_kw2
            reg signed [25:0] l1_lo;
            reg signed [24:0] l1_hi;
            reg signed [40:0] m2_vp1_r;
            reg signed [40:0] m3_vp1_r;
            (* syn_keep = 1 *) wire signed [25:0] l1_lo_k = l1_lo;
            (* syn_keep = 1 *) wire signed [24:0] l1_hi_k = l1_hi;
            wire signed [26:0] lo_sum = {l0_lo_k[25], l0_lo_k} + {l1_lo_k[25], l1_lo_k};
            wire signed [25:0] hi_sum = {l0_hi_k[24], l0_hi_k} + {l1_hi_k[24], l1_hi_k};
            assign m2_lo_nxt = m1_v_v ? {l0_lo_k[25], l0_lo_k} : lo_sum;
            assign m2_hi_nxt = m1_v_v ? {l0_hi_k[24], l0_hi_k} : hi_sum;
            // Odd V-MAC lane partial product merge directly in M1->M2 (12+12 split add -> 41b, saves 14 FFs!)
            wire [12:0] p1_mid  = {1'b0, {3{l1_lo_k[25]}}, l1_lo_k[25:17]} + {1'b0, l1_hi_k[11:0]};
            wire [12:0] p1_hi_c = {{12{l1_lo_k[25]}}, p1_mid[12]} + {l1_hi_k[23:12], p1_mid[12]};
            wire [11:0] p1_hi   = p1_hi_c[12:1];
            wire signed [40:0] p1_sum = $signed({p1_hi, p1_mid[11:0], l1_lo_k[16:0]});
            always @(posedge clk) begin
                l1_lo    <= $signed({1'b0, la1[16:0]}) * lb1;
                l1_hi    <= $signed(la1[33:17])        * lb1;
                m2_vp1_r <= p1_sum;
                m3_vp1_r <= m2_vp1_r;
            end
            assign m3_vp1_sum_w = {{2{m3_vp1_r[40]}}, m3_vp1_r};
        end else begin : g_kw1
            assign m2_lo_nxt    = {l0_lo_k[25], l0_lo_k};
            assign m2_hi_nxt    = {l0_hi_k[24], l0_hi_k};
            assign m3_vp1_sum_w = 43'sd0;
        end
    endgenerate

    reg        m2_k_v, m2_k_first, m2_k_last, m2_v_v, m2_v_first;
    reg [8:0]  m2_k_tidx;
    reg [5:0]  m2_addr;
    reg [1:0]  m2_qsub;
    reg signed [26:0] m2_lo_r;
    reg signed [25:0] m2_hi_r;

    // Stage M2 -> M3: Single explicit 13+13 split add merges lo + (hi << 17) -> 43b (ZERO MULTADDALU18X18!)
    wire signed [26:0] p_lo_in = (K_WIDE == 2) ? m2_lo_r : {l0_lo_k[25], l0_lo_k};
    wire signed [25:0] p_hi_in = (K_WIDE == 2) ? m2_hi_r : {l0_hi_k[24], l0_hi_k};
    wire [13:0] p_mid  = {1'b0, {3{p_lo_in[26]}}, p_lo_in[26:17]} + {1'b0, p_hi_in[12:0]};
    wire [13:0] p_hi_c = {{13{p_lo_in[26]}}, p_mid[13]} + {p_hi_in[25:13], p_mid[13]};
    wire [12:0] p_hi   = p_hi_c[13:1];
    wire signed [42:0] p01_sum = $signed({p_hi, p_mid[12:0], p_lo_in[16:0]});

    reg        m3_k_v, m3_k_first, m3_k_last, m3_v_v, m3_v_first;
    reg [8:0]  m3_k_tidx;
    reg [5:0]  m3_addr;
    reg [1:0]  m3_qsub;
    reg signed [42:0] m3_vp_sum;

    // Background K-dot score scaling pipeline (overlaps smol_mul_service 100% with next q_sub/t_idx -> 0 stall!)
    reg signed [37:0] k_dot_sh10;
    reg [8:0]         k_sc_tidx_r, k_mul_tidx_r, k_wr_tidx_r;
    reg [1:0]         k_sc_qsub_r, k_mul_qsub_r, k_wr_qsub_r;
    reg               k_sc_s1_r, k_sc_wait_r, k_sc_wr_r;

    // 1-cycle/pos streaming S_EXP pipeline registers
    reg        exp_v1, exp_v2, exp_v3;
    reg [8:0]  exp_t1, exp_t2, exp_t3;

    // Single shared 24+24 fabric accumulator across 3-head K-dot and 3-head V-MAC!
    wire signed [47:0] dot_acc_cur = (m3_qsub == 2'd0) ? dot_acc_0 :
                                     (m3_qsub == 2'd1) ? dot_acc_1 : dot_acc_2;
    wire signed [47:0] vp_ext   = {{5{m3_vp_sum[42]}}, m3_vp_sum};
    wire signed [47:0] acc0_lhs = m3_v_v ? (m3_v_first ? 48'sd0 : vacc_r0) : (m3_k_first ? 48'sd0 : dot_acc_cur);
    wire [24:0] va0_lo   = {1'b0, acc0_lhs[23:0]} + {1'b0, vp_ext[23:0]};
    wire [24:0] va0_hi_c = {acc0_lhs[47:24], va0_lo[24]} + {vp_ext[47:24], va0_lo[24]};
    wire [23:0] va0_hi   = va0_hi_c[24:1];
    wire signed [47:0] dot_nxt  = $signed({va0_hi, va0_lo[23:0]});

    // Odd V-MAC 24+24 split fabric accumulator (active when K_WIDE==2 -> 2x faster S_V_MAC, 0 extra DSPs!)
    wire signed [47:0] vp1_ext   = {{5{m3_vp1_sum_w[42]}}, m3_vp1_sum_w};
    wire signed [47:0] acc1_lhs  = m3_v_first ? 48'sd0 : vacc_r1;
    assign             va1_lo    = {1'b0, acc1_lhs[23:0]} + {1'b0, vp1_ext[23:0]};
    wire [24:0]        va1_hi_c  = {acc1_lhs[47:24], va1_lo[24]} + {vp1_ext[47:24], va1_lo[24]};
    assign             va1_hi    = va1_hi_c[24:1];

    // Exact narrow-adder clamp identities + single shared 32-bit rounding adder
    wire [5:0]  el_idx_p1    = el_idx + 6'd1;
    wire        kvq_fire     = (state == S_KVQ_EL_RUN) && mul_req_valid && mul_req_ready;
    wire        norm_fire    = (state == S_NORM_RUN)   && mul_req_valid && mul_req_ready;
    wire        norm_pre_rd  = ((state == S_V_DRAIN) && (drain_cnt == 2'd0) && (t_idx == cur_pos)) ||
                               ((state == S_V_SKIP)  && (kv_b_idx == 2'd3)  && (t_idx == cur_pos));
    wire        norm_next_q  = (state == S_NORM_DRAIN) && mul_resp_valid && (pipe_wr_idx == 6'd63) && (q_sub != 2'd2);
    wire        v_rd_pipe    = (K_WIDE == 2) ? m2_v_v  : m1_v_v;
    wire [5:0]  v_rd_addr    = (K_WIDE == 2) ? m2_addr : m1_addr;
    wire [1:0]  v_rd_qsub    = (K_WIDE == 2) ? m2_qsub : m1_qsub;
    wire [5:0]  norm_el_nxt  = norm_fire ? el_idx_p1 : el_idx;
    assign vacc_rd_active    = v_rd_pipe || (state == S_NORM_RUN) || norm_pre_rd || norm_next_q;
    assign vacc_raddr_8      = (K_WIDE == 2) ?
                               ((state == S_NORM_RUN) ? {1'b0, q_sub, norm_el_nxt[5:1]} :
                                v_rd_pipe             ? {1'b0, v_rd_qsub, v_rd_addr[4:0]} :
                                norm_next_q           ? {1'b0, q_sub + 2'd1, 5'd0} : 8'd0) :
                               ((state == S_NORM_RUN) ? {q_sub, norm_el_nxt} :
                                v_rd_pipe             ? {v_rd_qsub, v_rd_addr} :
                                norm_next_q           ? {q_sub + 2'd1, 6'd0} : 8'd0);
    assign bufb_raddr        = {kv_is_v ? (3'd3 + {1'b0, kvh}) : {1'b0, kvh},
                                (state == S_KVQ_EL_RUN) ? (kvq_fire ? el_idx_p1 : el_idx) : el_idx};
    wire [8:0]  t_idx_p1     = t_idx  + 9'd1;
    wire [31:0] bufb_abs     = kv_rdata[31] ? (~kv_rdata + 32'd1) : kv_rdata;

    assign sw_rqsub = (state == S_DIV_WAIT) ? ((q_sub == 2'd2) ? 2'd0 : (q_sub + 2'd1)) :
                      (state == S_V_WV_WT && !mul_req_valid) ? (q_sub + 2'd1) :
                      (state == S_V_REQ || state == S_V_SKIP || state == S_V_DRAIN) ? 2'd0 :
                                              q_sub;

    reg                     mul_is_norm_r;
    wire signed [31:0] rnd_base    = mul_is_norm_r ? $signed(mul_resp_res[51:20]) : $signed(mul_resp_res[59:28]);
    wire               rnd_bit     = mul_is_norm_r ? mul_resp_res[19]             : mul_resp_res[27];
    wire               in_kvq_max  = st_kvq_max_r;
    wire               att_cin     = in_kvq_max ? 1'b1 : rnd_bit;
    wire [32:0]        att_add_a   = in_kvq_max ? {1'b0, kv_amax}     : {rnd_base[31], rnd_base};
    wire [32:0]        att_add_b   = in_kvq_max ? {1'b1, ~bufb_abs_r} : 33'd0;
    wire [33:0]        att_add_c   = {att_add_a, att_cin} + {att_add_b, att_cin};
    wire [32:0]        kv_amax_diff= att_add_c[33:1];
    wire signed [31:0] rnd_sum     = $signed(kv_amax_diff[31:0]);

    wire signed [35:0] sh28_v36 = $signed(mul_resp_res[63:28]);
    wire               kv_povf  = !sh28_v36[35] && ((|sh28_v36[34:7]) || (&sh28_v36[6:0]));
    wire               kv_novf  =  sh28_v36[35] && (!(&sh28_v36[34:7]) || (!(|sh28_v36[6:0]) && !mul_resp_res[27]));
    wire signed [7:0]  kv_cl    = kv_povf ?  8'sd127 :
                                  kv_novf ? -8'sd127 : rnd_sum[7:0];

    // Zero-second-adder KV beat address
    wire is_sc_rd     = (state == S_SC_LOAD_REQ) || (state == S_SC_LOAD_RD);
    wire is_k_rd      = (state == S_K_REQ)       || (state == S_K_WAIT_B);
    wire kv_want_sc   = is_sc_rd || (state == S_KVQ_WR_WAIT);
    wire kv_want_k    = (state == S_CHECK) || is_k_rd || ((state == S_KVQ_EL_DRAIN) && !kv_is_v);
    wire [10:0] kv_lo11 = (state == S_KVQ_EL_DRAIN) ? {cur_pos, el_idx[5:4]} : 11'd0;
    wire [8:0]  kv_lo9  = (state == S_KVQ_WR_WAIT)  ? cur_pos                : 9'd0;
    wire [22:0] kv_off_base    = kv_want_sc ? `BEAT_OFF_KV_SC : (kv_want_k ? `BEAT_OFF_KV_K : `BEAT_OFF_KV_V);
    wire [17:0] kv_lh_sh       = kv_want_sc ? {2'd0, lh_idx, 9'd0} : {lh_idx, 11'd0};
    wire [22:0] kv_shared_off  = (kv_off_base + {5'd0, kv_lh_sh}) | {12'd0, kv_want_sc ? {2'd0, kv_lo9} : kv_lo11};
    wire [22:0] kv_shared_base = kv_ten_base + kv_shared_off;
    wire [22:0] kv_wr_beat_w   = kv_shared_base;

    wire signed [16:0] score_diff = $signed({max_score_sel[15], max_score_sel}) - $signed({score_rdata[15], score_rdata});
    wire [7:0]         diff_cl    = (score_diff <= 17'sd0)   ? 8'd0 :
                                    (score_diff >= 17'sd255) ? 8'd255 :
                                                               score_diff[7:0];
    reg [7:0] exp_lut_rd;
    always @(posedge clk) begin
        exp_lut_rd <= exp_lut[diff_cl_r];
    end

    wire               sc_povf    = !sh28_v36[35] && ((|sh28_v36[34:15]) || (&sh28_v36[14:0]));
    wire               sc_novf    =  sh28_v36[35] && !(&sh28_v36[34:15]);
    wire signed [15:0] sc_q4_val  = sc_povf ?  16'sd32767 :
                                    sc_novf ? -16'sd32767 : rnd_sum[15:0];

    wire signed [43:0] nm_v44     = $signed(mul_resp_res[63:20]);
    wire               nm_povf    = !nm_v44[43] && (|nm_v44[42:30]);
    wire               nm_novf    =  nm_v44[43] && !(&nm_v44[42:30]);
    wire signed [31:0] norm_cl    = nm_povf ?  32'sd1073741824 :
                                    nm_novf ? -32'sd1073741824 : rnd_sum;

    wire signed [47:0] dot_sh10   = {{10{k_dot_sh10[37]}}, k_dot_sh10};

    // Drive mul_req_a/b from registered FFs selected by 2-bit mul_sel_r
    assign mul_req_a = (mul_sel_r == 2'd0) ? $signed({{16{kv_rdata[31]}}, kv_rdata}) :
                       (mul_sel_r == 2'd1) ? dot_sh10 :
                       (mul_sel_r == 2'd2) ? $signed({40'd0, score_rdata[7:0]}) :
                                             ((K_WIDE == 2 && el_idx[0]) ? vacc_r1 : vacc_r0);
    assign mul_req_b = (mul_sel_r == 2'd0) ? $signed({1'b0, kv_inv_step}) :
                       (mul_sel_r == 2'd1) ? $signed({5'd0, sc_rk}) :
                       (mul_sel_r == 2'd2) ? $signed({5'd0, sc_rv}) :
                                             $signed({16'd0, inv_sum_sel});

    // Combinational BSRAM write controls (1-cycle Q arrival write into q_even + q_odd!)
    wire [7:0] in_port    = `GET_PORT(in_token);
    wire [8:0] in_seq     = in_token[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire       idle_wr_ok = (state == S_IDLE) && in_valid;
    wire       norm_wr_ok = mul_is_norm_r && mul_resp_valid;

    assign q_we_e      = (norm_wr_ok && !pipe_wr_idx[0]) || (idle_wr_ok && (in_port == 8'd0));
    assign q_we_o      = (norm_wr_ok &&  pipe_wr_idx[0]) || (idle_wr_ok && (in_port == 8'd0));
    assign q_waddr_fin = norm_wr_ok ? {cur_h, pipe_wr_idx[5:1]} : in_seq;
    assign q_wdata_e   = norm_wr_ok ? norm_cl : in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0];
    assign q_wdata_o   = norm_wr_ok ? norm_cl : in_token[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];

    wire [8:0] kv_base_w = (state == S_WR_ODD) ? {wr_seq_r, 1'b1} : {in_seq[7:0], 1'b0};
    wire       kv_v_sel  = (state == S_WR_ODD) ? wr_is_v_r        : (in_port == 8'd2);
    assign kv_we_loc     = (idle_wr_ok && (in_port == 8'd1 || in_port == 8'd2)) || (state == S_WR_ODD);
    assign kv_waddr_loc  = kv_v_sel ? (9'd192 + kv_base_w) : kv_base_w;
    assign kv_wdata_loc  = (state == S_WR_ODD) ? $signed(kv_amax) : in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO + 0];

    assign sc_we        = (state == S_SC_LOAD_RD) && ddr_rd_valid;
    wire [8:0] score_widx_w  = exp_v3 ? exp_t3 : k_wr_tidx_r;
    wire [1:0] score_wqsub_w = exp_v3 ? q_sub  : k_wr_qsub_r;
    assign score_we     = k_sc_wr_r || exp_v3;
    assign score_wdata  = exp_v3 ? {8'd0, exp_lut_rd} : sc_q4_r;

    assign ddr_rd_beat_addr = ddr_rd_addr_r;
    assign ddr_rd_beat_cnt  = ddr_rd_cnt_r;
    assign ddr_rd_cap_base  = t_cap_base;
    assign ddr_rd_cap_bound = t_cap_bound;
    assign ddr_wr_cap_base  = t_cap_base;
    assign ddr_wr_cap_bound = t_cap_bound;
    assign ddr_wr_data      = {beat_buf[127:64], (state == S_KVQ_WR_SC) ? {v_sc_latch, k_sc_latch} : beat_buf[63:0]};

    wire k_next_beat_now = (state == S_K_MAC) && k_beat_done && ((kv_b_idx != 2'd3) || (t_idx != cur_pos));
    wire v_next_beat_now = (state == S_V_MAC) && v_beat_done && (kv_b_idx != 2'd3);

    assign in_ready       = in_ready_r;
    assign out_token      = {
        out_is_err_hdr_r ? `PE_SINK     : OUT_DEST,                    // [255:240]
        out_is_err_hdr_r ? 8'd0         : OUT_PORT,                    // [239:232]
        out_is_err_hdr_r ? `TTYPE_ERROR : `TTYPE_UINT64,               // [231:224]
        h_req_id,                                                      // [223:216]
        h_flags,                                                       // [215:208]
        out_is_err_r ? 16'd0        : {7'd0, emit_seq},                // [207:192]
        out_is_err_r ? {60'd0, out_err_code_r} : {q_odd_r, q_even_r},  // [191:128]
        h_cap_tail                                                     // [127:0]
    };
    assign out_valid      = out_valid_r;
    assign out_cap_sealed = out_sealed_r;
    assign ddr_rd_ready   = ddr_rd_rdy_r;
    assign dbg_busy       = (state != S_IDLE) || (rx_tot_cnt != 9'd0);

    // Pure 2:1 beat_buf load / 16-bit CYCLIC ROTATE (reuses each K/V beat across all 3 Q heads with 0 extra BSRAM!)
    wire kvq_in_pass = (state == S_KVQ_EL_RUN) || (state == S_KVQ_EL_DRAIN);
    wire beat_ld   = ((state == S_K_WAIT_B) || (state == S_V_WAIT_B) || k_next_beat_now || v_next_beat_now) && ddr_rd_valid;
    wire beat_sh16 = (kvq_in_pass && mul_resp_valid && pipe_wr_idx[0]) ||
                     ((state == S_K_MAC || state == S_V_MAC) && ((K_WIDE == 2) || sub_idx[0]));

    // Local 34x8 DSP + 3-stage datapath pipeline
    always @(posedge clk) begin
        l0_lo     <= $signed({1'b0, la0[16:0]}) * lb0;
        l0_hi     <= $signed(la0[33:17])        * lb0;
        m2_lo_r   <= m2_lo_nxt;
        m2_hi_r   <= m2_hi_nxt;
        m3_vp_sum <= p01_sum;
        if (state == S_IDLE && in_valid) h_cap_tail <= in_token[127:0];
        if (kvq_in_pass && mul_resp_valid && !pipe_wr_idx[0]) kv_even_b <= kv_cl;
        if (beat_ld)        beat_buf <= ddr_rd_data;
        else if (beat_sh16) beat_buf <= {kvq_in_pass ? {kv_cl, kv_even_b} : beat_buf[15:0], beat_buf[127:16]};
        bufb_abs_r <= bufb_abs;

        // 3-head K-dot accumulators
        if (m3_k_v) begin
            case (m3_qsub)
                2'd0:    dot_acc_0 <= dot_nxt;
                2'd1:    dot_acc_1 <= dot_nxt;
                default: dot_acc_2 <= dot_nxt;
            endcase
        end
        if (m3_k_v && m3_k_last) begin
            k_dot_sh10  <= dot_nxt[47:10];
            k_sc_tidx_r <= m3_k_tidx;
            k_sc_qsub_r <= m3_qsub;
        end
        if (exp_v1) diff_cl_r <= diff_cl;

        if (state == S_CHECK) begin
            kv_cnt_r <= kv_layer_cnt;
        end
        if (state == S_IDLE && !((q_cap_chk2_r && !cap_ok_r)) && in_valid)
            kv_amax <= in_token[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];
        else if ((state == S_CHECK3 && cap_ok_r) || (state == S_KVQ_MAX_RUN && drain_cnt == 2'd0))
            kv_amax <= 32'd0;
        else if (state == S_KVQ_MAX_RUN && (drain_cnt == 2'd2) && kv_amax_diff[32])
            kv_amax <= bufb_abs_r;

        if (state == S_KVQ_DIV_INV && qdiv_resp_valid) begin
            kv_inv_step <= qdiv_resp_inv_step;
            if (!kv_is_v) k_sc_latch <= qdiv_resp_sx;
            else          v_sc_latch <= qdiv_resp_sx;
        end
        if (state == S_V_WV_WT && mul_resp_valid) begin
            case (q_sub)
                2'd0:    wv_cur_0 <= mul_resp_res[39:7];
                2'd1:    wv_cur_1 <= mul_resp_res[39:7];
                default: wv_cur_2 <= mul_resp_res[39:7];
            endcase
        end
        if (k_sc_s1_r) begin
            k_mul_tidx_r <= k_sc_tidx_r;
            k_mul_qsub_r <= k_sc_qsub_r;
        end
        if (k_sc_wait_r && mul_resp_valid) begin
            sc_q4_r     <= sc_q4_val;
            k_wr_tidx_r <= k_mul_tidx_r;
            k_wr_qsub_r <= k_mul_qsub_r;
        end
        if (state == S_K_REQ) begin
            max_score_0 <= -16'sd32768;
            max_score_1 <= -16'sd32768;
            max_score_2 <= -16'sd32768;
        end else if (k_sc_wr_r) begin
            case (k_wr_qsub_r)
                2'd0:    if (k_wr_tidx_r == 9'd0 || sc_q4_r > max_score_0) max_score_0 <= sc_q4_r;
                2'd1:    if (k_wr_tidx_r == 9'd0 || sc_q4_r > max_score_1) max_score_1 <= sc_q4_r;
                default: if (k_wr_tidx_r == 9'd0 || sc_q4_r > max_score_2) max_score_2 <= sc_q4_r;
            endcase
        end
        if ((state == S_K_DRAIN && k_sc_wr_r && (k_wr_tidx_r == cur_pos) && (k_wr_qsub_r == 2'd2)) ||
            (state == S_DIV_WAIT && qdiv_resp_valid && (q_sub != 2'd2)))
            sum_w <= 18'd0;
        else if (exp_v3)
            sum_w <= sum_w + {10'd0, exp_lut_rd};
        if (state == S_DIV_WAIT && qdiv_resp_valid) begin
            case (q_sub)
                2'd0:    inv_sum_0 <= qdiv_resp_inv_step[20:0];
                2'd1:    inv_sum_1 <= qdiv_resp_inv_step[20:0];
                default: inv_sum_2 <= qdiv_resp_inv_step[20:0];
            endcase
        end

        // No-async-reset pipeline payload registers
        m1_k_first <= (kv_b_idx == 2'd0) && ((K_WIDE == 2) ? (sub_idx[2:0] == 3'd0) : (sub_idx == 4'd0));
        m1_k_last  <= (kv_b_idx == 2'd3) && k_sub_last;
        m1_k_tidx  <= t_idx;
        m1_v_first <= (t_idx == 9'd0);
        m1_addr    <= v_vec_idx;
        m1_qsub    <= q_sub;
        m2_k_first <= m1_k_first;
        m2_k_last  <= m1_k_last;
        m2_k_tidx  <= m1_k_tidx;
        m2_v_first <= m1_v_first;
        m2_addr    <= m1_addr;
        m2_qsub    <= m1_qsub;
        m3_k_first <= (K_WIDE == 2) ? m2_k_first : m1_k_first;
        m3_k_last  <= (K_WIDE == 2) ? m2_k_last  : m1_k_last;
        m3_k_tidx  <= (K_WIDE == 2) ? m2_k_tidx  : m1_k_tidx;
        m3_v_first <= (K_WIDE == 2) ? m2_v_first : m1_v_first;
        m3_addr    <= (K_WIDE == 2) ? m2_addr    : m1_addr;
        m3_qsub    <= (K_WIDE == 2) ? m2_qsub    : m1_qsub;
        if (state == S_EXP_RUN) exp_t1 <= t_idx;
        exp_t2     <= exp_t1;
        exp_t3     <= exp_t2;

        // No-async-reset initialized metadata & loop counters
        cap_err_r <= cap_err_code[3:0];
        if (state == S_IDLE && !(q_cap_chk2_r && !cap_ok_r) && in_valid) begin
            h_req_id  <= `GET_REQ_ID(in_token);
            h_flags   <= `GET_FLAGS(in_token);
            wr_is_v_r <= (in_port == 8'd2);
            wr_seq_r  <= in_seq[7:0];
        end
        if ((state == S_IDLE && q_cap_chk2_r && !cap_ok_r) ||
            (state == S_WR_ODD && q_cap_chk2_r && !cap_ok_r) ||
            (state == S_CHECK3 && !cap_ok_r))
            out_err_code_r <= cap_err_r;

        if (state == S_CHECK)
            cur_pos <= cur_pos_w;

        if ((state == S_CHECK) ||
            (state == S_KVQ_EL_DRAIN && mul_resp_valid && pipe_wr_idx[3:0] == 4'd15) ||
            (state == S_KVQ_WR_WAIT && ddr_wr_valid && ddr_wr_ready && el_idx == 6'd63 && kv_is_v))
            ddr_wr_beat <= kv_wr_beat_w;

        if (state == S_CHECK3 && cap_ok_r) begin
            kvh     <= 2'd0;
            kv_is_v <= 1'b0;
        end else if (state == S_KVQ_WR_WAIT && ddr_wr_valid && ddr_wr_ready && el_idx == 6'd63 && !kv_is_v) begin
            kv_is_v <= 1'b1;
        end else if (state == S_KVQ_WR_SC && ddr_wr_valid && ddr_wr_ready) begin
            kvh     <= (kvh == kvh_last_w) ? 2'd0 : (kvh + 2'd1);
            kv_is_v <= 1'b0;
        end else if (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx == 6'd63 && q_sub == 2'd2 && kvh != kvh_last_w) begin
            kvh <= kvh + 2'd1;
        end

        // q_sub transitions across K-dot, Softmax, V-WV scan, V-MAC, and Norm
        if ((state == S_KVQ_WR_SC && ddr_wr_valid && ddr_wr_ready && kvh == kvh_last_w) ||
            (state == S_SC_LOAD_RD && ddr_rd_valid && t_idx == cur_pos) ||
            (state == S_K_MAC && k_beat_done) ||
            (state == S_K_DRAIN && k_sc_wr_r && k_wr_tidx_r == cur_pos && k_wr_qsub_r == 2'd2) ||
            (state == S_DIV_WAIT && qdiv_resp_valid && q_sub == 2'd2) ||
            (state == S_V_SKIP && ddr_rd_valid && kv_b_idx == 2'd3) ||
            (state == S_V_DRAIN && drain_cnt == 2'd0) ||
            (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx == 6'd63 && q_sub == 2'd2))
            q_sub <= 2'd0;
        else if ((state == S_K_MAC && k_sub_last && !k_qsub_last) ||
                 (state == S_DIV_WAIT && qdiv_resp_valid && q_sub != 2'd2) ||
                 (state == S_V_WV_MUL && !wv_rd_wait_r && !v_wv_nz && q_sub != 2'd2) ||
                 (state == S_V_WV_WT && mul_resp_valid && q_sub != 2'd2) ||
                 (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx == 6'd63 && q_sub != 2'd2))
            q_sub <= q_sub + 2'd1;
        else if (state == S_V_WV_MUL && !wv_rd_wait_r && !v_wv_nz && q_sub == 2'd2 && (v_act_mask != 3'b000))
            q_sub <= v_first_qsub;
        else if (state == S_V_WV_WT && mul_resp_valid && q_sub == 2'd2)
            q_sub <= v_act_mask[0] ? 2'd0 : (v_act_mask[1] ? 2'd1 : 2'd2);
        else if (state == S_V_MAC && v_sub_last) begin
            if (v_has_next_q)            q_sub <= v_next_qsub;
            else if (kv_b_idx != 2'd3)   q_sub <= v_first_qsub;
        end

        if ((state == S_CHECK3 && cap_ok_r) ||
            (state == S_KVQ_MAX_RUN && drain_cnt == 2'd2 && pipe_wr_idx == 6'd63) ||
            (state == S_KVQ_WR_WAIT && ddr_wr_valid && ddr_wr_ready && el_idx == 6'd63 && !kv_is_v) ||
            (state == S_KVQ_WR_SC && ddr_wr_valid && ddr_wr_ready && kvh != kvh_last_w) ||
            (state == S_V_SKIP && ddr_rd_valid && kv_b_idx == 2'd3 && t_idx == cur_pos) ||
            (state == S_V_DRAIN && drain_cnt == 2'd0 && t_idx == cur_pos) ||
            (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx == 6'd63 && q_sub != 2'd2))
            el_idx <= 6'd0;
        else if ((state == S_KVQ_MAX_RUN && el_idx != 6'd63) ||
                 (state == S_KVQ_EL_RUN && kvq_fire && el_idx[3:0] != 4'd15) ||
                 (state == S_KVQ_EL_DRAIN && mul_resp_valid && pipe_wr_idx[3:0] == 4'd15 && el_idx != 6'd63) ||
                 (state == S_NORM_RUN && norm_fire && el_idx != 6'd63))
            el_idx <= el_idx_p1;

        if ((state == S_CHECK3 && cap_ok_r) ||
            (state == S_KVQ_DIV_INV && qdiv_resp_valid) ||
            (state == S_KVQ_WR_WAIT && ddr_wr_valid && ddr_wr_ready && el_idx == 6'd63 && !kv_is_v) ||
            (state == S_KVQ_WR_SC && ddr_wr_valid && ddr_wr_ready && kvh != kvh_last_w) ||
            (state == S_V_SKIP && ddr_rd_valid && kv_b_idx == 2'd3 && t_idx == cur_pos) ||
            (state == S_V_DRAIN && drain_cnt == 2'd0 && t_idx == cur_pos) ||
            (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx == 6'd63 && q_sub != 2'd2))
            pipe_wr_idx <= 6'd0;
        else if (state == S_KVQ_WR_WAIT && ddr_wr_valid && ddr_wr_ready && el_idx != 6'd63)
            pipe_wr_idx <= el_idx;
        else if ((state == S_KVQ_MAX_RUN && drain_cnt == 2'd2 && pipe_wr_idx != 6'd63) ||
                 (state == S_KVQ_EL_RUN && mul_resp_valid) ||
                 (state == S_KVQ_EL_DRAIN && mul_resp_valid && pipe_wr_idx[3:0] != 4'd15) ||
                 (state == S_NORM_RUN && mul_resp_valid) ||
                 (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx != 6'd63))
            pipe_wr_idx <= pipe_wr_idx + 6'd1;

        if ((state == S_CHECK3 && cap_ok_r) ||
            (state == S_KVQ_WR_WAIT && ddr_wr_valid && ddr_wr_ready && el_idx == 6'd63 && !kv_is_v) ||
            (state == S_KVQ_WR_SC && ddr_wr_valid && ddr_wr_ready && kvh != kvh_last_w))
            drain_cnt <= 2'd0;
        else if (state == S_KVQ_MAX_RUN && drain_cnt != 2'd2)
            drain_cnt <= drain_cnt + 2'd1;
        else if (state == S_V_MAC && v_beat_done && kv_b_idx == 2'd3)
            drain_cnt <= (K_WIDE == 2) ? 2'd2 : 2'd1;
        else if (state == S_V_DRAIN && drain_cnt != 2'd0)
            drain_cnt <= drain_cnt - 2'd1;

        if ((state == S_KVQ_WR_SC && ddr_wr_valid && ddr_wr_ready && kvh == kvh_last_w) ||
            (state == S_SC_LOAD_REQ) || (state == S_K_REQ) || (state == S_V_REQ) ||
            (state == S_K_DRAIN && k_sc_wr_r && k_wr_tidx_r == cur_pos && k_wr_qsub_r == 2'd2) ||
            (state == S_DIV_WAIT && qdiv_resp_valid && q_sub != 2'd2))
            t_idx <= 9'd0;
        else if ((state == S_SC_LOAD_RD && ddr_rd_valid && t_idx != cur_pos) ||
                 (state == S_K_MAC && k_beat_done && kv_b_idx == 2'd3 && t_idx != cur_pos) ||
                 (state == S_EXP_RUN && t_idx != cur_pos) ||
                 (state == S_V_SKIP && ddr_rd_valid && kv_b_idx == 2'd3 && t_idx != cur_pos) ||
                 (state == S_V_DRAIN && drain_cnt == 2'd0 && t_idx != cur_pos))
            t_idx <= t_idx_p1;

        if ((state == S_SC_LOAD_RD && ddr_rd_valid && t_idx == cur_pos) ||
            (state == S_K_REQ) || (state == S_V_REQ) ||
            (state == S_K_MAC && k_beat_done && kv_b_idx == 2'd3 && t_idx != cur_pos) ||
            (state == S_V_WV_MUL && !wv_rd_wait_r && !v_wv_nz && q_sub == 2'd2) ||
            (state == S_V_WV_WT && mul_resp_valid && q_sub == 2'd2))
            kv_b_idx <= 2'd0;
        else if ((state == S_K_MAC && k_beat_done && kv_b_idx != 2'd3) ||
                 (state == S_V_SKIP && ddr_rd_valid && kv_b_idx != 2'd3) ||
                 (state == S_V_MAC && v_beat_done && kv_b_idx != 2'd3))
            kv_b_idx <= kv_b_idx + 2'd1;

        if ((state == S_SC_LOAD_RD && ddr_rd_valid && t_idx == cur_pos) ||
            (state == S_K_REQ) || (state == S_V_REQ) ||
            (state == S_K_WAIT_B && ddr_rd_valid) ||
            (state == S_K_MAC && k_sub_last && !(k_qsub_last && kv_b_idx == 2'd3 && t_idx == cur_pos)) ||
            (state == S_V_WV_MUL && !wv_rd_wait_r && !v_wv_nz && q_sub == 2'd2) ||
            (state == S_V_WV_WT && mul_resp_valid && q_sub == 2'd2) ||
            (state == S_V_WAIT_B && ddr_rd_valid) ||
            (state == S_V_MAC && v_sub_last && (v_has_next_q || kv_b_idx != 2'd3)))
            sub_idx <= 4'd0;
        else if ((state == S_K_MAC && !k_sub_last) || (state == S_V_MAC && !v_sub_last))
            sub_idx <= sub_idx + 4'd1;

        if ((state == S_K_REQ) ||
            (state == S_K_DRAIN && k_sc_wr_r && k_wr_tidx_r == cur_pos && k_wr_qsub_r == 2'd2) ||
            (state == S_EXP_DRAIN && !exp_v1 && !exp_v2 && !exp_v3) ||
            (state == S_DIV_WAIT && qdiv_resp_valid) ||
            (state == S_V_REQ))
            sw_raddr <= 9'd0;
        else if ((state == S_EXP_RUN && t_idx != cur_pos) ||
                 (state == S_V_SKIP && ddr_rd_valid && kv_b_idx == 2'd1 && t_idx != cur_pos) ||
                 (state == S_V_DRAIN && drain_cnt == 2'd1 && t_idx != cur_pos))
            sw_raddr <= t_idx_p1;

        if (state == S_NORM_DRAIN && mul_resp_valid && pipe_wr_idx == 6'd63 && q_sub == 2'd2 && kvh == kvh_last_w)
            emit_seq <= 9'd0;
        else if (state == S_EMIT_TOK && emit_fire && emit_seq != emit_last_w)
            emit_seq <= emit_seq_p1;

        if (state == S_SC_LOAD_REQ || state == S_K_REQ || state == S_V_REQ) begin
            ddr_rd_addr_r <= kv_shared_base;
            ddr_rd_cnt_r  <= is_sc_rd ? {2'd0, pos_p1_w} : {pos_p1_w, 2'd0};
        end
    end

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            state          <= S_IDLE;
            st_v_mac_r     <= 1'b0;
            st_kvq_max_r   <= 1'b0;
            in_ready_r     <= 1'b1;
            held_sealed    <= 1'b0;
            rx_tot_cnt     <= 9'd0;
            out_is_err_r   <= 1'b0;
            out_is_err_hdr_r <= 1'b0;
            out_valid_r    <= 1'b0;
            out_sealed_r   <= 1'b0;
            cap_ok_r          <= 1'b0;
            q_cap_chk_r       <= 1'b0;
            q_cap_chk2_r      <= 1'b0;
            mul_is_norm_r     <= 1'b0;
            local_err_flush_r <= 1'b0;
            qdiv_inv20_r      <= 1'b0;
            ddr_rd_rdy_r      <= 1'b0;
            ddr_wr_valid   <= 1'b0;
            ddr_rd_start   <= 1'b0;
            mul_req_valid  <= 1'b0;
            mul_sel_r      <= 2'd0;
            qdiv_req_valid <= 1'b0;
            v_act_mask     <= 3'b000;
            wv_rd_wait_r   <= 1'b0;
            m1_k_v <= 1'b0; m1_v_v <= 1'b0;
            m2_k_v <= 1'b0; m2_v_v <= 1'b0;
            m3_k_v <= 1'b0; m3_v_v <= 1'b0;
            k_sc_s1_r <= 1'b0; k_sc_wait_r <= 1'b0; k_sc_wr_r <= 1'b0;
            exp_v1 <= 1'b0; exp_v2 <= 1'b0; exp_v3 <= 1'b0;
            dbg_cap_err <= 1'b0;
        end else begin
            if (mul_req_valid && mul_req_ready && state != S_KVQ_EL_RUN && state != S_NORM_RUN)
                mul_req_valid <= 1'b0;

            // ---- K-Dot / V-MAC Local Control Pipeline ----
            m1_k_v <= (state == S_K_MAC);
            m1_v_v <= (state == S_V_MAC);
            m2_k_v <= m1_k_v;
            m2_v_v <= m1_v_v;
            m3_k_v <= (K_WIDE == 2) ? m2_k_v : m1_k_v;
            m3_v_v <= (K_WIDE == 2) ? m2_v_v : m1_v_v;

            // Background K-dot score scaling (overlaps 100% with next q_sub/t_idx S_K_MAC!)
            k_sc_s1_r <= m3_k_v && m3_k_last;
            if (k_sc_s1_r) begin
                mul_sel_r     <= 2'd1;
                mul_req_valid <= 1'b1;
                k_sc_wait_r   <= 1'b1;
            end
            if (k_sc_wait_r && mul_resp_valid) begin
                k_sc_wait_r <= 1'b0;
                k_sc_wr_r   <= 1'b1;
            end else begin
                k_sc_wr_r   <= 1'b0;
            end

            // 1-cycle/pos S_EXP pipeline progression
            exp_v2 <= exp_v1;
            exp_v3 <= exp_v2;
            if (state != S_EXP_RUN) exp_v1 <= 1'b0;

            local_err_flush_r <= err_flush_valid && (h_req_id == err_flush_req_id);
            cap_ok_r          <= cap_ok;

            // Poison-free mid-graph error eviction for partial Q/K/V chunks
            if (local_err_flush_r && (state == S_IDLE) && (rx_tot_cnt != 9'd0)) begin
                rx_tot_cnt   <= 9'd0;
                q_cap_chk_r  <= 1'b0;
                q_cap_chk2_r <= 1'b0;
            end else case (state)
                // 3-Port FLUID Dataflow Join: 1-cyc Q write (q_even/q_odd) + 2-cyc K/V write (kv_mem)
                S_IDLE: begin
                    out_valid_r  <= 1'b0;
                    out_sealed_r <= 1'b0;
                    ddr_wr_valid <= 1'b0;
                    if (q_cap_chk2_r && !cap_ok_r) begin
                        rx_tot_cnt     <= 9'd0;
                        q_cap_chk_r    <= 1'b0;
                        q_cap_chk2_r   <= 1'b0;
                        dbg_cap_err    <= 1'b1;
                        state          <= S_ERR;
                        in_ready_r     <= 1'b0;
                    end else if (in_valid) begin
                        held_sealed  <= in_cap_sealed;
                        q_cap_chk2_r <= q_cap_chk_r;
                        if (in_port == 8'd0) begin
                            if (rx_tot_cnt == rx_last_w) begin
                                rx_tot_cnt   <= 9'd0;
                                q_cap_chk_r  <= 1'b0;
                                q_cap_chk2_r <= 1'b0;
                                state        <= S_CHECK;
                                in_ready_r   <= 1'b0;
                            end else begin
                                rx_tot_cnt  <= rx_tot_cnt + 9'd1;
                                q_cap_chk_r <= 1'b1;
                            end
                        end else if (in_port <= 8'd2) begin
                            q_cap_chk_r <= 1'b0;
                            state       <= S_WR_ODD;
                            in_ready_r  <= 1'b0;
                        end else begin
                            q_cap_chk_r <= 1'b0;
                        end
                    end else begin
                        q_cap_chk2_r <= q_cap_chk_r;
                        q_cap_chk_r  <= 1'b0;
                    end
                end

                S_WR_ODD: begin
                    if (q_cap_chk2_r && !cap_ok_r) begin
                        rx_tot_cnt     <= 9'd0;
                        q_cap_chk_r    <= 1'b0;
                        q_cap_chk2_r   <= 1'b0;
                        dbg_cap_err    <= 1'b1;
                        state          <= S_ERR;
                    end else if (rx_tot_cnt == rx_last_w) begin
                        rx_tot_cnt   <= 9'd0;
                        q_cap_chk2_r <= 1'b0;
                        state        <= S_CHECK;
                    end else begin
                        rx_tot_cnt   <= rx_tot_cnt + 9'd1;
                        q_cap_chk2_r <= 1'b1;
                        state        <= S_IDLE;
                        in_ready_r   <= 1'b1;
                    end
                end

                S_CHECK: begin
                    state <= S_CHECK2;
                end

                S_CHECK2: begin
                    state <= S_CHECK3;
                end

                S_CHECK3: begin
                    if (!cap_ok_r) begin
                        dbg_cap_err <= 1'b1;
                        state       <= S_ERR;
                    end else begin
                        state        <= S_KVQ_MAX_RUN;
                        st_kvq_max_r <= 1'b1;
                    end
                end

                // ---- Step 1: Pipelined 1-cyc/elem KV Max + Quantize & Write into DDR3 ----
                S_KVQ_MAX_RUN: begin
                    if (drain_cnt == 2'd2 && pipe_wr_idx == 6'd63) begin
                        state        <= S_KVQ_MAX_CHK;
                        st_kvq_max_r <= 1'b0;
                    end
                end

                S_KVQ_MAX_CHK: begin
                    qdiv_inv20_r   <= 1'b0;
                    qdiv_req_valid <= 1'b1;
                    state          <= S_KVQ_DIV_INV;
                end

                S_KVQ_DIV_INV: begin
                    if (qdiv_resp_valid) begin
                        qdiv_req_valid <= 1'b0;
                        mul_sel_r      <= 2'd0;
                        mul_req_valid  <= 1'b1;
                        state          <= S_KVQ_EL_RUN;
                    end
                end

                S_KVQ_EL_RUN: begin
                    if (kvq_fire && el_idx[3:0] == 4'd15) begin
                        mul_req_valid <= 1'b0;
                        state         <= S_KVQ_EL_DRAIN;
                    end
                end

                S_KVQ_EL_DRAIN: begin
                    if (mul_resp_valid && pipe_wr_idx[3:0] == 4'd15) begin
                        ddr_wr_valid <= 1'b1;
                        state        <= S_KVQ_WR_WAIT;
                    end
                end

                S_KVQ_WR_WAIT: begin
                    if (ddr_wr_valid && ddr_wr_ready) begin
                        ddr_wr_valid <= 1'b0;
                        if (el_idx == 6'd63) begin
                            if (!kv_is_v) begin
                                state        <= S_KVQ_MAX_RUN;
                                st_kvq_max_r <= 1'b1;
                            end else begin
                                ddr_wr_valid <= 1'b1;
                                state        <= S_KVQ_WR_SC;
                            end
                        end else begin
                            mul_sel_r     <= 2'd0;
                            mul_req_valid <= 1'b1;
                            state         <= S_KVQ_EL_RUN;
                        end
                    end
                end

                S_KVQ_WR_SC: begin
                    if (ddr_wr_valid && ddr_wr_ready) begin
                        ddr_wr_valid <= 1'b0;
                        if (kvh == kvh_last_w) begin
                            ddr_rd_start <= 1'b1;
                            state        <= S_SC_LOAD_REQ;
                        end else begin
                            state        <= S_KVQ_MAX_RUN;
                            st_kvq_max_r <= 1'b1;
                        end
                    end
                end

                // ---- Step 2a: Load cur_pos+1 scale beats for active kvh ----
                S_SC_LOAD_REQ: begin
                    if (ddr_rd_grant) begin
                        ddr_rd_start <= 1'b0;
                        ddr_rd_rdy_r <= 1'b1;
                        state        <= S_SC_LOAD_RD;
                    end
                end

                S_SC_LOAD_RD: begin
                    if (ddr_rd_valid && t_idx == cur_pos) begin
                        ddr_rd_rdy_r <= 1'b0;
                        ddr_rd_start <= 1'b1;
                        state        <= S_K_REQ;
                    end
                end

                // ---- Step 2b: Pass 1 - Single-Fetch 3x GQA Reuse K[0..pos] (scores all 3 Q heads per K beat!) ----
                S_K_REQ: begin
                    if (ddr_rd_grant) begin
                        ddr_rd_start <= 1'b0;
                        ddr_rd_rdy_r <= 1'b1;
                        state        <= S_K_WAIT_B;
                    end
                end

                S_K_WAIT_B: begin
                    if (ddr_rd_valid) begin
                        ddr_rd_rdy_r <= 1'b0;
                        state        <= S_K_MAC;
                    end
                end

                S_K_MAC: begin
                    if (k_sub_prelast && k_qsub_last) begin
                        ddr_rd_rdy_r <= (kv_b_idx != 2'd3) || (t_idx != cur_pos);
                    end
                    if (k_beat_done) begin
                        if (kv_b_idx == 2'd3 && t_idx == cur_pos) begin
                            ddr_rd_rdy_r <= 1'b0;
                            state        <= S_K_DRAIN;
                        end else begin
                            ddr_rd_rdy_r <= !ddr_rd_valid;
                            state        <= ddr_rd_valid ? S_K_MAC : S_K_WAIT_B;
                        end
                    end
                end

                S_K_DRAIN: begin
                    if (k_sc_wr_r && (k_wr_tidx_r == cur_pos) && (k_wr_qsub_r == 2'd2))
                        state <= S_EXP_RUN;
                end

                // ---- Step 2c: 1-Cycle/Pos Pipelined Softmax for q_sub = 0, 1, 2 ----
                S_EXP_RUN: begin
                    exp_v1 <= 1'b1;
                    if (t_idx == cur_pos)
                        state <= S_EXP_DRAIN;
                end

                S_EXP_DRAIN: begin
                    if (!exp_v1 && !exp_v2 && !exp_v3) begin
                        qdiv_inv20_r   <= 1'b1;
                        qdiv_req_valid <= 1'b1;
                        state          <= S_DIV_WAIT;
                    end
                end

                S_DIV_WAIT: begin
                    if (qdiv_resp_valid) begin
                        qdiv_req_valid <= 1'b0;
                        qdiv_inv20_r   <= 1'b0;
                        if (q_sub == 2'd2) begin
                            ddr_rd_start <= 1'b1;
                            state        <= S_V_REQ;
                        end else begin
                            state        <= S_EXP_RUN;
                        end
                    end
                end

                // ---- Step 2d: Pass 2 - Single-Fetch 3x GQA Reuse V[0..pos] (active-head sparse skip!) ----
                S_V_REQ: begin
                    if (ddr_rd_grant) begin
                        ddr_rd_start <= 1'b0;
                        v_act_mask   <= 3'b000;
                        wv_rd_wait_r <= 1'b0;
                        state        <= S_V_WV_MUL;
                    end
                end

                S_V_WV_MUL: begin
                    if (wv_rd_wait_r) begin
                        wv_rd_wait_r <= 1'b0;
                    end else if (v_wv_nz) begin
                        mul_sel_r     <= 2'd2;
                        mul_req_valid <= 1'b1;
                        state         <= S_V_WV_WT;
                    end else if (q_sub != 2'd2) begin
                        wv_rd_wait_r  <= 1'b1;
                    end else if (v_act_mask == 3'b000) begin
                        ddr_rd_rdy_r  <= 1'b1;
                        state         <= S_V_SKIP;
                    end else begin
                        ddr_rd_rdy_r  <= 1'b1;
                        state         <= S_V_WAIT_B;
                    end
                end

                S_V_WV_WT: begin
                    if (mul_resp_valid) begin
                        v_act_mask[q_sub] <= 1'b1;
                        if (q_sub == 2'd2) begin
                            ddr_rd_rdy_r <= 1'b1;
                            state        <= S_V_WAIT_B;
                        end else begin
                            state        <= S_V_WV_MUL;
                        end
                    end
                end

                S_V_SKIP: begin
                    if (ddr_rd_valid && kv_b_idx == 2'd3) begin
                        ddr_rd_rdy_r <= 1'b0;
                        if (t_idx == cur_pos) begin
                            mul_is_norm_r <= 1'b1;
                            mul_sel_r     <= 2'd3;
                            mul_req_valid <= 1'b1;
                            state         <= S_NORM_RUN;
                        end else begin
                            v_act_mask    <= 3'b000;
                            wv_rd_wait_r  <= 1'b0;
                            state         <= S_V_WV_MUL;
                        end
                    end
                end

                S_V_WAIT_B: begin
                    if (ddr_rd_valid) begin
                        ddr_rd_rdy_r <= 1'b0;
                        state        <= S_V_MAC;
                        st_v_mac_r   <= 1'b1;
                    end
                end

                S_V_MAC: begin
                    if (v_sub_prelast && !v_has_next_q) begin
                        ddr_rd_rdy_r <= (kv_b_idx != 2'd3);
                    end
                    if (v_beat_done) begin
                        if (kv_b_idx == 2'd3) begin
                            ddr_rd_rdy_r <= 1'b0;
                            state        <= S_V_DRAIN;
                            st_v_mac_r   <= 1'b0;
                        end else begin
                            ddr_rd_rdy_r <= !ddr_rd_valid;
                            state        <= ddr_rd_valid ? S_V_MAC : S_V_WAIT_B;
                            st_v_mac_r   <= ddr_rd_valid;
                        end
                    end
                end

                S_V_DRAIN: begin
                    if (drain_cnt == 2'd0) begin
                        if (t_idx == cur_pos) begin
                            mul_is_norm_r <= 1'b1;
                            mul_sel_r     <= 2'd3;
                            mul_req_valid <= 1'b1;
                            state         <= S_NORM_RUN;
                        end else begin
                            v_act_mask    <= 3'b000;
                            wv_rd_wait_r  <= 1'b0;
                            state         <= S_V_WV_MUL;
                        end
                    end
                end

                // ---- Step 2e: 1-op/cyc pipelined Normalize vacc[q_sub][0..63] * inv_sum[q_sub] -> q_even/q_odd ----
                S_NORM_RUN: begin
                    if (norm_fire && el_idx == 6'd63) begin
                        mul_req_valid <= 1'b0;
                        state         <= S_NORM_DRAIN;
                    end
                end

                S_NORM_DRAIN: begin
                    if (mul_resp_valid && pipe_wr_idx == 6'd63) begin
                        if (q_sub == 2'd2) begin
                            mul_is_norm_r <= 1'b0;
                            if (kvh == kvh_last_w) begin
                                out_is_err_r     <= 1'b0;
                                out_is_err_hdr_r <= 1'b0;
                                out_valid_r      <= 1'b1;
                                out_sealed_r     <= held_sealed;
                                state            <= S_EMIT_TOK;
                            end else begin
                                ddr_rd_start <= 1'b1;
                                state        <= S_SC_LOAD_REQ;
                            end
                        end else begin
                            mul_req_valid <= 1'b1;
                            state         <= S_NORM_RUN;
                        end
                    end
                end

                // 1.00 chunk/cyc burst emit directly from q_even / q_odd BSRAMs!
                S_EMIT_TOK: begin
                    if (emit_fire && emit_seq == emit_last_w) begin
                        out_valid_r  <= 1'b0;
                        out_sealed_r <= 1'b0;
                        state        <= S_IDLE;
                        in_ready_r   <= 1'b1;
                    end
                end

                S_ERR: begin
                    if (!out_valid_r) begin
                        out_is_err_r     <= 1'b1;
                        out_is_err_hdr_r <= 1'b1;
                        out_valid_r      <= 1'b1;
                        out_sealed_r     <= 1'b0;
                    end else if (out_ready) begin
                        out_valid_r  <= 1'b0;
                        out_sealed_r <= 1'b0;
                        state        <= S_IDLE;
                        in_ready_r   <= 1'b1;
                    end
                end

                default: begin
                    state      <= S_IDLE;
                    in_ready_r <= 1'b1;
                end
            endcase
        end
    end

endmodule
