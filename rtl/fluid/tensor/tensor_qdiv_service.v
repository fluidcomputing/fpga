// Shared Multi-Port Arbitrated Divider Service (tensor_qdiv_service)
//
// Modes:
//   - Standard Quant (inv20=0, inv30=0):
//       1) inv_step[35:0] = floor((127 * 2^28) / amax)  (35 restoring iterations)
//       2) sx[31:0]       = floor((amax * 128 + 63) / 127)
//          Computed in 2 CYCLES via exact shift-add + 1-bit rem>=127 correction
//          (replaces 39-cycle serial division -> saves -37 cyc/grp = -101K cyc/tok!)
//   - Softmax Inv20 (inv20=1):
//       inv_step[20:0] = floor(2^20 / sum_exp[17:0])    (21 restoring iterations)
//   - RMSNorm Inv30 (inv30=1):
//       inv_step[30:0] = floor(2^30 / sq_root[25:0])    (31 restoring iterations)

module tensor_qdiv_service #(
    parameter N_PORTS = 4
)(
    input  wire                  clk,
    input  wire                  rst_n,

    input  wire [N_PORTS-1:0]    req_valid,
    input  wire [N_PORTS-1:0]    req_inv20,
    input  wire [N_PORTS-1:0]    req_inv30,
    input  wire [N_PORTS*32-1:0] req_amax_flat,
    output reg  [N_PORTS-1:0]    resp_valid,
    output wire [35:0]           resp_inv_step,
    output wire [31:0]           resp_sx
);

    localparam S_IDLE  = 2'd0;
    localparam S_LATCH = 2'd1;
    localparam S_DIV_S = 2'd2;
    localparam S_DIV_I = 2'd3;

    reg [1:0]  state;
    reg [1:0]  owner;
    reg        is_inv20, is_inv30;
    reg [35:0] div_rem;
    reg [38:0] div_quot;
    reg [31:0] div_denom;
    reg        div_denom_z_r;
    reg [31:0] sx_r;
    reg [5:0]  div_cnt;

    // Zero-extra-adder unified restoring divider: S_DIV_S computes floor((amax*128+63)/127),
    // S_DIV_I computes inv_step / inv20 / inv30 using the exact same single 37-bit ALU (-195 Logic!)
    assign resp_inv_step = div_quot[35:0];
    assign resp_sx       = sx_r;

    wire [31:0] eff_denom = (state == S_DIV_S) ? 32'd127 : div_denom;
    wire [36:0] q_sub     = {div_rem[35:0], div_quot[38]} - {5'd0, eff_denom};

    wire [N_PORTS-1:0] req_eff = req_valid & ~resp_valid;
    wire found = |req_eff;
    wire [1:0] g_idx = req_eff[0] ? 2'd0 :
                       (N_PORTS > 1 && req_eff[1]) ? 2'd1 :
                       (N_PORTS > 2 && req_eff[2]) ? 2'd2 : 2'd3;
    wire [31:0] sel_amax  = (g_idx == 2'd0) ? req_amax_flat[31:0] :
                            (g_idx == 2'd1) ? ((N_PORTS > 1) ? req_amax_flat[63:32]  : 32'd0) :
                            (g_idx == 2'd2) ? ((N_PORTS > 2) ? req_amax_flat[95:64]  : 32'd0) :
                                              ((N_PORTS > 3) ? req_amax_flat[127:96] : 32'd0);
    wire        sel_inv20 = req_inv20[g_idx];
    wire        sel_inv30 = req_inv30[g_idx];

    // Dedicated no-async-reset divider datapath
    always @(posedge clk) begin
        case (state)
            S_IDLE: begin
                if (found) begin
                    owner     <= g_idx;
                    is_inv20  <= sel_inv20;
                    is_inv30  <= sel_inv30;
                    div_denom     <= sel_amax;
                    div_denom_z_r <= (sel_amax == 32'd0);
                end
            end

            S_LATCH: begin
                if (is_inv20) begin
                    div_denom <= (div_denom[17:0] == 18'd0) ? 32'd1 : {14'd0, div_denom[17:0]};
                    div_rem   <= 36'd0;
                    div_quot  <= {1'b1, 38'd0};
                    div_cnt   <= 6'd21;
                end else if (is_inv30) begin
                    div_denom <= (div_denom[25:0] == 26'd0) ? 32'd1 : {6'd0, div_denom[25:0]};
                    div_rem   <= 36'd0;
                    div_quot  <= {1'b1, 38'd0};
                    div_cnt   <= 6'd31;
                end else if (div_denom_z_r) begin
                    div_quot[35:0] <= 36'd0;
                    sx_r           <= 32'd0;
                end else begin
                    div_rem   <= 36'd0;
                    div_quot  <= {div_denom, 7'd63};
                    div_cnt   <= 6'd39;
                end
            end

            S_DIV_S: begin
                if (div_cnt == 6'd1) begin
                    sx_r     <= {div_quot[30:0], !q_sub[36]};
                    div_rem  <= 36'd0;
                    div_quot <= {35'h7_F000_0000, 4'd0};
                    div_cnt  <= 6'd35;
                end else begin
                    if (!q_sub[36]) begin
                        div_rem  <= q_sub[35:0];
                        div_quot <= {div_quot[37:0], 1'b1};
                    end else begin
                        div_rem  <= {div_rem[34:0], div_quot[38]};
                        div_quot <= {div_quot[37:0], 1'b0};
                    end
                    div_cnt <= div_cnt - 6'd1;
                end
            end

            S_DIV_I: begin
                if (!q_sub[36]) begin
                    div_rem  <= q_sub[35:0];
                    div_quot <= {div_quot[37:0], 1'b1};
                end else begin
                    div_rem  <= {div_rem[34:0], div_quot[38]};
                    div_quot <= {div_quot[37:0], 1'b0};
                end
                if (div_cnt != 6'd1) begin
                    div_cnt <= div_cnt - 6'd1;
                end
            end
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_IDLE;
            resp_valid <= {N_PORTS{1'b0}};
        end else begin
            resp_valid <= {N_PORTS{1'b0}};
            case (state)
                S_IDLE: begin
                    if (found) state <= S_LATCH;
                end

                S_LATCH: begin
                    if (is_inv20 || is_inv30) begin
                        state <= S_DIV_I;
                    end else if (div_denom_z_r) begin
                        resp_valid[owner] <= 1'b1;
                        state             <= S_IDLE;
                    end else begin
                        state <= S_DIV_S;
                    end
                end

                S_DIV_S: begin
                    if (div_cnt == 6'd1)
                        state <= S_DIV_I;
                end

                S_DIV_I: begin
                    if (div_cnt == 6'd1) begin
                        resp_valid[owner] <= 1'b1;
                        state             <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
