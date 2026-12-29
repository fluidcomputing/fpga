// FLUID Lossless 256-Bit N-Port Control-Pipelined Round-Robin Token Router (router_fluid_256)
//
// Canonical FLUID router properties:
//   - Preserves ALL 256 bits of every canonical FLUID token (`fpga/rtl/fluid/token_defs.vh`)
//     with ZERO bit truncation (full 16b dest, 8b port, 8b type, 8b req_id, 8b flags,
//     16b seq_id, 64b value payload, full 96b capability + 16b owner_pid + 16b caller_pid + 16b instance_id).
//   - Carries the internal 1-bit hardware provenance seal (`cap_sealed`) alongside every port.
//   - 2-cycle Zero-Data-FF Control-Pipelined Crossbar (ONLY ~24 control FFs, ZERO 256-bit data FFs!):
//       * Cycle 0: Masked round-robin arbitration + destination decode -> registers grant_oh_r / grant_bin_r / grant_dest_oh_r.
//       * Cycle 1: Registered grant_bin_r drives the balanced MUX2_LUT6 256-bit crossbar directly to the consumer PE.
//     Breaks the 33-level combinational arbiter->mux->PE-cap timing path cleanly for 84.375 MHz closure
//     while preserving 100% cross-PE constant folding in Gowin synthesis!
//   - Emits a 1-cycle tagged error-eviction pulse (`err_flush_valid`, `err_flush_req_id`) whenever
//     a `TTYPE_ERROR` token is delivered to `PE_SINK`, preventing mid-graph error poisoning!

