// Canonical 256-Bit FLUID 2-Port Join SwiGLU PE for SmolLM2-135M (pe_smol_swiglu, 0xD700)
//
// ZERO smol_tensor_mem!
//   - Port 0: 768 `gate` chunks (`seq_id = 0..767`, 2 x Q15.16) from `pe_smol_linear_0` (WGATE)
//   - Port 1: 768 `up`   chunks (`seq_id = 0..767`, 2 x Q15.16) from `pe_smol_linear_1` (WUP)
//     (BOTH linear PEs run in TRUE HARDWARE PARALLEL and may interleave chunks in ANY order!)
//   - Stores Port 0 in local `gate_buf` and Port 1 in local `up_buf`. Fires automatically once
//     all 768 gate + 768 up chunks arrive!
//   - Computes exact bit-exact `y[i] = clamp(silu(gate[i]) * up[i], +/- 2^30)` via `sig_lut.mem`
//     and streams 768 canonical 256-bit FLUID chunk tokens directly to `OUT_DEST`!

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_swiglu #(
    parameter [15:0] PE_ID       = `PE_ID_SWIGLU,
    parameter [15:0] OUT_DEST    = `PE_ID_MATMUL_Q,
    parameter [7:0]  OUT_PORT    = `LIN0_PORT_WDOWN,
    parameter        ENFORCE_CAP = 1,
    parameter        TP_ONLY     = 0,
    parameter        SIG_FILE    = "sig_lut.mem"
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,
    input  wire in_cap_sealed,
    `PE_OUTPUT_PORTS,
    output wire out_cap_sealed,
    (* syn_preserve = 1 *) output reg out_dir_lo_r,
    (* syn_preserve = 1 *) output reg out_dir_hi_r,
    (* syn_preserve = 1 *) output reg out_dir_cap_r,

    input  wire       err_flush_valid,
    input  wire [7:0] err_flush_req_id,
    input  wire       tp_en,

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

    localparam CHUNKS = `SMOL_FF_CHUNKS; // 768
    wire        tp_active       = (TP_ONLY != 0) ? 1'b1 : tp_en;
    wire [10:0] active_elems    = tp_active ? 11'd768 : 11'd1536;
    wire [10:0] active_elems_m1 = tp_active ? 11'd767 : 11'd1535;

    (* syn_ramstyle = "block_ram" *) reg [15:0] sig_lut [0:511];
    initial $readmemh(SIG_FILE, sig_lut);

    // Split 1536x32b into 1024x32b (2 BSRAMs) + optional 512x32b hi (omitted in TP_ONLY=1 -> saves 2 BSRAMs!)
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] gate_lo [0:1023];
    (* syn_ramstyle = "block_ram" *) reg signed [31:0] up_lo   [0:1023];

    wire               g_we, u_we;
    wire [10:0]        w_addr;
    wire signed [31:0] w_data;
    wire [10:0]        r_addr;
    reg  signed [31:0] g_lo_rd, u_lo_rd;
    wire signed [31:0] g_rdata, u_rdata;

    always @(posedge clk) begin
        if (g_we && !w_addr[10]) gate_lo[w_addr[9:0]] <= w_data;
        if (u_we && !w_addr[10]) up_lo[w_addr[9:0]]   <= w_data;
        g_lo_rd <= gate_lo[r_addr[9:0]];
        u_lo_rd <= up_lo[r_addr[9:0]];
    end

    generate
        if (TP_ONLY == 0) begin : gen_hi_bank
            (* syn_ramstyle = "block_ram" *) reg signed [31:0] gate_hi [0:511];
            (* syn_ramstyle = "block_ram" *) reg signed [31:0] up_hi   [0:511];
            reg signed [31:0] g_hi_rd, u_hi_rd;
            reg               r_hi_r;
            always @(posedge clk) begin
                if (g_we && w_addr[10]) gate_hi[w_addr[8:0]] <= w_data;
                if (u_we && w_addr[10]) up_hi[w_addr[8:0]]   <= w_data;
                g_hi_rd <= gate_hi[r_addr[8:0]];
                u_hi_rd <= up_hi[r_addr[8:0]];
                r_hi_r  <= r_addr[10];
            end
            assign g_rdata = r_hi_r ? g_hi_rd : g_lo_rd;
            assign u_rdata = r_hi_r ? u_hi_rd : u_lo_rd;
        end else begin : gen_tp_lo_only
            assign g_rdata = g_lo_rd;
            assign u_rdata = u_lo_rd;
        end
    endgenerate

    // Capability validation on every incoming token
    wire        cap_ok;
    wire [63:0] cap_err_code;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .CHECK_BOUNDS(0)) u_cap (
        .tok         (in_token),
        .cap_sealed  (in_cap_sealed),
        .req_rights  (`CAP_RIGHT_EXEC),
        .check_bounds(1'b0),
        .req_base    (32'd0),
        .req_len     (32'd0),
        .cap_ok      (cap_ok),
        .err_code    (cap_err_code)
    );

    localparam S_COLLECT  = 4'd0;
    localparam S_WR_ODD   = 4'd1;
    localparam S_P1_P0    = 4'd2;
    localparam S_P1_P1    = 4'd3;
    localparam S_P1_RUN   = 4'd4;
    localparam S_P1_DRAIN = 4'd5;
    localparam S_P2_P0    = 4'd6;
    localparam S_P2_RUN   = 4'd7;
    localparam S_P2_DRAIN = 4'd8;
    localparam S_EMIT_E   = 4'd9;
    localparam S_EMIT_O   = 4'd10;
    localparam S_EMIT_L   = 4'd11;
    localparam S_EMIT_TOK = 4'd12;
    localparam S_ERR      = 4'd13;

    reg [3:0]   state;
    reg [63:14] mul_res_r;
    reg         resp_v_r;
    reg [10:0]  rx_tot_cnt; // Unified gate+up chunk counter (0..767 TP, 0..1535 standalone -> -9 FF, -30 Logic!)
    reg         wr_is_up;
    reg [9:0]   wr_seq;
    reg [10:0]  idx;
    reg [10:0]  wr_idx;
    reg signed [31:0] g_d1, y_even, y_odd; // y_odd shared with S_WR_ODD
    reg [15:0]  lut_rdata;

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

    wire        p1_fire = (state == S_P1_RUN) && mul_req_valid && mul_req_ready;
    wire        p2_fire = (state == S_P2_RUN) && mul_req_valid && mul_req_ready;
    wire [10:0] idx_p1  = idx + 11'd1;
    wire        in_mul_pass = (state == S_P1_RUN) || (state == S_P1_DRAIN) ||
                              (state == S_P2_RUN) || (state == S_P2_DRAIN);
    wire        p1_wb   = ((state == S_P1_RUN) || (state == S_P1_DRAIN)) && resp_v_r;
    wire        p2_wb   = ((state == S_P2_RUN) || (state == S_P2_DRAIN)) && resp_v_r;
    wire        lut_en  = (state == S_P1_P1) || p1_fire;
    wire        use_p1  = p1_fire || p2_fire || (state == S_EMIT_L) || (state == S_EMIT_TOK);

    assign r_addr = use_p1 ? idx_p1 : idx;

    // Zero-adder exact clamp((g_rdata >>> 11) + 256, 0, 511)
    wire       g_pos_ovf = !g_rdata[31] && (|g_rdata[30:19]);
    wire       g_neg_ovf =  g_rdata[31] && !(&g_rdata[30:19]);
    wire [8:0] g_idx     = g_pos_ovf ? 9'd511 :
                           g_neg_ovf ? 9'd0   :
                                       {~g_rdata[31], g_rdata[18:11]};

    always @(posedge clk) begin
        if (lut_en) begin
            lut_rdata <= sig_lut[g_idx];
            g_d1      <= g_rdata;
        end
    end

    // Single shared 32-bit rounding adder across Pass 1 (>>15) & Pass 2 (>>16 + clamp) (-32 ALUs!)
    wire signed [31:0] rnd_base = p1_wb ? $signed(mul_res_r[46:15]) : $signed(mul_res_r[47:16]);
    wire               rnd_bit  = p1_wb ? mul_res_r[14]             : mul_res_r[15];
    wire signed [31:0] rnd_sum  = rnd_base + {31'd0, rnd_bit};
    wire signed [47:0] pq_v48   = $signed(mul_res_r[63:16]);
    wire               pq_povf  = !pq_v48[47] && (|pq_v48[46:30]);
    wire               pq_novf  =  pq_v48[47] && !(&pq_v48[46:30]);
    wire signed [31:0] silu_sh  = rnd_sum;
    wire signed [31:0] y_clamp  = pq_povf ?  32'sd1073741824 :
                                  pq_novf ? -32'sd1073741824 : rnd_sum;

    assign mul_req_a = (state == S_P1_RUN) ? {{16{g_d1[31]}}, g_d1} : {{16{g_rdata[31]}}, g_rdata};
    assign mul_req_b = (state == S_P1_RUN) ? {21'd0, lut_rdata}     : {{5{u_rdata[31]}}, u_rdata};

    wire [7:0] in_port = `GET_PORT(in_token);
    wire [9:0] in_seq  = in_token[`TOKEN_SEQ_ID_LO + 9 : `TOKEN_SEQ_ID_LO];
    wire       wr_e_ok = (state == S_COLLECT) && in_valid && cap_ok && (in_port == 8'd0 || in_port == 8'd1);
    assign g_we   = (wr_e_ok && in_port == 8'd0) || ((state == S_WR_ODD) && !wr_is_up) || p1_wb;
    assign u_we   = (wr_e_ok && in_port == 8'd1) || ((state == S_WR_ODD) &&  wr_is_up) || p2_wb;
    assign w_addr = (p1_wb || p2_wb) ? wr_idx :
                    (state == S_WR_ODD) ? {wr_seq, 1'b1} : {in_seq, 1'b0};
    assign w_data = p1_wb ? silu_sh :
                    p2_wb ? y_clamp :
                    (state == S_WR_ODD) ? y_odd : in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO + 0];

    assign in_ready       = (state == S_COLLECT);
    assign out_token      = {
        out_is_err_r ? `PE_SINK     : OUT_DEST,         // [255:240]
        out_is_err_r ? 8'd0         : OUT_PORT,         // [239:232]
        out_is_err_r ? `TTYPE_ERROR : `TTYPE_UINT64,    // [231:224]
        h_req_id,                                       // [223:216]
        h_flags,                                        // [215:208]
        out_is_err_r ? 16'd0        : {6'd0, idx[10:1]},       // [207:192]
        {y_odd, y_even},                                       // [191:128] (err_code loaded in S_ERR!)
        h_cap_tail                                             // [127:0] (DFFRE-cleared to 0 in S_ERR!)
    };
    assign out_valid      = out_valid_r;
    assign out_cap_sealed = out_sealed_r;
    assign dbg_busy       = (state != S_COLLECT) || (rx_tot_cnt != 11'd0);
    assign dbg_cap_err    = cap_err_sticky;

    // Dedicated no-async-reset datapath & counter latches (-117 async-reset loads for CLS packing!)
    always @(posedge clk) begin
        if (state == S_ERR && !out_valid_r) begin
            y_even <= {28'd0, err_code_r};
            y_odd  <= 32'd0;
        end else if (state == S_COLLECT && in_valid && !(local_err_flush_r && (rx_tot_cnt != 11'd0))) begin
            h_cap_tail <= in_token[127:0];
            h_req_id   <= `GET_REQ_ID(in_token);
            h_flags    <= `GET_FLAGS(in_token);
            if (!cap_ok) begin
                err_code_r <= cap_err_code[3:0];
            end else begin
                y_odd <= in_token[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];
                if (in_port == 8'd0 || in_port == 8'd1) begin
                    wr_is_up <= in_port[0];
                    wr_seq   <= in_seq;
                end
            end
        end
        if (mul_resp_valid && in_mul_pass) mul_res_r <= mul_resp_res[63:14];
        if (state == S_EMIT_O) y_even <= u_rdata;
        if (state == S_EMIT_L) y_odd  <= u_rdata;

        if ((state == S_WR_ODD && rx_tot_cnt == active_elems_m1) ||
            (state == S_P1_DRAIN && resp_v_r && wr_idx == active_elems_m1) ||
            (state == S_P2_DRAIN && resp_v_r && wr_idx == active_elems_m1))
            idx <= 11'd0;
        else if (state == S_P1_P0 || state == S_EMIT_E)
            idx <= 11'd1;
        else if ((state == S_P1_RUN && p1_fire) ||
                 (state == S_P2_RUN && p2_fire && idx != active_elems_m1))
            idx <= idx_p1;
        else if (state == S_EMIT_TOK && out_valid_r && out_ready && idx != active_elems_m1)
            idx <= idx + 11'd2;

        if ((state == S_WR_ODD && rx_tot_cnt == active_elems_m1) ||
            (state == S_P1_DRAIN && resp_v_r && wr_idx == active_elems_m1))
            wr_idx <= 11'd0;
        else if ((state == S_P1_RUN || state == S_P2_RUN) && resp_v_r)
            wr_idx <= wr_idx + 11'd1;
        else if ((state == S_P1_DRAIN || state == S_P2_DRAIN) && resp_v_r && wr_idx != active_elems_m1)
            wr_idx <= wr_idx + 11'd1;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= S_COLLECT;
            resp_v_r       <= 1'b0;
            rx_tot_cnt     <= 11'd0;
            held_sealed    <= 1'b0;
            cap_err_sticky <= 1'b0;
            mul_req_valid  <= 1'b0;
            out_is_err_r   <= 1'b0;
            out_valid_r    <= 1'b0;
            out_sealed_r   <= 1'b0;
            out_dir_lo_r   <= 1'b0;
            out_dir_hi_r   <= 1'b0;
            out_dir_cap_r  <= 1'b0;
            local_err_flush_r <= 1'b0;
        end else begin
            resp_v_r          <= mul_resp_valid && in_mul_pass;
            local_err_flush_r <= err_flush_valid &&
                                 (h_req_id[7] ? (h_req_id[7:1] == err_flush_req_id[7:1])
                                              : (h_req_id      == err_flush_req_id));

            if (local_err_flush_r && (state == S_COLLECT) && (rx_tot_cnt != 11'd0)) begin
                rx_tot_cnt <= 11'd0;
            end else begin
                case (state)
                    S_COLLECT: begin
                        out_valid_r   <= 1'b0;
                        out_sealed_r  <= 1'b0;
                        out_dir_lo_r  <= 1'b0;
                        out_dir_hi_r  <= 1'b0;
                        out_dir_cap_r <= 1'b0;
                        mul_req_valid <= 1'b0;
                        if (in_valid) begin
                            held_sealed <= in_cap_sealed;
                            if (!cap_ok) begin
                                rx_tot_cnt     <= 11'd0;
                                cap_err_sticky <= 1'b1;
                                state          <= S_ERR;
                            end else if (in_port == 8'd0 || in_port == 8'd1) begin
                                state <= S_WR_ODD;
                            end
                        end
                    end

                    S_WR_ODD: begin
                        if (rx_tot_cnt == active_elems_m1) begin
                            rx_tot_cnt <= 11'd0;
                            state      <= S_P1_P0;
                        end else begin
                            rx_tot_cnt <= rx_tot_cnt + 11'd1;
                            state      <= S_COLLECT;
                        end
                    end

                    // ---- Pass 1: 1-op/cyc stream silu[i] = round(gate[i] * sig_lut[g_idx] >> 15) -> gate[i] ----
                    S_P1_P0: begin
                        state <= S_P1_P1;
                    end

                    S_P1_P1: begin
                        mul_req_valid <= 1'b1;
                        state         <= S_P1_RUN;
                    end

                    S_P1_RUN: begin
                        if (p1_fire && idx == active_elems) begin
                            mul_req_valid <= 1'b0;
                            state         <= S_P1_DRAIN;
                        end
                    end

                    S_P1_DRAIN: begin
                        if (resp_v_r && wr_idx == active_elems_m1)
                            state <= S_P2_P0;
                    end

                    // ---- Pass 2: 1-op/cyc stream y[i] = clamp(round(silu[i] * up[i] >> 16)) -> up[i] ----
                    S_P2_P0: begin
                        mul_req_valid <= 1'b1;
                        state         <= S_P2_RUN;
                    end

                    S_P2_RUN: begin
                        if (p2_fire && idx == active_elems_m1) begin
                            mul_req_valid <= 1'b0;
                            state         <= S_P2_DRAIN;
                        end
                    end

                    S_P2_DRAIN: begin
                        if (resp_v_r && wr_idx == active_elems_m1)
                            state <= S_EMIT_E;
                    end

                    // ---- Stream output chunk pairs out of up_lo/up_hi ----
                    S_EMIT_E: begin
                        state <= S_EMIT_O;
                    end

                    S_EMIT_O: begin
                        state <= S_EMIT_L;
                    end

                    S_EMIT_L: begin
                        out_is_err_r <= 1'b0;
                        out_valid_r  <= 1'b1;
                        out_sealed_r <= held_sealed;
                        out_dir_lo_r  <= 1'b1;
                        out_dir_hi_r  <= 1'b1;
                        out_dir_cap_r <= 1'b1;
                        state         <= S_EMIT_TOK;
                    end

                    S_EMIT_TOK: begin
                        if (out_valid_r && out_ready) begin
                            out_valid_r   <= 1'b0;
                            out_sealed_r  <= 1'b0;
                            out_dir_lo_r  <= 1'b0;
                            out_dir_hi_r  <= 1'b0;
                            out_dir_cap_r <= 1'b0;
                            if (idx == active_elems_m1) state <= S_COLLECT;
                            else                        state <= S_EMIT_O;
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
