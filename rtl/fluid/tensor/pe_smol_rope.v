// Canonical 256-Bit FLUID Streaming RoPE PE for SmolLM2-135M (pe_smol_rope, 0xD600)
//
// ZERO smol_tensor_mem!
//   - Port 0: Q chunks (`seq_id = 0..287`, 9 heads x 32 chunks/head) from `pe_smol_linear_0`
//   - Port 1: K chunks (`seq_id = 0..95`,  3 heads x 32 chunks/head) from `pe_smol_linear_1`
//   - Accepts interleaved Q and K chunks in ANY order from parallel linear PEs!
//   - Uses 2 compact BSRAMs (`qk_even[0:31]`, `qk_odd[0:31]`) for half-head buffering
//     (saves 32 SSRAMs vs distributed RAM!).
//   - Enforces hardware-minted capability (`fluid_cap_check` + exact 8-beat RoPE DDR3 bounds)!

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_rope #(
    parameter [15:0] PE_ID       = `PE_ID_ROPE,
    parameter [15:0] OUT_DEST    = `PE_ID_ATTN_KV,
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
    input  wire [1:0] tp_mode,

    // Multi-port DDR3 service read port (8 beats = 32 x {sin16, cos16})
    output reg          ddr_rd_start,
    input  wire         ddr_rd_grant,
    output wire [22:0]  ddr_rd_beat_addr,
    output wire [11:0]  ddr_rd_beat_cnt,
    output wire [22:0]  ddr_rd_cap_base,
    output wire [23:0]  ddr_rd_cap_bound,
    input  wire         ddr_rd_valid,
    input  wire [127:0] ddr_rd_data,
    output wire         ddr_rd_ready,

    // Arbitrated 5-cycle 48x37 DSP multiply service port
    output reg                mul_req_valid,
    input  wire               mul_req_ready,
    output wire signed [47:0] mul_req_a,
    output wire signed [36:0] mul_req_b,
    input  wire               mul_resp_valid,
    input  wire signed [63:0] mul_resp_res,

    output wire dbg_busy,
    output wire dbg_cap_err
);

    // Compact 2-BSRAM RoPE storage (cs_pos_mem + qk_mem -> deletes cs_word[31:0] & keeps 42/46 total BSRAMs!)
    (* syn_ramstyle = "block_ram" *) reg [31:0] cs_pos_mem [0:63]; // [0:31]=cs_mem, [32:63]=layer_pos
    (* syn_ramstyle = "block_ram" *) reg [31:0] qk_mem     [0:63]; // [0:31]=qk_even, [32:63]=qk_odd