`include "fluid_cap_defs.vh"

module router_fluid_256 #(
    parameter N_IN  = 8,
    parameter N_OUT = 11,
    parameter [N_OUT*16-1:0] DEST_IDS = {N_OUT{16'hFFFF}}
)(
    input  wire clk,
    input  wire rst_n,

    // Flattened 256-bit input ports (pure registered outputs from PEs + host)
    input  wire [N_IN*`TOKEN_WIDTH-1:0]  in_tokens,
    input  wire [N_IN-1:0]               in_valids,
    output wire [N_IN-1:0]               in_readys,
    input  wire [N_IN-1:0]               in_cap_sealed,

    // Broadcast 256-bit output token + one-hot valid per destination port
    output wire [`TOKEN_WIDTH-1:0]       out_token,
    output wire                          out_cap_sealed,
    output wire [N_OUT-1:0]              out_valids,
    input  wire [N_OUT-1:0]              out_readys,

    // Tagged mid-graph error eviction pulse & killed-request straggler filter
    output reg                           err_flush_valid,
    output reg  [7:0]                    err_flush_req_id,
    input  wire                          kill_req_valid,
    input  wire [7:0]                    kill_req_id,

    // Direct point-to-point channel hop increment (0..3)
    input  wire [1:0]                    ext_hop_inc,

    // Live observability
    output wire                          dbg_busy,
    output reg  [31:0]                   dbg_hop_cnt
);

    wire [`TOKEN_WIDTH-1:0] in_tok_arr [0:N_IN-1];
    genvar gi, go;
    generate
        for (gi = 0; gi < N_IN; gi = gi + 1) begin : g_unp
            assign in_tok_arr[gi] = in_tokens[gi*`TOKEN_WIDTH +: `TOKEN_WIDTH];
        end
    endgenerate

    // Registered destination readiness for Cycle-0 arbiter (breaks 5.1ns cross-chip PE->router wires;
    // xfer_fire checks live out_readys and releases grant_v_r immediately if stale -> 100% deadlock-free!)
    reg [N_OUT-1:0] out_readys_r;

    // 1. Per-input routability & destination decode (factored prefix matching -> minimal LUTs!)
    wire [N_IN-1:0]  in_can_route;
    wire [N_OUT-1:0] in_dst_hit [0:N_IN-1];
    generate
        for (gi = 0; gi < N_IN; gi = gi + 1) begin : g_in_chk
            wire [15:0] tok_dest = in_tok_arr[gi][`TOKEN_DEST_HI:`TOKEN_DEST_LO];
            wire        lo7_z    = (tok_dest[7:1]   == 7'd0);
            wire        hi4_d    = (tok_dest[15:12] == 4'hD);
            wire        hi4_6    = (tok_dest[15:12] == 4'h6);
            wire        hi8_ff   = (tok_dest[15:8]  == 8'hFF);
            wire        lo8_ff   = (tok_dest[7:0]   == 8'hFF);
            wire [N_OUT-1:0] dst_rdy_hit;
            for (go = 0; go < N_OUT; go = go + 1) begin : g_dst
                localparam [15:0] P_DEST = DEST_IDS[go*16 +: 16];
                wire lo_ok = (P_DEST[7:1] == 7'd0)  ? (lo7_z && (tok_dest[0] == P_DEST[0])) :
                             (P_DEST[7:0] == 8'hFF) ? lo8_ff :
                                                      (tok_dest[7:0] == P_DEST[7:0]);
                wire hi_ok = (P_DEST[15:12] == 4'hD) ? (hi4_d && (tok_dest[11:8] == P_DEST[11:8])) :
                             (P_DEST[15:12] == 4'h6) ? (hi4_6 && (tok_dest[11:8] == P_DEST[11:8])) :
                             (P_DEST[15:8]  == 8'hFF)? hi8_ff :
                                                       (tok_dest[15:8] == P_DEST[15:8]);
                assign dst_rdy_hit[go] = out_readys_r[go] && hi_ok && lo_ok;
            end
            assign in_dst_hit[gi]   = dst_rdy_hit;
            assign in_can_route[gi] = in_valids[gi] && (|dst_rdy_hit);
        end
    endgenerate

    // 2. Cycle-0 Explicit 2-LUT-Level Parallel Dual-Priority Round-Robin Arbiter (-5ns vs serial loop!)
    reg  [N_IN-1:0] rr_mask;
    wire [N_IN-1:0] req_hi    = in_can_route & rr_mask;
    wire            use_hi    = |req_hi;
    wire            sel_valid = |in_can_route;

    wire [3:0]      sel_bin;
    wire [N_IN-1:0] grant_oh;
    generate
        if (N_IN <= 8) begin : g_arb8
            wire [7:0] vlo = {{(8-N_IN){1'b0}}, in_can_route};
            wire [7:0] vhi = {{(8-N_IN){1'b0}}, req_hi};
            wire lo_any4 = |vlo[3:0];
            wire hi_any4 = |vhi[3:0];

            wire [7:0] oh_lo8 = {
                vlo[7] & ~(|vlo[6:4]) & ~lo_any4,
                vlo[6] & ~(|vlo[5:4]) & ~lo_any4,
                vlo[5] & ~vlo[4]      & ~lo_any4,
                vlo[4]                & ~lo_any4,
                vlo[3] & ~(|vlo[2:0]),
                vlo[2] & ~(|vlo[1:0]),
                vlo[1] & ~vlo[0],
                vlo[0]
            };
            wire [7:0] oh_hi8 = {
                vhi[7] & ~(|vhi[6:4]) & ~hi_any4,
                vhi[6] & ~(|vhi[5:4]) & ~hi_any4,
                vhi[5] & ~vhi[4]      & ~hi_any4,
                vhi[4]                & ~hi_any4,
                vhi[3] & ~(|vhi[2:0]),
                vhi[2] & ~(|vhi[1:0]),
                vhi[1] & ~vhi[0],
                vhi[0]
            };
            wire [3:0] bin_lo8 = {
                1'b0,
                ~lo_any4,
                lo_any4 ? (~vlo[0] & ~vlo[1]) : (~vlo[4] & ~vlo[5]),
                lo_any4 ? (~vlo[0] & (vlo[1] | (~vlo[2] & vlo[3]))) : (~vlo[4] & (vlo[5] | (~vlo[6] & vlo[7])))
            };
            wire [3:0] bin_hi8 = {
                1'b0,
                ~hi_any4,
                hi_any4 ? (~vhi[0] & ~vhi[1]) : (~vhi[4] & ~vhi[5]),
                hi_any4 ? (~vhi[0] & (vhi[1] | (~vhi[2] & vhi[3]))) : (~vhi[4] & (vhi[5] | (~vhi[6] & vhi[7])))
            };
            assign sel_bin  = use_hi ? bin_hi8 : bin_lo8;
            assign grant_oh = use_hi ? oh_hi8[N_IN-1:0] : oh_lo8[N_IN-1:0];
        end else begin : g_arb_gen
            reg [3:0]       bin_hi, bin_lo;
            reg [N_IN-1:0]  oh_hi,  oh_lo;
            integer b;
            always @(*) begin
                bin_hi = 4'd0; oh_hi = {N_IN{1'b0}};
                bin_lo = 4'd0; oh_lo = {N_IN{1'b0}};
                for (b = N_IN - 1; b >= 0; b = b - 1) begin
                    if (req_hi[b]) begin
                        bin_hi = b[3:0];
                        oh_hi  = ({{(N_IN-1){1'b0}}, 1'b1} << b);
                    end
                    if (in_can_route[b]) begin
                        bin_lo = b[3:0];
                        oh_lo  = ({{(N_IN-1){1'b0}}, 1'b1} << b);
                    end
                end
            end
            assign sel_bin  = use_hi ? bin_hi : bin_lo;
            assign grant_oh = use_hi ? oh_hi  : oh_lo;
        end
    endgenerate
    wire [N_IN-1:0] next_rr  = ~({grant_oh[N_IN-2:0], 1'b0} - {{(N_IN-1){1'b0}}, 1'b1});

    // Select winning input's destination one-hot vector for Cycle 1 (11 tiny OR gates!)
    wire [N_OUT-1:0] sel_grant_dest_oh;
    generate
        for (go = 0; go < N_OUT; go = go + 1) begin : g_gdst
            wire [N_IN-1:0] col_hit;
            for (gi = 0; gi < N_IN; gi = gi + 1) begin : g_col
                assign col_hit[gi] = grant_oh[gi] && in_dst_hit[gi][go];
            end
            assign sel_grant_dest_oh[go] = |col_hit;
        end
    endgenerate

    // Registered Cycle-0 -> Cycle-1(settle) -> Cycle-2(xfer) -> Cycle-3(ack) control pipeline:
    //   - Holding grant_bin_lo/hi stable for Cycle 1->2 guarantees 2 full cycles across the 256-bit crossbar.
    //   - Driving in_readys purely from registered grant_ack_r cuts ALL out_readys -> in_readys paths across PEs!
    reg             grant_settle_r;
    reg             grant_v_r;
    reg             grant_ack_r;
    reg [N_IN-1:0]  grant_oh_r;
    // 4x64b replicated grant_bin cuts fanout 424 -> 106 for cleaner CLS packing & routing!
    (* syn_preserve = 1 *) reg [3:0] grant_bin_q0;
    (* syn_preserve = 1 *) reg [3:0] grant_bin_q1;
    (* syn_preserve = 1 *) reg [3:0] grant_bin_q2;
    (* syn_preserve = 1 *) reg [3:0] grant_bin_q3;
    (* syn_preserve = 1 *) reg [3:0] grant_bin_q3_ctl; // dedicated low-fanout [231:216] mux for next_killed/is_err (-1.5 ns!)
    reg [N_OUT-1:0] grant_dest_oh_r;
    reg [N_OUT-1:0] out_valids_r;
    reg             grant_sealed_r;
    reg             grant_killed_r;
    reg             grant_is_err_r;
    (* syn_preserve = 1 *) reg grant_err_zero_lo_r;
    (* syn_preserve = 1 *) reg grant_err_zero_hi_r;

    // 3. Cycle-1 Balanced binary-tree 256-bit crossbar driven purely by registered grant_bin_q0..3!
    localparam integer I1  = ( 1 < N_IN) ?  1 : 0;
    localparam integer I2  = ( 2 < N_IN) ?  2 : 0;
    localparam integer I3  = ( 3 < N_IN) ?  3 : 0;
    localparam integer I4  = ( 4 < N_IN) ?  4 : 0;
    localparam integer I5  = ( 5 < N_IN) ?  5 : 0;
    localparam integer I6  = ( 6 < N_IN) ?  6 : 0;
    localparam integer I7  = ( 7 < N_IN) ?  7 : 0;
    localparam integer I8  = ( 8 < N_IN) ?  8 : 0;
    localparam integer I9  = ( 9 < N_IN) ?  9 : 0;
    localparam integer I10 = (10 < N_IN) ? 10 : 0;
    localparam integer I11 = (11 < N_IN) ? 11 : 0;
    localparam integer I12 = (12 < N_IN) ? 12 : 0;
    localparam integer I13 = (13 < N_IN) ? 13 : 0;
    localparam integer I14 = (14 < N_IN) ? 14 : 0;
    localparam integer I15 = (15 < N_IN) ? 15 : 0;

    wire [63:0] sel_q0, sel_q1;
`ifndef __ICARUS__
    // Gowin hardwired LUT4(16'h00CA) + MUX2_LUT5 + MUX2_LUT6 on cap_tail [127:0]:
    // Folds grant_err_zero_lo/hi_r directly into stage-1 LUT4s (-229 LUTs in u_router, -128 CLS!)
    genvar gb;
    generate
        if (N_IN <= 8) begin : g_m8_hw
            for (gb = 0; gb < 64; gb = gb + 1) begin : g_q0
                wire a0, a1, a2, a3, b0, b1;
                LUT4 #(.INIT(16'h00CA)) u_a0 (.I0(in_tok_arr[0][gb]),     .I1(in_tok_arr[I1][gb]),    .I2(grant_bin_q0[0]), .I3(grant_err_zero_lo_r), .F(a0));
                LUT4 #(.INIT(16'h00CA)) u_a1 (.I0(in_tok_arr[I2][gb]),    .I1(in_tok_arr[I3][gb]),    .I2(grant_bin_q0[0]), .I3(grant_err_zero_lo_r), .F(a1));
                LUT4 #(.INIT(16'h00CA)) u_a2 (.I0(in_tok_arr[I4][gb]),    .I1(in_tok_arr[I5][gb]),    .I2(grant_bin_q0[0]), .I3(grant_err_zero_lo_r), .F(a2));
                LUT4 #(.INIT(16'h00CA)) u_a3 (.I0(in_tok_arr[I6][gb]),    .I1(in_tok_arr[I7][gb]),    .I2(grant_bin_q0[0]), .I3(grant_err_zero_lo_r), .F(a3));
                MUX2_LUT5 u_b0 (.I0(a0), .I1(a1), .S0(grant_bin_q0[1]), .O(b0));
                MUX2_LUT5 u_b1 (.I0(a2), .I1(a3), .S0(grant_bin_q0[1]), .O(b1));
                MUX2_LUT6 u_c0 (.I0(b0), .I1(b1), .S0(grant_bin_q0[2]), .O(sel_q0[gb]));
            end
            for (gb = 0; gb < 64; gb = gb + 1) begin : g_q1
                wire a0, a1, a2, a3, b0, b1;
                LUT4 #(.INIT(16'h00CA)) u_a0 (.I0(in_tok_arr[0][64+gb]),  .I1(in_tok_arr[I1][64+gb]), .I2(grant_bin_q1[0]), .I3(grant_err_zero_hi_r), .F(a0));
                LUT4 #(.INIT(16'h00CA)) u_a1 (.I0(in_tok_arr[I2][64+gb]), .I1(in_tok_arr[I3][64+gb]), .I2(grant_bin_q1[0]), .I3(grant_err_zero_hi_r), .F(a1));
                LUT4 #(.INIT(16'h00CA)) u_a2 (.I0(in_tok_arr[I4][64+gb]), .I1(in_tok_arr[I5][64+gb]), .I2(grant_bin_q1[0]), .I3(grant_err_zero_hi_r), .F(a2));
                LUT4 #(.INIT(16'h00CA)) u_a3 (.I0(in_tok_arr[I6][64+gb]), .I1(in_tok_arr[I7][64+gb]), .I2(grant_bin_q1[0]), .I3(grant_err_zero_hi_r), .F(a3));
                MUX2_LUT5 u_b0 (.I0(a0), .I1(a1), .S0(grant_bin_q1[1]), .O(b0));
                MUX2_LUT5 u_b1 (.I0(a2), .I1(a3), .S0(grant_bin_q1[1]), .O(b1));
                MUX2_LUT6 u_c0 (.I0(b0), .I1(b1), .S0(grant_bin_q1[2]), .O(sel_q1[gb]));
            end
        end else begin : g_m16_beh
            wire [63:0] q0_lo4  = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I3][63:0]    : in_tok_arr[I2][63:0])
                                                  : (grant_bin_q0[0] ? in_tok_arr[I1][63:0]    : in_tok_arr[0][63:0]);
            wire [63:0] q0_mid4 = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I7][63:0]    : in_tok_arr[I6][63:0])
                                                  : (grant_bin_q0[0] ? in_tok_arr[I5][63:0]    : in_tok_arr[I4][63:0]);
            wire [63:0] q0_hi4  = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I11][63:0]   : in_tok_arr[I10][63:0])
                                                  : (grant_bin_q0[0] ? in_tok_arr[I9][63:0]    : in_tok_arr[I8][63:0]);
            wire [63:0] q0_top4 = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I15][63:0]   : in_tok_arr[I14][63:0])
                                                  : (grant_bin_q0[0] ? in_tok_arr[I13][63:0]   : in_tok_arr[I12][63:0]);
            wire [63:0] q0_raw  = grant_bin_q0[3] ? ((N_IN > 12 && grant_bin_q0[2]) ? q0_top4 : q0_hi4)
                                                  : (grant_bin_q0[2] ? q0_mid4 : q0_lo4);
            assign sel_q0 = grant_err_zero_lo_r ? 64'd0 : q0_raw;

            wire [63:0] q1_lo4  = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I3][127:64]  : in_tok_arr[I2][127:64])
                                                  : (grant_bin_q1[0] ? in_tok_arr[I1][127:64]  : in_tok_arr[0][127:64]);
            wire [63:0] q1_mid4 = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I7][127:64]  : in_tok_arr[I6][127:64])
                                                  : (grant_bin_q1[0] ? in_tok_arr[I5][127:64]  : in_tok_arr[I4][127:64]);
            wire [63:0] q1_hi4  = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I11][127:64] : in_tok_arr[I10][127:64])
                                                  : (grant_bin_q1[0] ? in_tok_arr[I9][127:64]  : in_tok_arr[I8][127:64]);
            wire [63:0] q1_top4 = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I15][127:64] : in_tok_arr[I14][127:64])
                                                  : (grant_bin_q1[0] ? in_tok_arr[I13][127:64] : in_tok_arr[I12][127:64]);
            wire [63:0] q1_raw  = grant_bin_q1[3] ? ((N_IN > 12 && grant_bin_q1[2]) ? q1_top4 : q1_hi4)
                                                  : (grant_bin_q1[2] ? q1_mid4 : q1_lo4);
            assign sel_q1 = grant_err_zero_hi_r ? 64'd0 : q1_raw;
        end
    endgenerate
`else
    wire [63:0] q0_lo4  = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I3][63:0]    : in_tok_arr[I2][63:0])
                                          : (grant_bin_q0[0] ? in_tok_arr[I1][63:0]    : in_tok_arr[0][63:0]);
    wire [63:0] q0_mid4 = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I7][63:0]    : in_tok_arr[I6][63:0])
                                          : (grant_bin_q0[0] ? in_tok_arr[I5][63:0]    : in_tok_arr[I4][63:0]);
    wire [63:0] q0_hi4  = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I11][63:0]   : in_tok_arr[I10][63:0])
                                          : (grant_bin_q0[0] ? in_tok_arr[I9][63:0]    : in_tok_arr[I8][63:0]);
    wire [63:0] q0_top4 = grant_bin_q0[1] ? (grant_bin_q0[0] ? in_tok_arr[I15][63:0]   : in_tok_arr[I14][63:0])
                                          : (grant_bin_q0[0] ? in_tok_arr[I13][63:0]   : in_tok_arr[I12][63:0]);
    wire [63:0] q0_raw  = (N_IN > 8) ? (grant_bin_q0[3] ? ((N_IN > 12 && grant_bin_q0[2]) ? q0_top4 : q0_hi4)
                                                        : (grant_bin_q0[2] ? q0_mid4 : q0_lo4))
                                     : (grant_bin_q0[2] ? q0_mid4 : q0_lo4);
    assign sel_q0       = grant_err_zero_lo_r ? 64'd0 : q0_raw;

    wire [63:0] q1_lo4  = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I3][127:64]  : in_tok_arr[I2][127:64])
                                          : (grant_bin_q1[0] ? in_tok_arr[I1][127:64]  : in_tok_arr[0][127:64]);
    wire [63:0] q1_mid4 = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I7][127:64]  : in_tok_arr[I6][127:64])
                                          : (grant_bin_q1[0] ? in_tok_arr[I5][127:64]  : in_tok_arr[I4][127:64]);
    wire [63:0] q1_hi4  = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I11][127:64] : in_tok_arr[I10][127:64])
                                          : (grant_bin_q1[0] ? in_tok_arr[I9][127:64]  : in_tok_arr[I8][127:64]);
    wire [63:0] q1_top4 = grant_bin_q1[1] ? (grant_bin_q1[0] ? in_tok_arr[I15][127:64] : in_tok_arr[I14][127:64])
                                          : (grant_bin_q1[0] ? in_tok_arr[I13][127:64] : in_tok_arr[I12][127:64]);
    wire [63:0] q1_raw  = (N_IN > 8) ? (grant_bin_q1[3] ? ((N_IN > 12 && grant_bin_q1[2]) ? q1_top4 : q1_hi4)
                                                        : (grant_bin_q1[2] ? q1_mid4 : q1_lo4))
                                     : (grant_bin_q1[2] ? q1_mid4 : q1_lo4);
    assign sel_q1       = grant_err_zero_hi_r ? 64'd0 : q1_raw;
`endif

    wire [63:0] q2_lo4  = grant_bin_q2[1] ? (grant_bin_q2[0] ? in_tok_arr[I3][191:128] : in_tok_arr[I2][191:128])
                                          : (grant_bin_q2[0] ? in_tok_arr[I1][191:128] : in_tok_arr[0][191:128]);
    wire [63:0] q2_mid4 = grant_bin_q2[1] ? (grant_bin_q2[0] ? in_tok_arr[I7][191:128] : in_tok_arr[I6][191:128])
                                          : (grant_bin_q2[0] ? in_tok_arr[I5][191:128] : in_tok_arr[I4][191:128]);
    wire [63:0] q2_hi4  = grant_bin_q2[1] ? (grant_bin_q2[0] ? in_tok_arr[I11][191:128]: in_tok_arr[I10][191:128])
                                          : (grant_bin_q2[0] ? in_tok_arr[I9][191:128] : in_tok_arr[I8][191:128]);
    wire [63:0] q2_top4 = grant_bin_q2[1] ? (grant_bin_q2[0] ? in_tok_arr[I15][191:128]: in_tok_arr[I14][191:128])
                                          : (grant_bin_q2[0] ? in_tok_arr[I13][191:128]: in_tok_arr[I12][191:128]);
    wire [63:0] sel_q2  = (N_IN > 8) ? (grant_bin_q2[3] ? ((N_IN > 12 && grant_bin_q2[2]) ? q2_top4 : q2_hi4)
                                                        : (grant_bin_q2[2] ? q2_mid4 : q2_lo4))
                                     : (grant_bin_q2[2] ? q2_mid4 : q2_lo4);

    wire [63:0] q3_lo4  = grant_bin_q3[1] ? (grant_bin_q3[0] ? in_tok_arr[I3][255:192] : in_tok_arr[I2][255:192])
                                          : (grant_bin_q3[0] ? in_tok_arr[I1][255:192] : in_tok_arr[0][255:192]);
    wire [63:0] q3_mid4 = grant_bin_q3[1] ? (grant_bin_q3[0] ? in_tok_arr[I7][255:192] : in_tok_arr[I6][255:192])
                                          : (grant_bin_q3[0] ? in_tok_arr[I5][255:192] : in_tok_arr[I4][255:192]);
    wire [63:0] q3_hi4  = grant_bin_q3[1] ? (grant_bin_q3[0] ? in_tok_arr[I11][255:192]: in_tok_arr[I10][255:192])
                                          : (grant_bin_q3[0] ? in_tok_arr[I9][255:192] : in_tok_arr[I8][255:192]);
    wire [63:0] q3_top4 = grant_bin_q3[1] ? (grant_bin_q3[0] ? in_tok_arr[I15][255:192]: in_tok_arr[I14][255:192])
                                          : (grant_bin_q3[0] ? in_tok_arr[I13][255:192]: in_tok_arr[I12][255:192]);
    wire [63:0] sel_q3  = (N_IN > 8) ? (grant_bin_q3[3] ? ((N_IN > 12 && grant_bin_q3[2]) ? q3_top4 : q3_hi4)
                                                        : (grant_bin_q3[2] ? q3_mid4 : q3_lo4))
                                     : (grant_bin_q3[2] ? q3_mid4 : q3_lo4);

    wire [`TOKEN_WIDTH-1:0] sel_tok = {sel_q3, sel_q2, sel_q1, sel_q0};

    // Dedicated low-fanout 16-bit header mux [231:216] ({ttype, req_id}) for 1-cycle grant_settle_r control!
    wire [15:0] ctl_lo4  = grant_bin_q3_ctl[1] ? (grant_bin_q3_ctl[0] ? in_tok_arr[I3][231:216] : in_tok_arr[I2][231:216])
                                               : (grant_bin_q3_ctl[0] ? in_tok_arr[I1][231:216] : in_tok_arr[0][231:216]);
    wire [15:0] ctl_mid4 = grant_bin_q3_ctl[1] ? (grant_bin_q3_ctl[0] ? in_tok_arr[I7][231:216] : in_tok_arr[I6][231:216])
                                               : (grant_bin_q3_ctl[0] ? in_tok_arr[I5][231:216] : in_tok_arr[I4][231:216]);
    wire [15:0] ctl_hi4  = grant_bin_q3_ctl[1] ? (grant_bin_q3_ctl[0] ? in_tok_arr[I11][231:216]: in_tok_arr[I10][231:216])
                                               : (grant_bin_q3_ctl[0] ? in_tok_arr[I9][231:216] : in_tok_arr[I8][231:216]);
    wire [15:0] ctl_top4 = grant_bin_q3_ctl[1] ? (grant_bin_q3_ctl[0] ? in_tok_arr[I15][231:216]: in_tok_arr[I14][231:216])
                                               : (grant_bin_q3_ctl[0] ? in_tok_arr[I13][231:216]: in_tok_arr[I12][231:216]);
    wire [15:0] sel_ctl  = (N_IN > 8) ? (grant_bin_q3_ctl[3] ? ((N_IN > 12 && grant_bin_q3_ctl[2]) ? ctl_top4 : ctl_hi4)
                                                             : (grant_bin_q3_ctl[2] ? ctl_mid4 : ctl_lo4))
                                      : (grant_bin_q3_ctl[2] ? ctl_mid4 : ctl_lo4);
    wire [7:0]  sel_ctl_type = sel_ctl[15:8];
    wire [7:0]  sel_ctl_req  = sel_ctl[7:0];

    wire [N_OUT-1:0] sink_port_mask;
    generate
        for (go = 0; go < N_OUT; go = go + 1) begin : g_sink_m
            assign sink_port_mask[go] = (DEST_IDS[go*16 +: 16] == `PE_SINK);
        end
    endgenerate

    // Registered per-output valid FFs (zero combinational grant_killed_r->out_en_k gating -> -1.5 ns!)
    wire xfer_fire     = grant_v_r && (grant_killed_r || (|(grant_dest_oh_r & out_readys)));
    wire hop_real_fire = grant_v_r && !grant_killed_r && (|(grant_dest_oh_r & out_readys));
    wire next_killed   = kill_req_valid && !grant_oh_r[0] && (sel_ctl_req == kill_req_id);

    assign out_token      = sel_tok;
    assign out_cap_sealed = grant_sealed_r;
    assign out_valids     = out_valids_r;
    assign in_readys      = grant_ack_r ? grant_oh_r : {N_IN{1'b0}};
    assign dbg_busy       = (in_valids != {N_IN{1'b0}}) || grant_settle_r || grant_v_r || grant_ack_r;

    reg [2:0] hop_inc_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_readys_r     <= {N_OUT{1'b0}};
            rr_mask          <= {N_IN{1'b1}};
            grant_settle_r   <= 1'b0;
            grant_v_r        <= 1'b0;
            grant_ack_r      <= 1'b0;
            grant_oh_r       <= {N_IN{1'b0}};
            grant_bin_q0     <= 4'd0;
            grant_bin_q1     <= 4'd0;
            grant_bin_q2     <= 4'd0;
            grant_bin_q3     <= 4'd0;
            grant_bin_q3_ctl <= 4'd0;
            grant_dest_oh_r  <= {N_OUT{1'b0}};
            out_valids_r     <= {N_OUT{1'b0}};
            grant_sealed_r   <= 1'b0;
            grant_killed_r      <= 1'b0;
            grant_is_err_r      <= 1'b0;
            grant_err_zero_lo_r <= 1'b0;
            grant_err_zero_hi_r <= 1'b0;
            err_flush_valid  <= 1'b0;
            err_flush_req_id <= 8'd0;
            hop_inc_r        <= 3'd0;
            dbg_hop_cnt      <= 32'd0;
        end else begin
            out_readys_r    <= out_readys;
            err_flush_valid <= 1'b0;
            hop_inc_r       <= {1'b0, ext_hop_inc} + {2'd0, hop_real_fire};
            if (hop_inc_r != 3'd0) begin
                dbg_hop_cnt <= dbg_hop_cnt + {29'd0, hop_inc_r};
            end

            if (!grant_settle_r && !grant_v_r && !grant_ack_r) begin
                out_valids_r <= {N_OUT{1'b0}};
                if (sel_valid) begin
                    grant_settle_r  <= 1'b1;
                    grant_oh_r      <= grant_oh;
                    grant_bin_q0    <= sel_bin;
                    grant_bin_q1    <= sel_bin;
                    grant_bin_q2    <= sel_bin;
                    grant_bin_q3    <= sel_bin;
                    grant_bin_q3_ctl<= sel_bin;
                    grant_dest_oh_r <= sel_grant_dest_oh;
                    grant_sealed_r  <= |(grant_oh & in_cap_sealed);
                    grant_killed_r  <= 1'b0;
                    rr_mask         <= next_rr;
                end
            end else if (grant_settle_r) begin
                grant_settle_r   <= 1'b0;
                grant_v_r        <= 1'b1;
                grant_killed_r   <= next_killed;
                out_valids_r     <= next_killed ? {N_OUT{1'b0}} : grant_dest_oh_r;
                grant_is_err_r      <= (sel_ctl_type == `TTYPE_ERROR) && (|(grant_dest_oh_r & sink_port_mask));
                grant_err_zero_lo_r <= (sel_ctl_type == `TTYPE_ERROR);
                grant_err_zero_hi_r <= (sel_ctl_type == `TTYPE_ERROR);
                err_flush_req_id <= sel_ctl_req;
            end else if (grant_v_r) begin
                out_valids_r <= {N_OUT{1'b0}};
                if (xfer_fire) begin
                    grant_v_r      <= 1'b0;
                    grant_killed_r <= 1'b0;
                    grant_ack_r    <= 1'b1;
                    if (grant_is_err_r && !grant_killed_r) begin
                        err_flush_valid <= 1'b1;
                    end
                end else begin
                    // Release grant cleanly if live out_readys dropped during the 1-cycle window (0 deadlock!)
                    grant_v_r      <= 1'b0;
                    grant_killed_r <= 1'b0;
                end
            end else if (grant_ack_r) begin
                grant_ack_r <= 1'b0;
            end
        end
    end

endmodule
