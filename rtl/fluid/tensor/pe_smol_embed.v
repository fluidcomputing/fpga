// Canonical 256-Bit FLUID Embedding PE for SmolLM2-135M (pe_smol_embed, 0xD000)
//
// ZERO smol_tensor_mem! ZERO custom 201-bit packet!
//   - Receives 1 canonical 256-bit FLUID prompt token (value[15:0]=tok_id,
//     flags[0]=reset_ctx, flags[1]=skip_lm).
//   - Validates hardware-minted capability (`fluid_cap_check`: cap_sealed,
//     EXEC|READ, full 16-bit PID, exact 34-beat DDR3 WTE superblock bounds).
//   - Reads 2 NF4_LUT7_G32 superblocks (34 beats) from DDR3, decodes 576 Q15.16
//     elements (bit-exact with P4b), and streams 288 canonical 256-bit FLUID chunk
//     tokens (`seq_id = 0..287`, `value = {x[2*seq+1], x[2*seq]}`) straight to
//     `OUT_DEST` (`PE_ID_FORK_RES = 0x6000`)!

`include "smol_defs.vh"
`include "pe_interface.vh"

module pe_smol_embed #(
    parameter [15:0] PE_ID       = `PE_ID_EMBED,
    parameter [15:0] OUT_DEST    = `PE_ID_FORK_RES,
    parameter [7:0]  OUT_PORT    = 8'd0,
    parameter        ENFORCE_CAP = 1
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,
    input  wire in_cap_sealed,
    `PE_OUTPUT_PORTS,
    input  wire err_ready,
    output wire out_cap_sealed,
    (* syn_preserve = 1 *) output reg out_dir_lo_r,
    (* syn_preserve = 1 *) output reg out_dir_hi_r,

    // Multi-port DDR3 service read interface
    output reg          ddr_rd_start,
    input  wire         ddr_rd_grant,
    output wire [22:0]  ddr_rd_beat_addr,
    output wire [11:0]  ddr_rd_beat_cnt,
    output wire [22:0]  ddr_rd_cap_base,
    output wire [23:0]  ddr_rd_cap_bound,
    input  wire         ddr_rd_valid,
    input  wire [127:0] ddr_rd_data,
    output wire         ddr_rd_ready,

    output wire dbg_busy,
    output wire dbg_cap_err
);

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

    localparam S_IDLE    = 4'd0;
    localparam S_CHECK   = 4'd1;
    localparam S_REQ     = 4'd2;
    localparam S_WAIT_B  = 4'd3;
    localparam S_UNP_MUL = 4'd4;
    localparam S_UNP_NIB = 4'd8;
    localparam S_UNPACK  = 4'd5;
    localparam S_EMIT    = 4'd6;
    localparam S_ERR     = 4'd7;
    localparam S_CHECK2  = 4'd9;
    localparam S_UNP_DEC = 4'd10;
    localparam S_POP     = 4'd11;
    localparam S_CHECK0  = 4'd12;
    localparam S_CHECK1  = 4'd13;

    reg [3:0]   state;
    reg         in_ready_r;
    reg [7:0]   h_req_id;
    reg [7:0]   h_flags;
    reg [2:0]   h_tok_lo3;
    reg [127:0] h_cap_tail;
    reg         held_sealed;
    reg [22:0]  req_wte_r;
    reg [3:0]   err_code_r;
    reg         cap_err_sticky;
    reg [5:0]   beat_idx;
    reg [4:0]   grp_done;
    reg [4:0]   elem_idx;
    reg [8:0]   chunk_seq;
    reg signed [21:0] even_val;
    reg [7:0]   cur_sc;
    reg [3:0]   nib_r;
    reg signed [12:0] deq_mul_r;
    reg signed [29:0] deq_sh_r;
    reg               ddr_rd_ready_r;

    reg         out_is_err_r;
    reg         out_valid_r;
    reg         out_sealed_r;

    wire [22:0] t_cap_base  = h_cap_tail[`TOKEN_CAP_BASE_LO + 22 : `TOKEN_CAP_BASE_LO];
    wire [23:0] t_cap_bound = h_cap_tail[`TOKEN_CAP_BOUND_LO + 23 : `TOKEN_CAP_BOUND_LO];
    wire        t_reset_ctx = h_flags[`SFLAG_RST_BIT];
    wire        t_skip_lm   = h_flags[`SFLAG_SKIPLM_BIT];
    wire [3:0]  off0        = {h_tok_lo3, 1'b0};

    // Hardware-minted capability check
    wire        cap_ok;
    wire [63:0] cap_err_code;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .ADDR_W(24), .BASE_MONOTONIC(1)) u_cap (
        .tok         ({128'd0, h_cap_tail}),
        .cap_sealed  (held_sealed),
        .req_rights  (`CAP_RIGHT_EXEC | `CAP_RIGHT_READ),
        .check_bounds(1'b1),
        .req_base    ({9'd0, req_wte_r}),
        .req_len     (32'd34),
        .cap_ok      (cap_ok),
        .err_code    (cap_err_code)
    );

    // Exact NF4_LUT7 -> Q15.16 dequant using 1x MULT9X9 + 1x MULT18X18 DSP barrel shift (0 forbidden DSPs!)
    wire signed [6:0]  w7_s      = nf4_dec(nib_r);
    wire signed [5:0]  sc_m_s    = $signed({1'b0, 1'b1, cur_sc[3:0]});
    wire [15:0]        sh_pow2_w = 16'h8000 >> cur_sc[7:4];
    wire signed [21:0] deq_val   = $signed(deq_sh_r[27:6]);
    wire [16:0]        in_sb_idx = {1'b0, req_wte_r[15:0]} + {4'd0, req_wte_r[15:3]};

    wire        is_sc_beat = (beat_idx == 6'd0) || (beat_idx == 6'd17);
    wire [3:0]  blk_g_idx  = (beat_idx < 6'd17) ? (beat_idx[3:0] - 4'd1) : (beat_idx[3:0] - 4'd2);
    wire        grp_in_row = (beat_idx < 6'd17) ? (blk_g_idx >= off0) : (grp_done < 5'd18);
    wire [7:0]  emit_flags = {1'b0, 5'd0, t_skip_lm, t_reset_ctx};

    assign ddr_rd_beat_addr = req_wte_r;
    assign ddr_rd_beat_cnt  = 12'd34;

    assign in_ready         = in_ready_r;
    // Note: dir_err_tok in fluid_smol_fabric stamps PE_SINK/port0/seq0/value[63:4]=0/cap=0 whenever TTYPE_ERROR!
    // Keeping those bits constant-folded here saves ~80 LUTs & slashes out_is_err_r fanout while keeping 100% canonical tokens!
    assign out_token        = {
        OUT_DEST,                                             // [255:240]
        OUT_PORT,                                             // [239:232]
        out_is_err_r ? `TTYPE_ERROR : `TTYPE_UINT64,          // [231:224]
        h_req_id,                                             // [223:216]
        out_is_err_r ? h_flags      : emit_flags,             // [215:208]
        {7'd0, chunk_seq},                                    // [207:192]
        {{10{deq_val[21]}}, deq_val, {10{even_val[21]}}, even_val[21:4], out_is_err_r ? err_code_r : even_val[3:0]}, // [191:128]
        h_cap_tail                                            // [127:0] (zeroed by dir_err_tok on TTYPE_ERROR!)
    };
    assign out_valid        = out_valid_r;
    assign out_cap_sealed   = out_sealed_r;
    assign ddr_rd_ready     = ddr_rd_ready_r;
    assign ddr_rd_cap_base  = t_cap_base;
    assign ddr_rd_cap_bound = t_cap_bound;
    assign dbg_busy         = (state != S_IDLE);
    assign dbg_cap_err      = cap_err_sticky;

    // Shared 23-bit WTE address adder across S_CHECK0 & S_CHECK1 (breaks u_router -> adder critical path!)
    wire [22:0] wte_add_a = (state == S_CHECK0) ? {2'd0, in_sb_idx, 4'd0} : req_wte_r;
    wire [22:0] wte_add_b = (state == S_CHECK0) ? (`BEAT_OFF_WTE + {6'd0, in_sb_idx}) : t_cap_base;
    wire [22:0] wte_add_s = wte_add_a + wte_add_b;

    // 128-bit superblock scale buffer (keeps BSRAM at 42/46 for clean DesRoute + removes 64-LUT BSRAM write mux!)
    reg  [127:0] sc_buf;
    wire [7:0]   sc_mux_w  = sc_buf[blk_g_idx*8 +: 8];
    wire [3:0]   nib_mux_w = ddr_rd_data[elem_idx*4 +: 4];

    always @(posedge clk) begin
        // Standalone registered 1x MULT9X9 + 1x MULT18X18 DSP barrel shift (0 forbidden DSPs!)
        deq_mul_r <= w7_s * sc_m_s;
        deq_sh_r  <= deq_mul_r * $signed({1'b0, sh_pow2_w});

        if (state == S_IDLE && in_valid) begin
            h_cap_tail <= in_token[127:0];
            h_req_id   <= `GET_REQ_ID(in_token);
            h_flags    <= `GET_FLAGS(in_token);
            h_tok_lo3  <= in_token[`TOKEN_VALUE_LO + 2 : `TOKEN_VALUE_LO];
            req_wte_r  <= {7'd0, in_token[`TOKEN_VALUE_LO + 15 : `TOKEN_VALUE_LO]};
        end else if (state == S_CHECK0 || state == S_CHECK1) begin
            req_wte_r  <= wte_add_s;
        end
        if (state == S_CHECK2 && !cap_ok)
            err_code_r <= cap_err_code[3:0];
        if (state == S_CHECK2 && cap_ok) begin
            beat_idx  <= 6'd0;
            grp_done  <= 5'd0;
            chunk_seq <= 9'd0;
        end else if (state == S_POP && beat_idx != 6'd33) begin
            beat_idx <= beat_idx + 6'd1;
        end else if (state == S_EMIT && out_valid_r && out_ready) begin
            chunk_seq <= chunk_seq + 9'd1;
            if (elem_idx == 5'd31) begin
                grp_done <= grp_done + 5'd1;
                if (beat_idx != 6'd33)
                    beat_idx <= beat_idx + 6'd1;
            end
        end
        if ((state == S_CHECK2 && cap_ok) ||
            (state == S_WAIT_B && ddr_rd_valid && !is_sc_beat) ||
            (state == S_EMIT && out_valid_r && out_ready && elem_idx == 5'd31))
            elem_idx <= 5'd0;
        else if ((state == S_UNPACK && !elem_idx[0]) ||
                 (state == S_EMIT && out_valid_r && out_ready && elem_idx != 5'd31))
            elem_idx <= elem_idx + 5'd1;

        if (state == S_WAIT_B && ddr_rd_valid && is_sc_beat)
            sc_buf <= ddr_rd_data;
        if (state == S_UNP_NIB) begin
            cur_sc <= sc_mux_w;
            nib_r  <= nib_mux_w;
        end
        if (state == S_UNPACK && !elem_idx[0]) begin
            even_val <= deq_val;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= S_IDLE;
            in_ready_r       <= 1'b1;
            held_sealed      <= 1'b0;
            cap_err_sticky   <= 1'b0;
            ddr_rd_start     <= 1'b0;
            ddr_rd_ready_r   <= 1'b0;
            out_is_err_r     <= 1'b0;
            out_valid_r      <= 1'b0;
            out_sealed_r     <= 1'b0;
            out_dir_lo_r     <= 1'b0;
            out_dir_hi_r     <= 1'b0;
        end else begin
            ddr_rd_ready_r <= 1'b0;
            case (state)
                S_IDLE: begin
                    out_valid_r  <= 1'b0;
                    out_sealed_r <= 1'b0;
                    out_dir_lo_r <= 1'b0;
                    out_dir_hi_r <= 1'b0;
                    ddr_rd_start <= 1'b0;
                    if (in_valid) begin
                        held_sealed <= in_cap_sealed;
                        state       <= S_CHECK0;
                        in_ready_r  <= 1'b0;
                    end
                end

                S_CHECK0: begin
                    // Compute 17 * sb_idx + BEAT_OFF_WTE from registered tok_id (0 u_router delay!)
                    state <= S_CHECK1;
                end

                S_CHECK1: begin
                    // Finish req_wte_r + t_cap_base; then freeze for 2 full cycles (S_CHECK -> S_CHECK2)!
                    state <= S_CHECK;
                end

                S_CHECK: begin
                    // 1-cycle settle for h_cap_tail + req_wte_r -> u_cap across 2 full cycles
                    state <= S_CHECK2;
                end

                S_CHECK2: begin
                    if (!cap_ok) begin
                        cap_err_sticky <= 1'b1;
                        state          <= S_ERR;
                    end else begin
                        ddr_rd_start <= 1'b1;
                        state        <= S_REQ;
                    end
                end

                S_REQ: begin
                    if (ddr_rd_grant) begin
                        ddr_rd_start <= 1'b0;
                        state        <= S_WAIT_B;
                    end
                end

                S_WAIT_B: begin
                    if (ddr_rd_valid) begin
                        if (is_sc_beat) begin
                            ddr_rd_ready_r <= 1'b1;
                            state          <= S_POP;
                        end else if (!grp_in_row) begin
                            ddr_rd_ready_r <= 1'b1;
                            state          <= S_POP;
                        end else begin
                            state <= S_UNP_NIB;
                        end
                    end
                end

                S_POP: begin
                    if (beat_idx == 6'd33) begin
                        state      <= S_IDLE;
                        in_ready_r <= 1'b1;
                    end else begin
                        state    <= S_WAIT_B;
                    end
                end

                S_UNP_NIB: begin
                    if (elem_idx == 5'd31)
                        ddr_rd_ready_r <= 1'b1;
                    state <= S_UNP_DEC;
                end

                S_UNP_DEC: begin
                    state <= S_UNP_MUL;
                end

                S_UNP_MUL: begin
                    state <= S_UNPACK;
                end

                S_UNPACK: begin
                    if (!elem_idx[0]) begin
                        state <= S_UNP_NIB;
                    end else begin
                        out_is_err_r <= 1'b0;
                        out_valid_r  <= 1'b1;
                        out_sealed_r <= held_sealed;
                        out_dir_lo_r <= 1'b1;
                        out_dir_hi_r <= 1'b1;
                        state        <= S_EMIT;
                    end
                end

                S_EMIT: begin
                    if (out_valid_r && out_ready) begin
                        out_valid_r  <= 1'b0;
                        out_sealed_r <= 1'b0;
                        out_dir_lo_r <= 1'b0;
                        out_dir_hi_r <= 1'b0;
                        if (elem_idx == 5'd31) begin
                            if (beat_idx == 6'd33) begin
                                state      <= S_IDLE;
                                in_ready_r <= 1'b1;
                            end else begin
                                state <= S_WAIT_B;
                            end
                        end else begin
                            state <= S_UNP_NIB;
                        end
                    end
                end

                S_ERR: begin
                    if (!out_valid_r) begin
                        out_is_err_r <= 1'b1;
                        out_valid_r  <= 1'b1;
                        out_sealed_r <= 1'b0;
                    end else if (err_ready) begin
                        out_valid_r  <= 1'b0;
                        out_sealed_r <= 1'b0;
                        state        <= S_IDLE;
                        in_ready_r   <= 1'b1;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
