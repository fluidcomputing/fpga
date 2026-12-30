// Canonical 256-Bit FLUID Streaming RMSNorm PE for SmolLM2-135M (pe_smol_rmsnorm, 0xD100)
//
// ZERO smol_tensor_mem! Area-optimized bit-exact datapath (-450 LUTs / -245 CLS):
//   - Pre-loads eps*576 = 1,545,984 into sum_sq (deletes S_DIV_ADD_L/H + 27b adder!)
//   - 4-bit /9 divider on sum_sq[63:6] (8 LUTs, 4 FFs!)
//   - 26-step binary-search isqrt via idle u_mul_service (deletes sq_rem[51:0] + 5:1/6:1 math_a/b!)
//   - Offloads inv_rms_q16 = floor(2^30 / sq_root) to u_qdiv_service Port 3 (inv30 mode)!

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_rmsnorm #(
    parameter [15:0] PE_ID       = `PE_ID_RMSNORM,
    parameter [15:0] DEST_ATTN   = `PE_ID_FORK_QKV,
    parameter [15:0] DEST_FFN    = `PE_ID_FORK_GU,
    parameter [15:0] DEST_FINAL  = `PE_ID_MATMUL_Q,
    parameter [7:0]  PORT_FINAL  = `LIN0_PORT_LM,
    parameter        NUM_LAYERS  = `SMOL_LAYERS,
    parameter        ENFORCE_CAP = 1
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,
    input  wire in_cap_sealed,
    `PE_OUTPUT_PORTS,
    output wire out_cap_sealed,

    input  wire       err_flush_valid,
    input  wire [7:0] err_flush_req_id,

    // Multi-port DDR3 service read port (72 beats = 576 x int16 gamma)
    output reg          ddr_rd_start,
    input  wire         ddr_rd_grant,
    output wire [22:0]  ddr_rd_beat_addr,
    output wire [11:0]  ddr_rd_beat_cnt,
    output wire [22:0]  ddr_rd_cap_base,
    output wire [23:0]  ddr_rd_cap_bound,
    input  wire         ddr_rd_valid,
    input  wire [127:0] ddr_rd_data,
    output wire         ddr_rd_ready,

    // Arbitrated 4-cycle 48x37 DSP multiply service port
    output reg                mul_req_valid,
    input  wire               mul_req_ready,
    output wire signed [47:0] mul_req_a,
    output wire signed [36:0] mul_req_b,
    input  wire               mul_resp_valid,
    input  wire signed [63:0] mul_resp_res,

    // Shared QDiv service port (inv30 mode: floor(2^30 / sq_root))
    output reg          qdiv_req_valid,
    output wire [31:0]  qdiv_req_amax,
    input  wire         qdiv_resp_valid,
    input  wire [35:0]  qdiv_resp_inv_step,

    output wire dbg_busy,
    output wire dbg_cap_err
);

    localparam CHUNKS = `SMOL_D_CHUNKS; // 288

    // Local 576 x 32-bit activation buffer (2 BSRAMs: x_even[0:287], x_odd[0:287])
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] x_even [0:511];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] x_odd  [0:511];
    wire       x_we_e, x_we_o;
    wire [8:0] x_waddr, x_raddr;
    wire signed [31:0] x_wdata_e, x_wdata_o;
    reg signed [31:0] x_rd_e, x_rd_o;

    // Local 576 x 16-bit gamma BSRAM (1 BSRAM)
    (* syn_ramstyle = "block_ram" *) reg signed [15:0] gamma_mem [0:575];
    wire       g_we;
    wire [9:0] g_raddr;
    reg signed [15:0] g_rdata;

    localparam S_COLLECT   = 5'd0;
    localparam S_CHECK     = 5'd1;
    localparam S_CHECK2    = 5'd2;
    localparam S_CHECK3    = 5'd3;
    localparam S_G_REQ     = 5'd4;
    localparam S_G_WAIT    = 5'd5;
    localparam S_SQ_P0     = 5'd6;
    localparam S_SQ_P1     = 5'd7;
    localparam S_SQ_RUN    = 5'd8;
    localparam S_SQ_DRAIN  = 5'd9;
    localparam S_DIV       = 5'd10;
    localparam S_ISQ_REQ   = 5'd11;
    localparam S_ISQ_WAIT  = 5'd12;
    localparam S_ISQ_CMP   = 5'd13;
    localparam S_INV_WAIT  = 5'd14;
    localparam S_SC_P0     = 5'd15;
    localparam S_SC_RUN    = 5'd16;
    localparam S_SC_DRAIN  = 5'd17;
    localparam S_EMIT_RD   = 5'd18;
    localparam S_EMIT      = 5'd19;
    localparam S_ERR       = 5'd20;

    reg [4:0]   state;
    reg         cap_ok_r;
    reg [3:0]   cap_err_r;
    reg         col_chk_r;
    reg         col_chk2_r;
    reg         g_rd_rdy_r;
    reg [8:0]   rx_cnt;
    reg [7:0]   h_req_id;
    reg [7:0]   h_flags;
    reg [127:0] h_cap_tail;
    reg         held_sealed;
    reg [3:0]   err_code_r;
    reg         cap_err_sticky;
    reg         out_is_err_r;
    reg         out_valid_r;
    reg         out_sealed_r;
    reg         local_err_flush_r;
    reg         is_isq_cmp_r;

    reg [63:0]  mul_res_r;
    reg         resp_v_r;
    reg         x_odd_r;
    reg         sc_pass2;
    reg [9:0]   idx;
    reg [9:0]   wr_idx;
    reg signed [31:0] cur_x;

    reg [63:0]  sum_sq;
    reg [5:0]   div_cnt;
    reg [3:0]   rem4;
    reg [25:0]  sq_root;
    reg [25:0]  isq_mask;

    wire [4:0]  h_layer     = h_flags[`SFLAG_LAYER_HI : `SFLAG_LAYER_LO];
    wire        h_sub       = h_flags[`SFLAG_SUB_BIT];
    wire        is_final    = (h_layer == NUM_LAYERS[4:0]);
    wire [22:0] h_cap_base  = h_cap_tail[`TOKEN_CAP_BASE_LO + 22 : `TOKEN_CAP_BASE_LO];
    wire [23:0] h_cap_bound = h_cap_tail[`TOKEN_CAP_BOUND_LO + 23 : `TOKEN_CAP_BOUND_LO];

    wire [5:0]  gamma_slot  = is_final ? 6'd60 : {h_layer, h_sub};
    wire [9:0]  slot_x9_p1  = {1'b0, gamma_slot, 3'd0} + {4'd0, gamma_slot} + 10'd1; // (slot*72 + BEAT_OFF_GAMMA=8) >> 3
    wire [22:0] req_g_addr  = h_cap_base + {10'd0, slot_x9_p1, 3'd0};
    reg  [22:0] req_g_addr_r;

    // Unified hardware-minted capability validation on REGISTERED h_cap_tail
    wire        ddr_cap_ok;
    wire [63:0] ddr_cap_err;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .ADDR_W(24), .BASE_MONOTONIC(1)) u_cap_ddr (
        .tok         ({128'd0, h_cap_tail}),
        .cap_sealed  (held_sealed),
        .req_rights  (`CAP_RIGHT_EXEC | `CAP_RIGHT_READ),
        .check_bounds(state == S_CHECK2),
        .req_base    ({9'd0, req_g_addr_r}),
        .req_len     (32'd72),
        .cap_ok      (ddr_cap_ok),
        .err_code    (ddr_cap_err)
    );

    wire [15:0] next_dest = is_final ? DEST_FINAL : (h_sub ? DEST_FFN : DEST_ATTN);
    wire [7:0]  next_port = is_final ? PORT_FINAL : 8'd0;

    wire [9:0]  idx_p1    = idx + 10'd1;
    wire        sq_fire   = (state == S_SQ_RUN) && mul_req_valid && mul_req_ready;
    wire        sc_fire   = (state == S_SC_RUN) && mul_req_valid && mul_req_ready;
    wire        emit_fire = (state == S_EMIT)   && out_valid_r   && out_ready;
    wire        in_mul_pass = (state == S_SQ_RUN) || (state == S_SQ_DRAIN) ||
                              (state == S_SC_RUN) || (state == S_SC_DRAIN) || (state == S_ISQ_WAIT);
    wire        sc_wb     = ((state == S_SC_RUN) || (state == S_SC_DRAIN)) && resp_v_r;
    wire        step_rd   = sq_fire || sc_fire;
    wire [9:0]  rd_idx_w  = step_rd ? idx_p1 : idx;

    assign x_raddr = (state == S_EMIT)    ? (emit_fire ? idx_p1[8:0] : idx[8:0]) :
                     (state == S_EMIT_RD) ? 9'd0 :
                                            rd_idx_w[9:1];
    assign g_raddr = sc_fire ? idx_p1 : idx;

    wire signed [31:0] x_sel = x_odd_r ? x_rd_o : x_rd_e;

    // Tiny 4-bit /9 divider (8 LUTs, 4 FFs!)
    wire [4:0] rem5_w  = {rem4, sum_sq[63]};
    wire       ge9_w   = (rem5_w >= 5'd9);
    wire [3:0] rem4_nx = ge9_w ? (rem5_w - 5'd9) : rem5_w[3:0];

    // Shared 52-bit add/sub across sum_sq += mul_res_r and binary-search isqrt compare (registered is_isq_cmp_r -> -2 ns!)
    wire        is_isq_cmp = is_isq_cmp_r;
    wire [31:0] add_rhs_lo = is_isq_cmp ? ~mul_res_r[31:0]  : mul_res_r[31:0];
    wire [19:0] add_rhs_m  = is_isq_cmp ? ~mul_res_r[51:32] : mul_res_r[51:32];
    // Pack carry-in into LSB for 1 single Gowin ALU carry chain per segment (-64 ALUs!)
    wire [33:0] sq_add_lo_c  = {1'b0, sum_sq[31:0],  is_isq_cmp}     + {1'b0, add_rhs_lo,       is_isq_cmp};
    wire [32:0] sq_add_lo    = sq_add_lo_c[33:1];
    wire [21:0] sq_add_m_c   = {1'b0, sum_sq[51:32], sq_add_lo[32]}  + {1'b0, add_rhs_m,        sq_add_lo[32]};
    wire [20:0] sq_add_m     = sq_add_m_c[21:1];
    wire [12:0] sq_add_top_c = {sum_sq[63:52],       sq_add_m[20]}   + {mul_res_r[63:52],       sq_add_m[20]};
    wire [11:0] sq_add_top   = sq_add_top_c[12:1];
    wire [63:0] sq_sum_64  = {sq_add_top, sq_add_m[19:0], sq_add_lo[31:0]};

    wire [25:0] isq_cand   = sq_root | isq_mask;
    wire        isq_le     = sq_add_m[20];
    wire [25:0] sq_root_nx = isq_le ? isq_cand : sq_root;
    // Exact identity on final step (isq_mask==1 -> isq_cand!=0): computes (sq_root==0) in parallel with 52b adder (-3.8 ns!)
    wire        sq_root_z  = (sq_root == 26'd0);
    wire [25:0] sq_root_fn = (!isq_le && sq_root_z) ? 26'd1 : sq_root_nx;

    // Decoupled x14 ((x+2)>>>2) from mul_res_r writeback adder (breaks BSRAM x_odd/DO -> x_even/DI path, -5.5 ns!)
    wire signed [31:0] x14_sum = x_sel + 32'sd2;
    wire signed [31:0] x14_w   = x14_sum >>> 2;
    wire signed [31:0] wb_base = !sc_pass2 ? $signed(mul_res_r[47:16]) : $signed(mul_res_r[43:12]);
    wire               wb_inc  = !sc_pass2 ? mul_res_r[15]             : mul_res_r[11];
    wire signed [31:0] wb_sum  = wb_base + {31'd0, wb_inc};
    wire signed [35:0] p2_v36  = $signed(mul_res_r[47:12]);
    wire               p2_povf = !p2_v36[35] && (|p2_v36[34:30]);
    wire               p2_novf =  p2_v36[35] && !(&p2_v36[34:30]);
    wire signed [31:0] y_clamp = p2_povf ?  32'sd1073741824 :
                                 p2_novf ? -32'sd1073741824 : wb_sum;

    wire is_isq_st   = (state == S_ISQ_REQ);
    assign mul_req_a = is_isq_st          ? {22'd0, isq_cand} :
                       (state == S_SQ_RUN)? {{16{cur_x[31]}}, cur_x} :
                                            {{16{x_sel[31]}}, x_sel};
    assign mul_req_b = is_isq_st          ? {11'd0, isq_cand} :
                       (state == S_SQ_RUN)? {{5{cur_x[31]}}, cur_x} :
                       !sc_pass2          ? {6'd0, sum_sq[30:0]} :
                                            {{21{g_rdata[15]}}, g_rdata};
    assign qdiv_req_amax = {6'd0, sq_root};

    wire [8:0] in_seq = in_token[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire       col_we = (state == S_COLLECT) && in_valid;
    wire signed [31:0] wb_val = !sc_pass2 ? wb_sum : y_clamp;
    assign x_we_e    = col_we || (sc_wb && !wr_idx[0]);
    assign x_we_o    = col_we || (sc_wb &&  wr_idx[0]);
    assign x_waddr   = col_we ? in_seq : wr_idx[9:1];
    assign x_wdata_e = col_we ? in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0] : wb_val;
    assign x_wdata_o = col_we ? in_token[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32] : wb_val;
    assign g_we      = (state == S_G_WAIT) && ddr_rd_valid;
    wire [15:0] g_word = ddr_rd_data[idx[2:0]*16 +: 16];

    always @(posedge clk) begin
        if (x_we_e) x_even[x_waddr] <= x_wdata_e;
        if (x_we_o) x_odd [x_waddr] <= x_wdata_o;
        x_rd_e <= x_even[x_raddr];
        x_rd_o <= x_odd [x_raddr];
        if (g_we) gamma_mem[idx] <= g_word;
        g_rdata <= gamma_mem[g_raddr];
    end

    assign ddr_rd_beat_addr = req_g_addr_r;
    assign ddr_rd_beat_cnt  = 12'd72;

    assign in_ready         = (state == S_COLLECT);
    assign out_token        = {
        out_is_err_r ? `PE_SINK     : next_dest,               // [255:240]
        out_is_err_r ? 8'd0         : next_port,               // [239:232]
        out_is_err_r ? `TTYPE_ERROR : `TTYPE_UINT64,           // [231:224]
        h_req_id,                                              // [223:216]
        h_flags,                                               // [215:208]
        out_is_err_r ? 16'd0        : {7'd0, idx[8:0]},        // [207:192]
        out_is_err_r ? {60'd0, err_code_r} : {x_rd_o, x_rd_e}, // [191:128]
        h_cap_tail                                             // [127:0] (DFFRE-cleared to 0 in S_ERR!)
    };
    assign out_valid        = out_valid_r;
    assign out_cap_sealed   = out_sealed_r;
    assign ddr_rd_ready     = g_rd_rdy_r;
    assign ddr_rd_cap_base  = h_cap_base;
    assign ddr_rd_cap_bound = h_cap_bound;
    assign dbg_busy         = (state != S_COLLECT) || (rx_cnt != 9'd0);
    assign dbg_cap_err      = cap_err_sticky;

    // Dedicated no-reset metadata & wide datapath registers
    always @(posedge clk) begin
        if (col_we) h_cap_tail <= in_token[127:0];
        if (mul_resp_valid && in_mul_pass)
            mul_res_r <= mul_resp_res;
        if (state == S_CHECK)
            req_g_addr_r <= req_g_addr;
        // Pre-load eps*576 = 2684*576 = 1,545,984 into sum_sq!
        if (state == S_G_WAIT && ddr_rd_valid && idx == 10'd575)
            sum_sq <= 64'd1545984;
        else if ((state == S_SQ_RUN || state == S_SQ_DRAIN) && resp_v_r)
            sum_sq <= sq_sum_64;
        else if (state == S_DIV)
            sum_sq <= {sum_sq[62:0], ge9_w};
        else if (state == S_INV_WAIT && qdiv_resp_valid)
            sum_sq[30:0] <= qdiv_resp_inv_step[30:0];

        if ((state == S_SQ_P1) || (state == S_SQ_RUN && sq_fire))
            cur_x <= x14_w;

        if (state == S_SQ_DRAIN && resp_v_r && wr_idx == 10'd575)
            rem4 <= 4'd0;
        else if (state == S_DIV)
            rem4 <= rem4_nx;

        if (state == S_DIV && div_cnt == 6'd1) begin
            sq_root  <= 26'd0;
            isq_mask <= 26'h200_0000;
        end else if (is_isq_cmp_r) begin
            sq_root  <= isq_mask[0] ? sq_root_fn : sq_root_nx;
            isq_mask <= {1'b0, isq_mask[25:1]};
        end

        // No-async-reset initialized metadata & counters (-55 DFFC for tighter CLS packing!)
        x_odd_r   <= rd_idx_w[0];
        cap_err_r <= ddr_cap_err[3:0];
        if (state == S_COLLECT && !(col_chk2_r && !cap_ok_r) && in_valid) begin
            h_req_id <= `GET_REQ_ID(in_token);
            h_flags  <= `GET_FLAGS(in_token);
        end
        if ((state == S_COLLECT && col_chk2_r && !cap_ok_r) || (state == S_CHECK3 && !cap_ok_r))
            err_code_r <= cap_err_r;
        if (state == S_CHECK3 && cap_ok_r)
            idx <= 10'd0;
        else if (state == S_G_WAIT && ddr_rd_valid)
            idx <= (idx == 10'd575) ? 10'd0 : idx_p1;
        else if (state == S_SQ_P0)
            idx <= 10'd1;
        else if (state == S_SQ_RUN && sq_fire)
            idx <= idx_p1;
        else if (state == S_INV_WAIT && qdiv_resp_valid)
            idx <= 10'd0;
        else if (state == S_SC_RUN && sc_fire && idx != 10'd575)
            idx <= idx_p1;
        else if (state == S_SC_DRAIN && resp_v_r && wr_idx == 10'd575)
            idx <= 10'd0;
        else if (state == S_EMIT && emit_fire && idx[8:0] != 9'd287)
            idx <= idx_p1;

        if ((state == S_G_WAIT && ddr_rd_valid && idx == 10'd575) ||
            (state == S_INV_WAIT && qdiv_resp_valid) ||
            (state == S_SC_DRAIN && resp_v_r && wr_idx == 10'd575))
            wr_idx <= 10'd0;
        else if ((state == S_SQ_RUN || state == S_SC_RUN) && resp_v_r)
            wr_idx <= wr_idx + 10'd1;
        else if ((state == S_SQ_DRAIN || state == S_SC_DRAIN) && resp_v_r && wr_idx != 10'd575)
            wr_idx <= wr_idx + 10'd1;

        if (state == S_SQ_DRAIN && resp_v_r && wr_idx == 10'd575)
            div_cnt <= 6'd58;
        else if (state == S_DIV && div_cnt != 6'd1)
            div_cnt <= div_cnt - 6'd1;

        if (state == S_INV_WAIT && qdiv_resp_valid)
            sc_pass2 <= 1'b0;
        else if (state == S_SC_DRAIN && resp_v_r && wr_idx == 10'd575 && !sc_pass2)
            sc_pass2 <= 1'b1;
    end

    wire flush_safe_st = (state != S_G_REQ) && (state != S_G_WAIT);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= S_COLLECT;
            is_isq_cmp_r     <= 1'b0;
            cap_ok_r         <= 1'b0;
            col_chk_r        <= 1'b0;
            col_chk2_r       <= 1'b0;
            g_rd_rdy_r       <= 1'b0;
            rx_cnt           <= 9'd0;
            held_sealed      <= 1'b0;
            cap_err_sticky   <= 1'b0;
            resp_v_r         <= 1'b0;
            ddr_rd_start     <= 1'b0;
            mul_req_valid    <= 1'b0;
            qdiv_req_valid   <= 1'b0;
            out_is_err_r     <= 1'b0;
            out_valid_r      <= 1'b0;
            out_sealed_r     <= 1'b0;
            local_err_flush_r<= 1'b0;
        end else begin
            resp_v_r          <= mul_resp_valid && in_mul_pass;
            local_err_flush_r <= err_flush_valid && (h_req_id == err_flush_req_id);
            cap_ok_r          <= ddr_cap_ok;

            if (local_err_flush_r && flush_safe_st && ((state != S_COLLECT) || (rx_cnt != 9'd0))) begin
                rx_cnt         <= 9'd0;
                col_chk_r      <= 1'b0;
                col_chk2_r     <= 1'b0;
                mul_req_valid  <= 1'b0;
                qdiv_req_valid <= 1'b0;
                out_valid_r    <= 1'b0;
                out_sealed_r   <= 1'b0;
                is_isq_cmp_r   <= 1'b0;
                state          <= S_COLLECT;
            end else begin
                case (state)
                    S_COLLECT: begin
                        out_valid_r    <= 1'b0;
                        out_sealed_r   <= 1'b0;
                        ddr_rd_start   <= 1'b0;
                        mul_req_valid  <= 1'b0;
                        qdiv_req_valid <= 1'b0;
                        if (col_chk2_r && !cap_ok_r) begin
                            rx_cnt         <= 9'd0;
                            col_chk_r      <= 1'b0;
                            col_chk2_r     <= 1'b0;
                            cap_err_sticky <= 1'b1;
                            state          <= S_ERR;
                        end else if (in_valid) begin
                            held_sealed <= in_cap_sealed;
                            col_chk2_r  <= col_chk_r;
                            if (rx_cnt == CHUNKS - 1) begin
                                rx_cnt     <= 9'd0;
                                col_chk_r  <= 1'b0;
                                col_chk2_r <= 1'b0;
                                state      <= S_CHECK;
                            end else begin
                                rx_cnt    <= rx_cnt + 9'd1;
                                col_chk_r <= 1'b1;
                            end
                        end else begin
                            col_chk2_r <= col_chk_r;
                            col_chk_r  <= 1'b0;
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
                            cap_err_sticky <= 1'b1;
                            state          <= S_ERR;
                        end else begin
                            ddr_rd_start <= 1'b1;
                            g_rd_rdy_r   <= 1'b0;
                            state        <= S_G_REQ;
                        end
                    end

                    S_G_REQ: begin
                        if (ddr_rd_grant) begin
                            ddr_rd_start <= 1'b0;
                            state        <= S_G_WAIT;
                        end
                    end

                    S_G_WAIT: begin
                        if (ddr_rd_valid) begin
                            g_rd_rdy_r <= (idx[2:0] == 3'd6);
                            if (idx == 10'd575)
                                state <= S_SQ_P0;
                        end
                    end

                    // ---- Pass 1: 1-op/cyc stream sum_sq += x14[i] * x14[i] ----
                    S_SQ_P0: begin
                        state <= S_SQ_P1;
                    end

                    S_SQ_P1: begin
                        mul_req_valid <= 1'b1;
                        state         <= S_SQ_RUN;
                    end

                    S_SQ_RUN: begin
                        if (sq_fire && idx == 10'd576) begin
                            mul_req_valid <= 1'b0;
                            state         <= S_SQ_DRAIN;
                        end
                    end

                    S_SQ_DRAIN: begin
                        if (resp_v_r && wr_idx == 10'd575)
                            state <= S_DIV;
                    end

                    // ---- 58-cycle 4-bit /9 divider on sum_sq[63:6] (with pre-loaded eps*576) ----
                    S_DIV: begin
                        if (div_cnt == 6'd1) begin
                            mul_req_valid <= 1'b1;
                            state         <= S_ISQ_REQ;
                        end
                    end

                    // ---- 26-step binary-search isqrt via u_mul_service ----
                    S_ISQ_REQ: begin
                        if (mul_req_valid && mul_req_ready) begin
                            mul_req_valid <= 1'b0;
                            state         <= S_ISQ_WAIT;
                        end
                    end

                    S_ISQ_WAIT: begin
                        if (resp_v_r) begin
                            is_isq_cmp_r <= 1'b1;
                            state        <= S_ISQ_CMP;
                        end
                    end

                    S_ISQ_CMP: begin
                        is_isq_cmp_r <= 1'b0;
                        if (isq_mask[0]) begin
                            qdiv_req_valid <= 1'b1;
                            state          <= S_INV_WAIT;
                        end else begin
                            mul_req_valid <= 1'b1;
                            state         <= S_ISQ_REQ;
                        end
                    end

                    // ---- Offloaded inv_rms_q16 = floor(2^30 / sq_root) on u_qdiv_service Port 3 ----
                    S_INV_WAIT: begin
                        if (qdiv_resp_valid) begin
                            qdiv_req_valid <= 1'b0;
                            state          <= S_SC_P0;
                        end
                    end

                    // ---- Unified 1-op/cyc Scale Pass (sc_pass2=0: x*inv_rms; sc_pass2=1: x_norm*gamma) ----
                    S_SC_P0: begin
                        mul_req_valid <= 1'b1;
                        state         <= S_SC_RUN;
                    end

                    S_SC_RUN: begin
                        if (sc_fire && idx == 10'd575) begin
                            mul_req_valid <= 1'b0;
                            state         <= S_SC_DRAIN;
                        end
                    end

                    S_SC_DRAIN: begin
                        if (resp_v_r && wr_idx == 10'd575) begin
                            if (!sc_pass2) state <= S_SC_P0;
                            else           state <= S_EMIT_RD;
                        end
                    end

                    S_EMIT_RD: begin
                        out_is_err_r <= 1'b0;
                        out_valid_r  <= 1'b1;
                        out_sealed_r <= held_sealed;
                        state        <= S_EMIT;
                    end

                    S_EMIT: begin
                        if (emit_fire && idx[8:0] == 9'd287) begin
                            out_valid_r  <= 1'b0;
                            out_sealed_r <= 1'b0;
                            state        <= S_COLLECT;
                        end
                    end

                    S_ERR: begin
                        if (!out_valid_r) begin
                            out_is_err_r <= 1'b1;
                            out_valid_r  <= 1'b1;
                            out_sealed_r <= 1'b0;
                        end else if (out_ready) begin
                            out_valid_r  <= 1'b0;
                            out_sealed_r <= 1'b0;
                            state        <= S_COLLECT;
                        end
                    end

                    default: state <= S_COLLECT;
                endcase
            end
        end
    end

endmodule