`ifndef SYNTHESIS
    integer li;
    initial begin
        for (li = 32; li < 64; li = li + 1)
            cs_pos_mem[li] = 32'd0;
    end
`endif

    localparam S_IDLE    = 4'd0;
    localparam S_CS_REQ  = 4'd1;
    localparam S_CS_WAIT = 4'd2;
    localparam S_ROT_L0  = 4'd3;
    localparam S_MUL     = 4'd4;
    localparam S_ROT_RD  = 4'd5;
    localparam S_EMIT0   = 4'd6;
    localparam S_EMIT1   = 4'd7;
    localparam S_ERR     = 4'd8;
    localparam S_CHECK   = 4'd9;
    localparam S_CHECK2  = 4'd10;
    localparam S_MUL_ADD = 4'd11;
    localparam S_WR_ODD  = 4'd12;
    localparam S_CHECK3  = 4'd13;

    reg [3:0]   state;
    reg         h_cap_ok_r;
    reg         local_err_flush_r;
    // Compact lossless held metadata (144b instead of 2 x 256b!)
    reg [7:0]   h_req_id;
    reg [7:0]   h_flags;
    reg [127:0] h_cap_tail;
    reg         held_sealed;
    reg [3:0]   err_code_r;
    reg         cap_err_sticky;

    reg         out_is_err_r;
    reg         out_valid_r;
    reg         out_sealed_r;

    reg        cs_loaded;
    reg        pos_we_r;
    reg [4:0]  cs_layer;
    reg [8:0]  cur_pos;
    reg [7:0]  pair_done_cnt; // 0..191 (144 Q pairs + 48 K pairs -> -8 FFs, -35 LUTs!)
    reg [7:0]  active_req_id;

    reg [4:0]   cs_idx;
    reg [47:0]  mul_res_r;

    // Rotation work registers (drives mul directly from stable BSRAM outputs + half1_pair -> -98 FFs, -100 LUTs!)
    reg        cur_port;
    reg        rot_lane;
    reg [8:0]  cur_seq;
    reg [63:0] half1_pair;
    reg [1:0]  mul_rcv;
    reg signed [47:0] p_prev;
    reg signed [31:0] y0_e, y1_e, y0_cur;

    // Capability validation on REGISTERED token in S_CHECK (breaks 17.6ns router->u_cap path & shares h_rope_adr!)
    wire [4:0]  h_layer    = h_flags[`SFLAG_LAYER_HI : `SFLAG_LAYER_LO];
    wire        h_rst      = h_flags[`SFLAG_RST_BIT];
    wire [8:0]  h_pos      = h_rst ? 9'd0 : cs_pos_rdata[8:0];
    wire [22:0] h_cap_base = h_cap_tail[`TOKEN_CAP_BASE_LO + 22 : `TOKEN_CAP_BASE_LO];
    wire [9:0]  rope_off_s = 10'd550 + {1'b0, h_pos}; // (BEAT_OFF_ROPE=4400 + h_pos*8) >> 3 (-13 ALUs!)
    wire [22:0] h_rope_adr = h_cap_base + {10'd0, rope_off_s, 3'd0};
    reg  [22:0] h_rope_adr_r;

    wire        h_cap_ok;
    wire [63:0] h_cap_err;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .ADDR_W(24), .BASE_MONOTONIC(1)) u_cap (
        .tok         ({128'd0, h_cap_tail}),
        .cap_sealed  (held_sealed),
        .req_rights  (`CAP_RIGHT_EXEC | `CAP_RIGHT_READ),
        .check_bounds(1'b1),
        .req_base    ({9'd0, h_rope_adr_r}),
        .req_len     (32'd8),
        .cap_ok      (h_cap_ok),
        .err_code    (h_cap_err)
    );

    wire [7:0]  in_port    = `GET_PORT(in_token);
    wire [8:0]  in_seq     = in_token[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire        cs_pos_we  = ((state == S_CS_WAIT) && ddr_rd_valid) || pos_we_r;
    wire [5:0]  cs_pos_wa  = pos_we_r ? {1'b1, cs_layer} : {1'b0, cs_idx};
    wire [31:0] cs_word_in = ddr_rd_data[cs_idx[1:0]*32 +: 32];
    wire [31:0] cs_pos_wd  = pos_we_r ? {23'd0, (cur_pos == 9'd511) ? 9'd0 : (cur_pos + 9'd1)} : cs_word_in;
    wire [5:0]  cs_pos_ra  = (state == S_IDLE)
                             ? {1'b1, in_token[`TOKEN_FLAGS_LO + `SFLAG_LAYER_HI : `TOKEN_FLAGS_LO + `SFLAG_LAYER_LO]}
                             : {1'b0, cur_seq[3:0], rot_lane};
    wire        qk_we      = ((state == S_CHECK3) && h_cap_ok_r && !cur_seq[4]) || (state == S_WR_ODD);
    wire [5:0]  qk_waddr   = {(state == S_WR_ODD), cur_port, cur_seq[3:0]};
    wire [31:0] qk_wdata   = (state == S_WR_ODD) ? half1_pair[63:32] : half1_pair[31:0];
    wire [5:0]  qk_raddr   = {rot_lane, cur_port, cur_seq[3:0]};
    reg  [31:0] cs_pos_rdata;
    reg  [31:0] qk_rdata;

    always @(posedge clk) begin
        if (cs_pos_we) cs_pos_mem[cs_pos_wa] <= cs_pos_wd;
        if (qk_we)     qk_mem    [qk_waddr]  <= qk_wdata;
        cs_pos_rdata <= cs_pos_mem[cs_pos_ra];
        qk_rdata     <= qk_mem    [qk_raddr];
    end

    // Shared single 24+24 hardware-ALU add/sub on local mul_res_r[47:0]; +8192 rounding pre-added into p_prev!
    // Packing carry-in into LSB forces a single fast ALU carry chain (eliminates 10-level LUT ripple!).
    wire        do_sub   = (mul_rcv == 2'd1);
    wire [47:0] op_b     = do_sub ? ~mul_res_r : mul_res_r;
    wire [25:0] ya_lo_c  = {1'b0, p_prev[23:0], do_sub} + {1'b0, op_b[23:0], do_sub};
    wire [24:0] ya_lo    = ya_lo_c[25:1];
    wire [24:0] ya_hi_c  = {p_prev[47:24], ya_lo[24]} + {op_b[47:24], ya_lo[24]};
    wire [23:0] ya_hi    = ya_hi_c[24:1];
    wire [47:0] ya_res   = {ya_hi, ya_lo[23:0]};
    wire signed [31:0] y_rnd = $signed(ya_res[45:14]);

    wire signed [31:0] x0_w = $signed(qk_rdata);
    wire signed [31:0] x1_w = rot_lane ? $signed(half1_pair[63:32]) : $signed(half1_pair[31:0]);
    wire signed [15:0] c_w  = $signed(cs_pos_rdata[15:0]);
    wire signed [15:0] s_w  = $signed(cs_pos_rdata[31:16]);
    assign mul_req_a = (mul_rcv == 2'd0 || mul_rcv == 2'd3) ? {{16{x0_w[31]}}, x0_w} : {{16{x1_w[31]}}, x1_w};
    assign mul_req_b = (mul_rcv == 2'd0 || mul_rcv == 2'd2) ? {{21{c_w[15]}}, c_w}   : {{21{s_w[15]}}, s_w};

    wire [8:0]  emit_seq_w = {cur_seq[8:5], (state == S_EMIT1), cur_seq[3:0]};
    wire [63:0] emit_val_w = (state == S_EMIT1) ? {p_prev[31:0], y1_e} : {y0_cur, y0_e};

    assign in_ready         = (state == S_IDLE) && !out_valid_r && !pos_we_r;
    // Note: dir_err_tok in fluid_smol_fabric stamps PE_SINK/port0/seq0/value[63:4]=0/cap=0 whenever TTYPE_ERROR!
    assign out_token        = {
        OUT_DEST,                                       // [255:240]
        {7'd0, cur_port},                               // [239:232]
        out_is_err_r ? `TTYPE_ERROR : `TTYPE_UINT64,    // [231:224]
        h_req_id,                                       // [223:216]
        h_flags,                                        // [215:208]
        {7'd0, emit_seq_w},                             // [207:192]
        {emit_val_w[63:4], out_is_err_r ? err_code_r : emit_val_w[3:0]}, // [191:128]
        h_cap_tail                                      // [127:0] (zeroed by dir_err_tok on TTYPE_ERROR!)
    };
    assign out_valid        = out_valid_r;
    assign out_cap_sealed   = out_sealed_r;
    assign ddr_rd_ready     = (state == S_CS_WAIT) && (cs_idx[1:0] == 2'd3);
    assign ddr_rd_beat_addr = h_rope_adr_r;
    assign ddr_rd_beat_cnt  = 12'd8;
    assign ddr_rd_cap_base  = h_cap_tail[`TOKEN_CAP_BASE_LO + 22 : `TOKEN_CAP_BASE_LO];
    assign ddr_rd_cap_bound = h_cap_tail[`TOKEN_CAP_BOUND_LO + 23 : `TOKEN_CAP_BOUND_LO];
    assign dbg_busy         = (state != S_IDLE) || out_valid_r || cs_loaded;
    assign dbg_cap_err      = cap_err_sticky;

    // Dedicated no-reset metadata, counters & datapath latches (-268 async-reset loads for CLS packing!)
    always @(posedge clk) begin
        if (state == S_IDLE && in_valid && in_ready) begin
            h_cap_tail <= in_token[127:0];
            half1_pair <= `GET_VALUE(in_token);
        end
        if (state == S_MUL && mul_resp_valid) begin
            mul_res_r <= mul_resp_res[47:0];
            if (mul_rcv == 2'd0 || mul_rcv == 2'd2)
                p_prev <= {mul_resp_res[47:13] + 35'd1, mul_resp_res[12:0]};
        end
        if (state == S_MUL_ADD) begin
            if (mul_rcv == 2'd1) begin
                y0_cur <= y_rnd;
            end else if (!rot_lane) begin
                y0_e <= y0_cur;
                y1_e <= y_rnd;
            end else begin
                p_prev[31:0] <= y_rnd;
            end
        end

        if (state == S_IDLE && in_valid && in_ready) begin
            h_req_id <= `GET_REQ_ID(in_token);
            h_flags  <= `GET_FLAGS(in_token);
            cur_port <= in_port[0];
            cur_seq  <= in_seq;
        end
        if (state == S_CHECK) begin
            h_rope_adr_r <= h_rope_adr;
            if (!cs_loaded) begin
                cs_layer      <= h_layer;
                cur_pos       <= h_pos;
                active_req_id <= h_req_id;
            end
        end
        if (state == S_CHECK2)
            err_code_r <= h_cap_err[3:0];
        if ((state == S_CHECK3 && h_cap_ok_r && cur_seq[4] && !cs_loaded) ||
            (state == S_WR_ODD && !cs_loaded))
            cs_idx <= 5'd0;
        else if (state == S_CS_WAIT && ddr_rd_valid && cs_idx != 5'd31)
            cs_idx <= cs_idx + 5'd1;
        if ((state == S_CHECK3 && h_cap_ok_r && cur_seq[4] && cs_loaded) ||
            (state == S_CS_WAIT && ddr_rd_valid && cs_idx == 5'd31 && cur_seq[4]))
            rot_lane <= 1'b0;
        else if (state == S_MUL_ADD && mul_rcv != 2'd1 && !rot_lane)
            rot_lane <= 1'b1;
        if (state == S_ROT_L0)
            mul_rcv <= 2'd0;
        else if (state == S_MUL && mul_resp_valid && (mul_rcv == 2'd0 || mul_rcv == 2'd2))
            mul_rcv <= mul_rcv + 2'd1;
        else if (state == S_MUL_ADD && mul_rcv == 2'd1)
            mul_rcv <= 2'd2;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= S_IDLE;
            held_sealed      <= 1'b0;
            cap_err_sticky   <= 1'b0;
            out_is_err_r     <= 1'b0;
            out_valid_r      <= 1'b0;
            out_sealed_r     <= 1'b0;
            cs_loaded        <= 1'b0;
            pos_we_r         <= 1'b0;
            pair_done_cnt    <= 8'd0;
            ddr_rd_start      <= 1'b0;
            mul_req_valid     <= 1'b0;
            h_cap_ok_r        <= 1'b0;
            local_err_flush_r <= 1'b0;
        end else begin
            if (mul_req_valid && mul_req_ready) mul_req_valid <= 1'b0;
            pos_we_r <= 1'b0;
            local_err_flush_r <= err_flush_valid && (active_req_id == err_flush_req_id);

            if (local_err_flush_r && cs_loaded) begin
                cs_loaded     <= 1'b0;
                pair_done_cnt <= 8'd0;
                mul_req_valid <= 1'b0;
                out_valid_r   <= 1'b0;
                out_sealed_r  <= 1'b0;
                state         <= S_IDLE;
            end else begin
                case (state)
                    S_IDLE: begin
                        out_valid_r  <= 1'b0;
                        out_sealed_r <= 1'b0;
                        ddr_rd_start <= 1'b0;
                        if (in_valid && in_ready) begin
                            held_sealed <= in_cap_sealed;
                            state       <= S_CHECK;
                        end
                    end

                    S_CHECK: begin
                        state <= S_CHECK2;
                    end

                    S_CHECK2: begin
                        h_cap_ok_r <= h_cap_ok;
                        state      <= S_CHECK3;
                    end

                    S_CHECK3: begin
                        if (!h_cap_ok_r) begin
                            cap_err_sticky <= 1'b1;
                            state          <= S_ERR;
                        end else if (!cur_seq[4]) begin
                            // qk_even written this cycle; write qk_odd next cycle in S_WR_ODD!
                            state <= S_WR_ODD;
                        end else if (!cs_loaded) begin
                            ddr_rd_start <= 1'b1;
                            state        <= S_CS_REQ;
                        end else begin
                            state <= S_ROT_RD;
                        end
                    end

                    S_WR_ODD: begin
                        // qk_odd written this cycle; load cs_mem if not yet loaded for this layer
                        if (!cs_loaded) begin
                            ddr_rd_start <= 1'b1;
                            state        <= S_CS_REQ;
                        end else begin
                            state <= S_IDLE;
                        end
                    end

                    S_CS_REQ: begin
                        if (ddr_rd_grant) begin
                            ddr_rd_start <= 1'b0;
                            state        <= S_CS_WAIT;
                        end
                    end

                    S_CS_WAIT: begin
                        if (ddr_rd_valid && cs_idx == 5'd31) begin
                            cs_loaded <= 1'b1;
                            if (cur_seq[4]) state <= S_ROT_RD;
                            else            state <= S_IDLE;
                        end
                    end

                    S_ROT_RD: begin
                        // Read cs_mem[cur_seq[3:0], rot_lane] this cycle -> latched in S_ROT_L0
                        state <= S_ROT_L0;
                    end

                    S_ROT_L0: begin
                        // cs_word <= rope_rdata (cs_mem) & rope_rdata <= qk_even/odd this cycle!
                        mul_req_valid <= 1'b1;
                        state         <= S_MUL;
                    end

                    S_MUL: begin
                        if (mul_resp_valid) begin
                            if (mul_rcv == 2'd0 || mul_rcv == 2'd2)
                                mul_req_valid <= 1'b1;
                            else
                                state <= S_MUL_ADD;
                        end
                    end

                    S_MUL_ADD: begin
                        if (mul_rcv == 2'd1) begin
                            mul_req_valid <= 1'b1;
                            state         <= S_MUL;
                        end else if (!rot_lane) begin
                            state <= S_ROT_RD;
                        end else begin
                            out_is_err_r <= 1'b0;
                            out_valid_r  <= 1'b1;
                            out_sealed_r <= held_sealed;
                            state        <= S_EMIT0;
                        end
                    end

                    S_EMIT0: begin
                        if (out_valid_r && out_ready) begin
                            out_valid_r  <= 1'b1;
                            out_sealed_r <= held_sealed;
                            state        <= S_EMIT1;
                        end
                    end

                    S_EMIT1: begin
                        if (out_valid_r && out_ready) begin
                            out_valid_r  <= 1'b0;
                            out_sealed_r <= 1'b0;
                            if (pair_done_cnt == ((tp_mode == 2'd1) ? 8'd127 : (tp_mode == 2'd2) ? 8'd63 : 8'd191)) begin
                                pos_we_r      <= 1'b1;
                                cs_loaded     <= 1'b0;
                                pair_done_cnt <= 8'd0;
                            end else begin
                                pair_done_cnt <= pair_done_cnt + 8'd1;
                            end
                            state <= S_IDLE;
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
                            state        <= S_IDLE;
                        end
                    end

                    default: state <= S_IDLE;
                endcase
            end
        end
    end

endmodule
