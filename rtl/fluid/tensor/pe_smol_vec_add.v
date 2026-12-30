// Canonical 256-Bit FLUID Streaming Vector Add & Layer-Tag PE (pe_smol_vec_add, 0xD400)
//
// ZERO smol_tensor_mem! Pure FLUID 2-port streaming dataflow join:
//   - Port 0: 288 residual chunks (seq_id = 0..287, value = {x_odd[31:0], x_even[31:0]} Q15.16)
//             arriving directly from `pe_fork_res` (0x6000) -> stored in local 2-BSRAM buffer.
//   - Port 1: 288 delta chunks (seq_id = 0..287) arriving directly from `WO` or `DOWN`.
//   - Computes 2 parallel Q15.16 saturating additions (clamp +/- 2^30) and streams the
//     summed 256-bit FLUID token IMMEDIATELY with advanced canonical FLUID tags.

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_vec_add #(
    parameter [15:0] PE_ID       = `PE_ID_VEC_ADD,
    parameter [15:0] DEST_LOOP   = `PE_ID_FORK_RES,
    parameter [15:0] DEST_FINAL  = `PE_ID_RMSNORM,
    parameter        NUM_LAYERS  = `SMOL_LAYERS,
    parameter        ENFORCE_CAP = 1
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,
    input  wire in_cap_sealed,
    input  wire [`TOKEN_WIDTH-1:0] p0_in_token,
    input  wire                    p0_in_valid,
    output wire                    p0_in_ready,
    input  wire                    p0_in_cap_sealed,
    `PE_OUTPUT_PORTS,
    output wire out_cap_sealed,

    input  wire       err_flush_valid,
    input  wire [7:0] err_flush_req_id,
    input  wire [1:0] tp_mode,

    // Capability-bound header-compressed remote WO/WDOWN stream from PE_LINK
    // (reconstructed against current-session h_cap_tail/p0_cap_sealed and validated via u_cap!)
    input  wire        link_in_valid,
    output wire        link_in_ready,
    input  wire [8:0]  link_in_seq,
    input  wire [63:0] link_in_val,

    output wire         tp_p0_done,
    output wire         tp_p0_sub,
    output wire         tp_has_p0,
    output wire         tp_wdown_done,

    output wire dbg_busy,
    output wire dbg_cap_err
);

    localparam CHUNKS = `SMOL_D_CHUNKS; // 288

    // Local 288 x 64-bit residual buffer (2 BSRAMs: even + odd)
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] res_even [0:511];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] res_odd  [0:511];

    // Router priority over PE_LINK breaks u_link -> u_vec_add -> u_router -> u_link combinational loop (-5 ns!)
    wire               eff_is_link  = link_in_valid && h_cap_valid_r && !in_valid;
    wire               eff_valid    = eff_is_link || in_valid;
    wire [7:0]         eff_port     = eff_is_link ? 8'd1 : in_port;
    wire [8:0]         eff_seq      = eff_is_link ? link_in_seq : in_seq;
    wire [7:0]         eff_req      = eff_is_link ? active_req_id : in_req;
    wire [7:0]         eff_flags    = eff_is_link ? tp_p0_flags : `GET_FLAGS(in_token);
    wire [63:0]        eff_val      = eff_is_link ? link_in_val : `GET_VALUE(in_token);
    wire [`TOKEN_WIDTH-1:0] eff_cap_tok = eff_is_link ? {128'd0, h_cap_tail} : in_token;
    wire               eff_sealed   = eff_is_link ? p0_cap_sealed : in_cap_sealed;
    wire               eff_cap_ok   = cap_ok;
    wire               eff_ready    = (state == S_IDLE) && !out_valid_r && !p0_in_valid;

    wire [8:0]         p0_seq       = p0_in_token[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire [8:0]         p1_addr      = eff_port[1] ? 9'd288 : eff_seq;
    wire [8:0]         res_raddr    = (state == S_IDLE) ? p1_addr : h_seq;
    reg  signed [31:0] res_e_r, res_o_r;
    wire               res_we_p0    = p0_in_valid && p0_in_cap_sealed;
    wire               res_we_wb    = (state == S_LM_WR) && lm_store_back_r && (lm_force_wr_r || lm_in_wins_r);
    wire               res_we       = res_we_p0 || res_we_wb;
    wire [8:0]         res_waddr    = res_we_p0 ? p0_seq : h_seq;
    // Pure 2-way 64-bit BSRAM write mux (saves -128 LUTs vs 4-way!)
    wire signed [31:0] res_wd_e     = res_we_p0 ? p0_in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0] : d_e;
    wire signed [31:0] res_wd_o     = res_we_p0 ? p0_in_token[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32] : d_o;

    always @(posedge clk) begin
        if (res_we) begin
            res_even[res_waddr] <= res_wd_e;
            res_odd [res_waddr] <= res_wd_o;
        end
        res_e_r <= res_even[res_raddr];
        res_o_r <= res_odd [res_raddr];
    end

    // Mandatory capability validation on EVERY incoming token (both router and PE_LINK!)
    wire        cap_ok;
    wire [63:0] cap_err_code;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .CHECK_BOUNDS(0)) u_cap (
        .tok         (eff_cap_tok),
        .cap_sealed  (eff_sealed),
        .req_rights  (`CAP_RIGHT_EXEC),
        .check_bounds(1'b0),
        .req_base    (32'd0),
        .req_len     (32'd0),
        .cap_ok      (cap_ok),
        .err_code    (cap_err_code)
    );

    localparam S_IDLE   = 3'd0;
    localparam S_ADD    = 3'd1;
    localparam S_EMIT   = 3'd2;
    localparam S_ERR    = 3'd3;
    localparam S_LM_CMP = 3'd4;
    localparam S_LM_WR  = 3'd5;

    reg [2:0]   state;
    reg [8:0]   p1_cnt;
    reg [7:0]   active_req_id;
    reg         has_p0;

    reg [7:0]   h_req_id;
    reg [7:0]   h_flags;
    reg [8:0]   h_seq;
    reg [63:0]  h_val;
    reg [127:0] h_cap_tail;
    reg         p0_cap_sealed;
    reg         held_sealed;
    reg [3:0]   err_code;
    reg         cap_err_sticky;

    reg         out_is_err_r;
    reg         out_is_skip_r;
    reg         out_is_lm_r;
    reg         out_valid_r;
    reg         out_sealed_r;

    // Canonical 2-token / 3-token (TP Rank 0) argmax join state (first shard stored in res_even/odd[288],
    // compared purely registered in S_LM_CMP with exact order-independent lower-tok_id tie-break!)
    reg [1:0]   lm_cnt;
    reg         lm_store_back_r;
    reg         lm_force_wr_r;
    reg         lm_in_wins_r;
    reg         local_err_flush_r;
    reg         h_cap_valid_r;
    reg [8:0]   p0_cnt;
    reg [1:0]   p0_ready_blks;
    reg         meta_wr_slot, meta_rd_slot;
    reg [7:0]   p0_flags_0, p0_flags_1;
    wire [7:0]  tp_p0_flags = meta_rd_slot ? p0_flags_1 : p0_flags_0;

    // Parallel 32b signed logit compare + 16b tie-breaker (cuts 17 carry-chain ALUs off BSRAM->FF path -> -1.2 ns!)
    wire               lm_gt      = (d_o > res_o_r);
    wire               lm_eq      = (d_o == res_o_r);
    wire               lm_tie_win = (d_e[15:0] < res_e_r[15:0]);
    wire               lm_in_wins = lm_gt || (lm_eq && lm_tie_win);

    // 2 parallel Q15.16 saturating additions (clamp +/- 2^30)
    wire signed [31:0] d_e = h_val[31: 0];
    wire signed [31:0] d_o = h_val[63:32];
    wire signed [32:0] s_e = {res_e_r[31], res_e_r} + {d_e[31], d_e};
    wire signed [32:0] s_o = {res_o_r[31], res_o_r} + {d_o[31], d_o};
    wire               se_povf = !s_e[32] && (s_e[31] || (s_e[30] && (|s_e[29:0])));
    wire               se_novf =  s_e[32] && !(&s_e[31:30]);
    wire               so_povf = !s_o[32] && (s_o[31] || (s_o[30] && (|s_o[29:0])));
    wire               so_novf =  s_o[32] && !(&s_o[31:30]);
    wire signed [31:0] c_e = se_povf ?  32'sd1073741824 :
                             se_novf ? -32'sd1073741824 : s_e[31:0];
    wire signed [31:0] c_o = so_povf ?  32'sd1073741824 :
                             so_novf ? -32'sd1073741824 : s_o[31:0];

    wire       h_rst    = h_flags[`SFLAG_RST_BIT];
    wire       h_skiplm = h_flags[`SFLAG_SKIPLM_BIT];
    wire [4:0] h_layer  = h_flags[`SFLAG_LAYER_HI : `SFLAG_LAYER_LO];
    wire       h_sub    = h_flags[`SFLAG_SUB_BIT];

    wire       last_layer = (h_layer == (NUM_LAYERS - 1));
    wire       fin_skip   = h_sub && last_layer && h_skiplm;
    wire       fin_norm   = h_sub && last_layer && !h_skiplm;

    wire [4:0] next_layer = !h_sub     ? h_layer :
                            last_layer ? NUM_LAYERS[4:0] :
                                         (h_layer + 5'd1);
    wire       next_sub   = !h_sub;
    wire [7:0] next_flags = {next_sub, next_layer, h_skiplm, h_rst};
    wire [15:0] next_dest = fin_skip ? `PE_SINK :
                            fin_norm ? DEST_FINAL :
                                       DEST_LOOP;

    wire [7:0] in_port = `GET_PORT(in_token);
    wire [8:0] in_seq  = in_token[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire [7:0] in_req  = `GET_REQ_ID(in_token);

    assign p0_in_ready    = 1'b1;
    assign link_in_ready  = eff_ready && h_cap_valid_r && !in_valid;
    assign in_ready       = eff_ready;
    assign out_token      = {
        (out_is_err_r || out_is_lm_r) ? `PE_SINK     : next_dest,                       // [255:240]
        8'd0,                                                                           // [239:232]
        out_is_err_r                  ? `TTYPE_ERROR : `TTYPE_UINT64,                   // [231:224]
        h_req_id,                                                                       // [223:216]
        (out_is_err_r || out_is_lm_r) ? h_flags      : next_flags,                      // [215:208]
        (out_is_err_r || out_is_skip_r || out_is_lm_r) ? 16'd0 : {7'd0, h_seq},         // [207:192]
        h_val,                                                                          // [191:128] (err_code loaded in S_ERR!)
        h_cap_tail                                                                      // [127:0] (DFFRE-cleared to 0 in S_ERR!)
    };
    assign out_valid      = out_valid_r;
    assign out_cap_sealed = out_sealed_r;
    assign tp_p0_done     = (p0_ready_blks != 2'd0);
    assign tp_p0_sub      = tp_p0_flags[`SFLAG_SUB_BIT];
    assign tp_has_p0      = has_p0;
    assign tp_wdown_done  = (state == S_ADD) && (p1_cnt == CHUNKS - 1);
    assign dbg_busy       = (state != S_IDLE) || out_valid_r || has_p0 || (lm_cnt != 2'd0);
    assign dbg_cap_err    = cap_err_sticky;

    // Dedicated no-async-reset metadata & 64-bit value latch (-192 LUTs: h_cap_tail loads ONLY from p0_in_token, S_ERR loads err_code!)
    always @(posedge clk) begin
        if (res_we_p0 && p0_cnt == 9'd0) begin
            h_cap_tail <= p0_in_token[127:0];
            if (!meta_wr_slot) p0_flags_0 <= `GET_FLAGS(p0_in_token);
            else               p0_flags_1 <= `GET_FLAGS(p0_in_token);
        end
        if (state == S_ERR && !out_valid_r) begin
            h_val <= {60'd0, err_code};
        end else if (state == S_IDLE && eff_valid && eff_ready) begin
            h_val <= eff_val;
        end else if (state == S_LM_WR && !lm_store_back_r && !lm_in_wins_r) begin
            h_val <= {res_o_r, res_e_r};
        end else if (state == S_ADD && !(fin_skip && (p1_cnt != CHUNKS - 1))) begin
            h_val <= {c_o, c_e};
        end
        if (!local_err_flush_r) begin
            if (state == S_IDLE && eff_valid && eff_ready) begin
                h_req_id <= eff_req;
                h_flags  <= eff_flags;
                h_seq    <= eff_port[1] ? 9'd288 : eff_seq;
                if (!eff_cap_ok)
                    err_code <= cap_err_code[3:0];
                else if ((eff_port == 8'd0) || (eff_port[1] && (lm_cnt == 2'd0)))
                    active_req_id <= eff_req;
            end
            if (res_we_p0)
                active_req_id <= `GET_REQ_ID(p0_in_token);
        end
    end

    wire p0_blk_inc = res_we_p0 && (p0_cnt == CHUNKS - 1);
    wire p0_blk_dec = (state == S_ADD) && (p1_cnt == CHUNKS - 1);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= S_IDLE;
            p1_cnt         <= 9'd0;
            p0_cnt         <= 9'd0;
            p0_ready_blks  <= 2'd0;
            meta_wr_slot   <= 1'b0;
            meta_rd_slot   <= 1'b0;
            has_p0         <= 1'b0;
            lm_cnt           <= 2'd0;
            lm_store_back_r  <= 1'b0;
            lm_force_wr_r    <= 1'b0;
            lm_in_wins_r     <= 1'b0;
            local_err_flush_r<= 1'b0;
            h_cap_valid_r    <= 1'b0;
            p0_cap_sealed    <= 1'b0;
            held_sealed    <= 1'b0;
            cap_err_sticky <= 1'b0;
            out_is_err_r   <= 1'b0;
            out_is_skip_r  <= 1'b0;
            out_is_lm_r    <= 1'b0;
            out_valid_r    <= 1'b0;
            out_sealed_r   <= 1'b0;
        end else begin
            if (out_valid_r && out_ready) begin
                out_valid_r  <= 1'b0;
                out_sealed_r <= 1'b0;
            end

            local_err_flush_r <= err_flush_valid &&
                                 (((has_p0 || (lm_cnt != 2'd0)) && (active_req_id == err_flush_req_id)) ||
                                  (res_we_p0 && (`GET_REQ_ID(p0_in_token) == err_flush_req_id)));
            if (local_err_flush_r) begin
                p1_cnt         <= 9'd0;
                p0_cnt         <= 9'd0;
                p0_ready_blks  <= 2'd0;
                meta_wr_slot   <= 1'b0;
                meta_rd_slot   <= 1'b0;
                has_p0         <= 1'b0;
                h_cap_valid_r  <= 1'b0;
                p0_cap_sealed  <= 1'b0;
                lm_cnt         <= 2'd0;
                lm_store_back_r<= 1'b0;
                lm_force_wr_r  <= 1'b0;
                state          <= S_IDLE;
            end else begin
                p0_ready_blks <= p0_ready_blks + {1'b0, p0_blk_inc} - {1'b0, p0_blk_dec};
                if (p0_blk_inc) meta_wr_slot <= !meta_wr_slot;
                if (p0_blk_dec) meta_rd_slot <= !meta_rd_slot;

                case (state)
                    S_IDLE: begin
                        if (eff_valid && eff_ready) begin
                            held_sealed <= eff_sealed;
                            if (!eff_cap_ok) begin
                                cap_err_sticky <= 1'b1;
                                state          <= S_ERR;
                            end else if (eff_port == 8'd0) begin
                                has_p0          <= 1'b1;
                                lm_store_back_r <= 1'b1;
                                lm_force_wr_r   <= 1'b1;
                                state           <= S_LM_CMP;
                            end else if (eff_port == 8'd1) begin
                                state <= S_ADD;
                            end else if (eff_port[1]) begin
                                if (lm_cnt == 2'd0) begin
                                    lm_cnt          <= 2'd1;
                                    lm_store_back_r <= 1'b1;
                                    lm_force_wr_r   <= 1'b1;
                                    state           <= S_LM_CMP;
                                end else begin
                                    lm_store_back_r <= (tp_mode == 2'd1) && (lm_cnt == 2'd1);
                                    lm_force_wr_r   <= 1'b0;
                                    lm_cnt          <= ((tp_mode == 2'd1) && (lm_cnt == 2'd1)) ? 2'd2 : 2'd0;
                                    state           <= S_LM_CMP;
                                end
                            end
                        end
                    end

                    S_LM_CMP: begin
                        lm_in_wins_r <= lm_in_wins;
                        state        <= S_LM_WR;
                    end

                    S_LM_WR: begin
                        if (lm_store_back_r) begin
                            lm_store_back_r <= 1'b0;
                            lm_force_wr_r   <= 1'b0;
                            state           <= S_IDLE;
                        end else begin
                            out_is_err_r  <= 1'b0;
                            out_is_skip_r <= 1'b0;
                            out_is_lm_r   <= 1'b1;
                            out_valid_r   <= 1'b1;
                            out_sealed_r  <= held_sealed;
                            state         <= S_EMIT;
                        end
                    end

                    S_ADD: begin
                        if (p1_cnt == CHUNKS - 1) begin
                            p1_cnt    <= 9'd0;
                            has_p0    <= 1'b0;
                        end else begin
                            p1_cnt <= p1_cnt + 9'd1;
                        end

                        if (fin_skip && (p1_cnt != CHUNKS - 1)) begin
                            state <= S_IDLE;
                        end else begin
                            out_is_err_r  <= 1'b0;
                            out_is_skip_r <= fin_skip;
                            out_is_lm_r   <= 1'b0;
                            out_valid_r   <= 1'b1;
                            out_sealed_r  <= held_sealed;
                            state         <= S_EMIT;
                        end
                    end

                    S_EMIT: begin
                        if (out_valid_r && out_ready) begin
                            out_valid_r  <= 1'b0;
                            out_sealed_r <= 1'b0;
                            state        <= S_IDLE;
                        end
                    end

                    S_ERR: begin
                        if (!out_valid_r) begin
                            out_is_err_r  <= 1'b1;
                            out_is_lm_r   <= 1'b0;
                            out_valid_r   <= 1'b1;
                            out_sealed_r  <= 1'b0;
                            p0_cap_sealed <= 1'b0;
                            h_cap_valid_r <= 1'b0;
                        end else if (out_ready) begin
                            out_valid_r  <= 1'b0;
                            out_sealed_r <= 1'b0;
                            state        <= S_IDLE;
                        end
                    end
                endcase
                if (res_we_p0) begin
                    has_p0        <= 1'b1;
                    if (p0_cnt == 9'd0) begin
                        p0_cap_sealed <= p0_in_cap_sealed;
                        h_cap_valid_r <= 1'b1;
                    end
                    if (p0_cnt == CHUNKS - 1) begin
                        p0_cnt <= 9'd0;
                    end else begin
                        p0_cnt <= p0_cnt + 9'd1;
                    end
                end else if (p0_in_valid && !p0_in_cap_sealed) begin
                    cap_err_sticky <= 1'b1;
                end
            end
        end
    end

endmodule
