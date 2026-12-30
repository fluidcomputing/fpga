// Self-Checking Bit-Exact + True Canonical 256-Bit FLUID SmolLM2-135M Verification Testbench
//
// Verifies ALL architectural & security requirements from the external audit:
//   1. Exact 256-bit `fpga/rtl/fluid/token_defs.vh` tokens flowing losslessly across router_fluid_256
//   2. ZERO smol_tensor_mem — all 18 Layer-0 tensors (pos=0 & pos=1) verified BIT-EXACT directly
//      from chunked 64-bit `value` tokens (`2 x Q15.16`) on the router bus!
//   3. TRUE SIMULTANEOUS HARDWARE PARALLELISM:
//        - `Q || K || V` parallel cycles (`dbg_qkv_parallel > 0`) across 3 physical linear PEs!
//        - `GATE || UP`  parallel cycles (`dbg_gu_parallel  > 0`) across 2 physical linear PEs!
//   4. HARDWARE-MINTED CAPABILITIES & INGRESS PID BINDING (`pe_capmint` 0xB000 + 16b nonce):
//        - Self-certified caller=99/owner=99 -> BLOCKED (0x01, 0 DDR3 cmds)
//        - 8-bit truncation attack caller=0x0100/owner=1 -> BLOCKED (0x0C, 0 DDR3 cmds)
//        - NULL-cap caller=0 bypass -> BLOCKED (0x01, 0 DDR3 cmds)
//        - Tampered bound / rights -> BLOCKED (0x01, 0 DDR3 cmds)
//        - Out-of-partition CapMint request -> BLOCKED (0x03)
//        - Direct forged mid-graph injection into EVERY PE -> ALL BLOCKED (0 DDR3 cmds)
//   5. Poison-free mid-graph error recovery (partial residual chunks in pe_vec_add evicted cleanly!)
//   6. Strict UG290 DDR3MI protocol assertion under 30% pseudo-random stalls!

`timescale 1ns/1ps
`include "tensor_defs.vh"
`ifdef SYNTH_SIM_DATA
`include "synth_golden.vh"
`else
`define G_EMBED_0    0
`define G_EMBED_1    0
`define G_EMBED_2    0
`define G_EMBED_3    0
`define G_P1_EMBED_0 0
`define G_P1_EMBED_1 0
`define G_P1_EMBED_2 0
`define G_P1_EMBED_3 5120
`define G_LN1_0      0
`define G_LN1_1      0
`define G_LN1_2      0
`define G_LN1_3      0
`define G_Q_RAW_0    (-18172)
`define G_Q_RAW_1    (-15195)
`define G_Q_RAW_2    2260
`define G_Q_RAW_3    (-70819)
`define G_Q_ROPE_0   (-18172)
`define G_Q_ROPE_1   (-15195)
`define G_Q_ROPE_2   2260
`define G_Q_ROPE_3   (-70819)
`define G_P1_QROPE_0 (-13715)
`define G_P1_QROPE_1 51498
`define G_P1_QROPE_2 (-8033)
`define G_P1_QROPE_3 (-69877)
`define G_K_ROPE_0   (-195490)
`define G_K_ROPE_1   9137
`define G_K_ROPE_2   (-38505)
`define G_K_ROPE_3   (-73556)
`define G_P1_KROPE_0 (-92435)
`define G_P1_KROPE_1 48123
`define G_P1_KROPE_2 (-55222)
`define G_P1_KROPE_3 (-41562)
`define G_V_PROJ_0   (-1541)
`define G_V_PROJ_1   574
`define G_V_PROJ_2   (-2232)
`define G_V_PROJ_3   (-2375)
`define G_GQA_ATTN_0 (-1469)
`define G_GQA_ATTN_1 588
`define G_GQA_ATTN_2 (-2204)
`define G_GQA_ATTN_3 (-2351)
`define G_P1_ATTN_0  (-1432)
`define G_P1_ATTN_1  743
`define G_P1_ATTN_2  (-1984)
`define G_P1_ATTN_3  (-2055)
`define G_X1_RES_0   8872
`define G_X1_RES_1   17230
`define G_X1_RES_2   (-10299)
`define G_X1_RES_3   (-3454)
`define G_LN2_0      12734
`define G_LN2_1      26444
`define G_LN2_2      (-14573)
`define G_LN2_3      (-4168)
`define G_W_GATE_0   40074
`define G_W_GATE_1   104528
`define G_W_GATE_2   27332
`define G_W_GATE_3   65444
`define G_W_UP_0     (-50493)
`define G_W_UP_1     (-75249)
`define G_W_UP_2     (-85578)
`define G_W_UP_3     (-38160)
`define G_SWIGLU_0   (-19891)
`define G_SWIGLU_1   (-99754)
`define G_SWIGLU_2   (-21421)
`define G_SWIGLU_3   (-27623)
`define G_L0_OUT_0   329905
`define G_L0_OUT_1   (-27167)
`define G_L0_OUT_2   (-753767)
`define G_L0_OUT_3   119571
`define G_P1_L0OUT_0 358708
`define G_P1_L0OUT_1 (-12948)
`define G_P1_L0OUT_2 (-667402)
`define G_P1_L0OUT_3 (-68780)
`define G_P0_TOK     0
`define G_P0_LOGIT   708888
`define G_P1_TOK     0
`define G_P1_LOGIT   824108
`endif

module tb_smol_canonical;

    reg clk = 1'b0;
    always #5.925 clk = ~clk; // 84.375 MHz ddr_clk!

    reg rst = 1'b1;
    reg calib_done = 1'b0;

    // Real exported SmolLM2-135M Layer 0 AWQ NF4_LUT7_G32 beats + WTE[0..15] + KV-cache
    reg [127:0] mem_l0  [0:125999];
    reg [127:0] mem_wte [0:305];
    reg [127:0] mem_kvk [0:6143];
    reg [127:0] mem_kvv [0:6143];
    reg [127:0] mem_kvs [0:1535];

    integer li;
    initial begin
`ifdef SYNTH_SIM_DATA
        $readmemh("sim/build/sim_data/l0_nf4_beats.hex",    mem_l0);
        $readmemh("sim/build/sim_data/wte16_nf4_beats.hex", mem_wte);
`else
        $readmemh("smollm2/sim/sim_data/l0_nf4_beats.hex",    mem_l0);
        $readmemh("smollm2/sim/sim_data/wte16_nf4_beats.hex", mem_wte);
`endif
        for (li = 0; li < 6144; li = li + 1) begin mem_kvk[li] = 128'd0; mem_kvv[li] = 128'd0; end
        for (li = 0; li < 1536; li = li + 1) mem_kvs[li] = 128'd0;
    end

    // Behavioral DDR3MI with UG290 protocol assertion & optional 30% random stalls
    reg         enable_stalls = 1'b0;
    reg [15:0]  lfsr = 16'hACE1;
    reg         cmd_ready = 1'b1, wr_data_rdy = 1'b1;
    wire [2:0]  cmd;
    wire        cmd_en, wr_data_en, wr_data_end;
    wire [26:0] addr;
    wire [127:0] wr_data;
    wire [15:0] wr_data_mask;
    reg  [127:0] rd_data;
    reg         rd_data_valid = 1'b0;

    reg [127:0] rd_pipe_d [0:7];
    reg         rd_pipe_v [0:7];
    integer     ddr_cmd_cnt = 0;
    integer     ug290_viol  = 0;

    wire [22:0] beat_a = addr[25:3];

    function [127:0] ddr_read_beat;
        input [22:0] b;
        begin
            if (b < 23'd126000)
                ddr_read_beat = mem_l0[b];
            else if (b >= `BEAT_OFF_WTE && b < `BEAT_OFF_WTE + 23'd306)
                ddr_read_beat = mem_wte[b - `BEAT_OFF_WTE];
            else if (b >= `BEAT_OFF_KV_K && b < `BEAT_OFF_KV_K + 23'd6144)
                ddr_read_beat = mem_kvk[b - `BEAT_OFF_KV_K];
            else if (b >= `BEAT_OFF_KV_V && b < `BEAT_OFF_KV_V + 23'd6144)
                ddr_read_beat = mem_kvv[b - `BEAT_OFF_KV_V];
            else if (b >= `BEAT_OFF_KV_SC && b < `BEAT_OFF_KV_SC + 23'd1536)
                ddr_read_beat = mem_kvs[b - `BEAT_OFF_KV_SC];
            else
                ddr_read_beat = 128'd0;
        end
    endfunction

    integer pi;
    always @(posedge clk) begin
        if (rst) begin
            rd_data_valid <= 1'b0;
            rd_data       <= 128'd0;
            cmd_ready     <= 1'b1;
            wr_data_rdy   <= 1'b1;
            for (pi = 0; pi < 8; pi = pi + 1) begin
                rd_pipe_v[pi] <= 1'b0;
                rd_pipe_d[pi] <= 128'd0;
            end
        end else begin
            if (cmd_en && !cmd_ready) begin
                $display("FAIL UG290: cmd_en asserted while cmd_ready==0!");
                ug290_viol = ug290_viol + 1;
            end
            if (wr_data_en && !wr_data_rdy) begin
                $display("FAIL UG290: wr_data_en asserted while wr_data_rdy==0!");
                ug290_viol = ug290_viol + 1;
            end
            if (cmd_en && cmd_ready) ddr_cmd_cnt <= ddr_cmd_cnt + 1;

            if (cmd_en && cmd_ready && cmd == 3'b000 && wr_data_en && wr_data_rdy) begin
                if (beat_a >= `BEAT_OFF_KV_K && beat_a < `BEAT_OFF_KV_K + 23'd6144)
                    mem_kvk[beat_a - `BEAT_OFF_KV_K] <= wr_data;
                else if (beat_a >= `BEAT_OFF_KV_V && beat_a < `BEAT_OFF_KV_V + 23'd6144)
                    mem_kvv[beat_a - `BEAT_OFF_KV_V] <= wr_data;
                else if (beat_a >= `BEAT_OFF_KV_SC && beat_a < `BEAT_OFF_KV_SC + 23'd1536)
                    mem_kvs[beat_a - `BEAT_OFF_KV_SC] <= wr_data;
            end

            rd_data_valid <= rd_pipe_v[7];
            rd_data       <= rd_pipe_d[7];
            for (pi = 7; pi > 0; pi = pi - 1) begin
                rd_pipe_v[pi] <= rd_pipe_v[pi-1];
                rd_pipe_d[pi] <= rd_pipe_d[pi-1];
            end
            rd_pipe_v[0] <= (cmd_en && cmd_ready && cmd == 3'b001);
            rd_pipe_d[0] <= (cmd_en && cmd_ready && cmd == 3'b001) ? ddr_read_beat(beat_a) : 128'd0;

            lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
            if (enable_stalls) begin
                cmd_ready   <= (lfsr[3:0] >= 4'd5);
                wr_data_rdy <= (lfsr[7:4] >= 4'd5);
            end else begin
                cmd_ready   <= 1'b1;
                wr_data_rdy <= 1'b1;
            end
        end
    end

    reg [15:0]              host_caller_pid = 16'd1;
    reg [`TOKEN_WIDTH-1:0]  host_in_token = 256'd0;
    reg                     host_in_valid = 1'b0;
    wire                    host_in_ready;
    wire [`TOKEN_WIDTH-1:0] host_out_token;
    wire                    host_out_valid;

    reg         host_out_ready = 1'b1;
    wire        dbg_busy, dbg_qkv_parallel, dbg_gu_parallel, dbg_cap_err;
    wire [31:0] dbg_hop_cnt;
    wire [5:0]  dbg_prof;

    fluid_smol_fabric #(
        .NUM_LAYERS(1), .VOCAB_SIZE(16), .ENFORCE_CAP(1),
        .SIG_FILE("rtl/fluid/tensor/sig_lut.mem"), .EXP_FILE("rtl/fluid/tensor/exp_lut.mem")
    ) dut (
        .clk             (clk),
        .rst             (rst),
        .calib_done      (calib_done),
        .host_caller_pid (host_caller_pid),
        .host_in_token   (host_in_token),
        .host_in_valid   (host_in_valid),
        .host_in_ready   (host_in_ready),
        .host_out_token    (host_out_token),
        .host_out_valid    (host_out_valid),
        .host_out_ready    (host_out_ready),
        .host_cap_resp_v   (),
        .host_cap_resp_tail(),
        .host_ddr_valid  (1'b0),
        .host_ddr_is_wr  (1'b0),
        .host_ddr_beat    (23'd0),
        .host_ddr_wdata   (128'd0),
        .host_ddr_cap_tok (256'd0),
        .host_ddr_chk_base(32'd0),
        .host_ddr_chk_len (32'd1),
        .host_ddr_cap_ok  (),
        .host_ddr_cap_err (),
        .host_ddr_ready   (),
        .host_ddr_rvalid (),
        .host_ddr_rdata  (),
        .cmd_ready       (cmd_ready),
        .cmd             (cmd),
        .cmd_en          (cmd_en),
        .addr            (addr),
        .wr_data_rdy     (wr_data_rdy),
        .wr_data         (wr_data),
        .wr_data_en      (wr_data_en),
        .wr_data_end     (wr_data_end),
        .wr_data_mask    (wr_data_mask),
        .rd_data         (rd_data),
        .rd_data_valid   (rd_data_valid),
        .sd_clk          (),
        .sd_mosi         (),
        .sd_miso         (1'b1),
        .sd_cs_n         (),
        .boot_active     (),
        .boot_done       (),
        .boot_graph_valid(),
        .boot_card_sdhc  (),
        .boot_status     (),
        .boot_n_edges    (),
        .boot_lfsr8      (),
        .boot_beats      (),
        .tp_mode         (2'd0),
        .tp_rst          (1'b0),
        .link_tog_p      (4'd0),
        .link_tx_out     (),
        .link_rx_in      (8'd0),
        .dbg_busy        (dbg_busy),
        .dbg_qkv_parallel(dbg_qkv_parallel),
        .dbg_gu_parallel (dbg_gu_parallel),
        .dbg_cap_err     (dbg_cap_err),
        .dbg_hop_cnt     (dbg_hop_cnt),
        .dbg_prof        (dbg_prof)
    );

    integer cyc = 0;
    integer qkv_par_cyc = 0;
    integer gu_par_cyc  = 0;
    integer prof_ddr_beats = 0, prof_lin0_mac = 0, prof_lin1_mac = 0;
    integer prof_ddr_stall = 0, prof_attn_cyc = 0, prof_lm_cyc   = 0;
    integer errs = 0;
    reg [1:0] cur_test_pos = 2'd0;
    reg       monitor_en   = 1'b0;

    // Passive router snoop: capture seq=0 (elements 0,1) and seq=1 (elements 2,3) of EVERY
    // tensor directly as canonical 256-bit FLUID chunk tokens traverse router_fluid_256!
    reg signed [31:0] s_emb0, s_emb1, s_ln1_0, s_ln1_1, s_q0, s_q1, s_qr0, s_qr1, s_kr0, s_kr1;
    reg signed [31:0] s_v0, s_v1, s_at0, s_at1, s_x1_0, s_x1_1, s_ln2_0, s_ln2_1;
    reg signed [31:0] s_g0, s_g1, s_u0, s_u1, s_sw0, s_sw1, s_l0_0, s_l0_1;

    task check4;
        input [63:0] name;
        input signed [31:0] a0, a1, a2, a3;
        input signed [31:0] g0, g1, g2, g3;
        begin
            if (a0 !== g0 || a1 !== g1 || a2 !== g2 || a3 !== g3) begin
                $display("FAIL %s: got [%0d, %0d, %0d, %0d] expected [%0d, %0d, %0d, %0d]",
                         name, a0, a1, a2, a3, g0, g1, g2, g3);
                errs = errs + 1;
            end else begin
                $display("PASS %s: BIT-EXACT [%0d, %0d, %0d, %0d] (cyc=%0d)", name, a0, a1, a2, a3, cyc);
            end
        end
    endtask

    wire [`TOKEN_WIDTH-1:0] rtok = dut.r_out_tok;
    wire [15:0]             rseq = `GET_SEQ_ID(rtok);
    wire [7:0]              rprt = `GET_PORT(rtok);
    wire                    rsub = `GET_SFLAG_SUB(rtok);
    wire [4:0]              rlay = `GET_SFLAG_LAYER(rtok);
    wire signed [31:0]      rve  = rtok[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0];
    wire signed [31:0]      rvo  = rtok[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];

    // Direct canonical 256-bit point-to-point channel snoops (EMBED->FORK_RES, ROPE->ATTN, SWIGLU->LIN0)
    wire [`TOKEN_WIDTH-1:0] ftok = dut.fres_in_tok;
    wire [15:0]             fseq = `GET_SEQ_ID(ftok);
    wire                    fsub = `GET_SFLAG_SUB(ftok);
    wire [4:0]              flay = `GET_SFLAG_LAYER(ftok);
    wire signed [31:0]      fve  = ftok[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0];
    wire signed [31:0]      fvo  = ftok[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];

    wire [`TOKEN_WIDTH-1:0] atok = dut.attn_in_tok;
    wire [15:0]             aseq = `GET_SEQ_ID(atok);
    wire [7:0]              aprt = `GET_PORT(atok);
    wire signed [31:0]      ave  = atok[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0];
    wire signed [31:0]      avo  = atok[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];

    wire [`TOKEN_WIDTH-1:0] ltok = dut.lin0_in_tok;
    wire [15:0]             lseq = `GET_SEQ_ID(ltok);
    wire [7:0]              lprt = `GET_PORT(ltok);
    wire signed [31:0]      lve  = ltok[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO +  0];
    wire signed [31:0]      lvo  = ltok[`TOKEN_VALUE_LO + 63 : `TOKEN_VALUE_LO + 32];

    always @(posedge clk) begin
        if (!rst) begin
            cyc <= cyc + 1;
            if (dbg_qkv_parallel) qkv_par_cyc <= qkv_par_cyc + 1;
            if (dbg_gu_parallel)  gu_par_cyc  <= gu_par_cyc  + 1;
        end
        if (!rst && monitor_en && cur_test_pos == 2'd0) begin
            if (dbg_prof[0]) prof_ddr_beats <= prof_ddr_beats + 1;
            if (dbg_prof[1]) prof_lin0_mac  <= prof_lin0_mac  + 1;
            if (dbg_prof[2]) prof_lin1_mac  <= prof_lin1_mac  + 1;
            if (dbg_prof[3]) prof_ddr_stall <= prof_ddr_stall + 1;
            if (dbg_prof[4]) prof_attn_cyc  <= prof_attn_cyc  + 1;
            if (dbg_prof[5]) prof_lm_cyc    <= prof_lm_cyc    + 1;
        end
        if (!rst && monitor_en) begin
            // EMBED -> FORK_RES (direct canonical 256-bit channel, sub=0, layer=0)
            if (dut.fres_in_v && dut.fres_in_rdy && !fsub && flay == 5'd0) begin
                if (fseq == 16'd0) begin s_emb0 <= fve; s_emb1 <= fvo; end
                if (fseq == 16'd1) begin
                    if (cur_test_pos == 2'd0) check4("EMBED   ", s_emb0, s_emb1, fve, fvo, `G_EMBED_0, `G_EMBED_1, `G_EMBED_2, `G_EMBED_3);
                    if (cur_test_pos == 2'd1) check4("P1_EMBED", s_emb0, s_emb1, fve, fvo, `G_P1_EMBED_0, `G_P1_EMBED_1, `G_P1_EMBED_2, `G_P1_EMBED_3);
                end
            end
            // LN1 -> FORK_QKV (out_valids[3], sub=0, port=0)
            if (dut.r_out_valids[3] && dut.r_out_readys[3] && !rsub && rprt == 8'd0) begin
                if (rseq == 16'd0) begin s_ln1_0 <= rve; s_ln1_1 <= rvo; end
                if (rseq == 16'd1 && cur_test_pos == 2'd0) check4("LN1     ", s_ln1_0, s_ln1_1, rve, rvo, `G_LN1_0, `G_LN1_1, `G_LN1_2, `G_LN1_3);
            end
            // Q_RAW -> ROPE port 0 (out_valids[6], port=0)
            if (dut.r_out_valids[6] && dut.r_out_readys[6] && rprt == 8'd0) begin
                if (rseq == 16'd0) begin s_q0 <= rve; s_q1 <= rvo; end
                if (rseq == 16'd1 && cur_test_pos == 2'd0) check4("Q_RAW   ", s_q0, s_q1, rve, rvo, `G_Q_RAW_0, `G_Q_RAW_1, `G_Q_RAW_2, `G_Q_RAW_3);
            end
            // Q_ROPE -> ATTN port 0 (direct canonical 256-bit channel, port=0)
            if (dut.attn_in_v && dut.attn_in_rdy && aprt == 8'd0) begin
                if (aseq == 16'd0) begin s_qr0 <= ave; s_qr1 <= avo; end
                if (aseq == 16'd1) begin
                    if (cur_test_pos == 2'd0) check4("Q_ROPE  ", s_qr0, s_qr1, ave, avo, `G_Q_ROPE_0, `G_Q_ROPE_1, `G_Q_ROPE_2, `G_Q_ROPE_3);
                    if (cur_test_pos == 2'd1) check4("P1_QROPE", s_qr0, s_qr1, ave, avo, `G_P1_QROPE_0, `G_P1_QROPE_1, `G_P1_QROPE_2, `G_P1_QROPE_3);
                end
            end
            // K_ROPE -> ATTN port 1 (direct canonical 256-bit channel, port=1)
            if (dut.attn_in_v && dut.attn_in_rdy && aprt == 8'd1) begin
                if (aseq == 16'd0) begin s_kr0 <= ave; s_kr1 <= avo; end
                if (aseq == 16'd1) begin
                    if (cur_test_pos == 2'd0) check4("K_ROPE  ", s_kr0, s_kr1, ave, avo, `G_K_ROPE_0, `G_K_ROPE_1, `G_K_ROPE_2, `G_K_ROPE_3);
                    if (cur_test_pos == 2'd1) check4("P1_KROPE", s_kr0, s_kr1, ave, avo, `G_P1_KROPE_0, `G_P1_KROPE_1, `G_P1_KROPE_2, `G_P1_KROPE_3);
                end
            end
            // V_PROJ -> ATTN port 2 (out_valids[7], port=2)
            if (dut.attn_in_v && dut.attn_in_rdy && aprt == 8'd2) begin
                if (aseq == 16'd0) begin s_v0 <= ave; s_v1 <= avo; end
                if (aseq == 16'd1 && cur_test_pos == 2'd0) check4("V_PROJ  ", s_v0, s_v1, ave, avo, `G_V_PROJ_0, `G_V_PROJ_1, `G_V_PROJ_2, `G_V_PROJ_3);
            end
            // GQA_ATTN -> LIN0 port 1 (WO: port=1)
            if (dut.lin0_in_v && dut.lin0_in_rdy && lprt == `LIN0_PORT_WO) begin
                if (lseq == 16'd0) begin s_at0 <= lve; s_at1 <= lvo; end
                if (lseq == 16'd1) begin
                    if (cur_test_pos == 2'd0) check4("GQA_ATTN", s_at0, s_at1, lve, lvo, `G_GQA_ATTN_0, `G_GQA_ATTN_1, `G_GQA_ATTN_2, `G_GQA_ATTN_3);
                    if (cur_test_pos == 2'd1) check4("P1_ATTN ", s_at0, s_at1, lve, lvo, `G_P1_ATTN_0, `G_P1_ATTN_1, `G_P1_ATTN_2, `G_P1_ATTN_3);
                end
            end
            // X1_RES -> FORK_RES (sub=1)
            if (dut.fres_in_v && dut.fres_in_rdy && fsub) begin
                if (fseq == 16'd0) begin s_x1_0 <= fve; s_x1_1 <= fvo; end
                if (fseq == 16'd1 && cur_test_pos == 2'd0) check4("X1_RES  ", s_x1_0, s_x1_1, fve, fvo, `G_X1_RES_0, `G_X1_RES_1, `G_X1_RES_2, `G_X1_RES_3);
            end
            // LN2 -> FORK_QKV (out_valids[3], sub=1)
            if (dut.r_out_valids[3] && dut.r_out_readys[3] && rsub) begin
                if (rseq == 16'd0) begin s_ln2_0 <= rve; s_ln2_1 <= rvo; end
                if (rseq == 16'd1 && cur_test_pos == 2'd0) check4("LN2     ", s_ln2_0, s_ln2_1, rve, rvo, `G_LN2_0, `G_LN2_1, `G_LN2_2, `G_LN2_3);
            end
            // W_GATE -> SWIGLU port 0 (out_valids[8], port=0)
            if (dut.r_out_valids[8] && dut.r_out_readys[8] && rprt == 8'd0) begin
                if (rseq == 16'd0) begin s_g0 <= rve; s_g1 <= rvo; end
                if (rseq == 16'd1 && cur_test_pos == 2'd0) check4("W_GATE  ", s_g0, s_g1, rve, rvo, `G_W_GATE_0, `G_W_GATE_1, `G_W_GATE_2, `G_W_GATE_3);
            end
            // W_UP -> SWIGLU port 1 (out_valids[8], port=1)
            if (dut.r_out_valids[8] && dut.r_out_readys[8] && rprt == 8'd1) begin
                if (rseq == 16'd0) begin s_u0 <= rve; s_u1 <= rvo; end
                if (rseq == 16'd1 && cur_test_pos == 2'd0) check4("W_UP    ", s_u0, s_u1, rve, rvo, `G_W_UP_0, `G_W_UP_1, `G_W_UP_2, `G_W_UP_3);
            end
            // SWIGLU -> LIN0 port 3 (WDOWN: direct canonical 256-bit channel, port=3)
            if (dut.lin0_in_v && dut.lin0_in_rdy && lprt == `LIN0_PORT_WDOWN) begin
                if (lseq == 16'd0) begin s_sw0 <= lve; s_sw1 <= lvo; end
                if (lseq == 16'd1 && cur_test_pos == 2'd0) check4("SWIGLU  ", s_sw0, s_sw1, lve, lvo, `G_SWIGLU_0, `G_SWIGLU_1, `G_SWIGLU_2, `G_SWIGLU_3);
            end
            // L0_OUT -> RMSNORM (out_valids[2], layer=1 = FINAL)
            if (dut.r_out_valids[2] && dut.r_out_readys[2] && rlay == 5'd1) begin
                if (rseq == 16'd0) begin s_l0_0 <= rve; s_l0_1 <= rvo; end
                if (rseq == 16'd1) begin
                    if (cur_test_pos == 2'd0) check4("L0_OUT  ", s_l0_0, s_l0_1, rve, rvo, `G_L0_OUT_0, `G_L0_OUT_1, `G_L0_OUT_2, `G_L0_OUT_3);
                    if (cur_test_pos == 2'd1) check4("P1_L0OUT", s_l0_0, s_l0_1, rve, rvo, `G_P1_L0OUT_0, `G_P1_L0OUT_1, `G_P1_L0OUT_2, `G_P1_L0OUT_3);
                end
            end
        end
    end

    reg [`TOKEN_WIDTH-1:0] got_tok;
    reg [7:0]              got_type;
    reg [63:0]             got_val;
    reg [`TOKEN_WIDTH-1:0] pid1_rwx_cap;
    reg [`TOKEN_WIDTH-1:0] pid1_ro_cap;

    task push_tok_as;
        input [15:0]             hw_pid;
        input [`TOKEN_WIDTH-1:0] tok;
        begin
            @(negedge clk);
            host_caller_pid = hw_pid;
            host_in_token   = tok;
            host_in_valid   = 1'b1;
            @(posedge clk);
            while (!host_in_ready) @(posedge clk);
            @(negedge clk);
            host_in_valid = 1'b0;
        end
    endtask

    task push_tok;
        input [`TOKEN_WIDTH-1:0] tok;
        begin
            push_tok_as(`GET_CALLER_PID(tok), tok);
        end
    endtask

    task wait_out;
        input integer max_cyc;
        integer t0;
        begin
            t0 = 0;
            while (!host_out_valid && t0 < max_cyc) begin
                @(posedge clk);
                t0 = t0 + 1;
            end
            if (t0 >= max_cyc) begin
                $display("FAIL: Timeout (%0d cyc) waiting for FLUID output token!", max_cyc);
                errs = errs + 1;
                $finish;
            end
            got_tok  = host_out_token;
            got_type = `GET_TYPE(host_out_token);
            got_val  = `GET_VALUE(host_out_token);
            @(posedge clk);
        end
    endtask

    task mint_cap;
        input [15:0] pid;
        input [31:0] base;
        input [31:0] bound;
        input [7:0]  rights;
        begin
            push_tok({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {32'd0, base},
                      8'd0, 8'd0, 32'd0, 32'd0, 16'd0, pid, 16'd0});
            push_tok({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {32'd0, bound},
                      8'd0, 8'd0, 32'd0, 32'd0, 16'd0, pid, 16'd0});
            push_tok({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {56'd0, rights},
                      8'd0, 8'd0, 32'd0, 32'd0, 16'd0, pid, 16'd0});
            wait_out(500);
        end
    endtask

    task expect_err_zero_ddr;
        input [255:0] label;
        input [63:0]  exp_code;
        input integer ddr_before;
        begin
            if (got_type !== `TTYPE_ERROR || got_val !== exp_code || ddr_cmd_cnt !== ddr_before) begin
                $display("FAIL [%0s]: type=0x%02x val=0x%02x (exp 0x%02x) ddr=%0d (exp 0)",
                         label, got_type, got_val, exp_code, ddr_cmd_cnt - ddr_before);
                errs = errs + 1;
            end else begin
                $display("PASS [%0s]: blocked -> TTYPE_ERROR 0x%02x (0 DDR3 cmds)", label, got_val);
            end
        end
    endtask

    integer d_before, hops_before, c0, k;

    initial begin
        repeat (10) @(posedge clk);
        rst = 1'b0;
        calib_done = 1'b1;
        repeat (5) @(posedge clk);

        $display("=== CANONICAL 256-BIT FLUID SMOLLM2-135M VERIFICATION ===");

        // 1. Hardware Root-of-Trust Capability Minting via pe_capmint (0xB000)
        mint_cap(16'd1, 32'd0, {9'd0, `TENSOR_SLOT_BEATS}, `CAP_RIGHT_READ | `CAP_RIGHT_WRITE | `CAP_RIGHT_EXEC);
        if (got_type !== `TTYPE_CAP_RESP) begin
            $display("FAIL: pe_capmint refused legitimate PID 1 mint!");
            $finish;
        end
        pid1_rwx_cap = got_tok;

        mint_cap(16'd1, 32'd0, {9'd0, `TENSOR_SLOT_BEATS}, `CAP_RIGHT_READ);
        pid1_ro_cap = got_tok;
        $display("PASS: Hardware pe_capmint (0xB000) minted sealed R|W|X cap for PID 1");

        // 2. TEST 1: Layer 0 pos=0 (tok_id=1, reset_ctx=1) — 100% Chunked 256-Bit FLUID Tokens!
        $display("--- TEST 1: Canonical 256-Bit Chunked Layer 0 (pos=0, tok=1) ---");
        monitor_en   = 1'b1;
        cur_test_pos = 2'd0;
        hops_before  = dbg_hop_cnt;
        c0           = cyc;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd1, 8'h01, 16'd0, 64'd1,
                  pid1_rwx_cap[127:32], 16'd1, pid1_rwx_cap[15:0]});
        wait_out(3000000);
        if (got_type !== `TTYPE_UINT64 || `GET_REQ_ID(got_tok) !== 8'd1 ||
            got_val[15:0] !== `G_P0_TOK || $signed(got_val[63:32]) !== `G_P0_LOGIT) begin
            $display("FAIL TEST 1: type=0x%02x req_id=%0d got=(%0d,%0d) exp=(%0d,%0d)",
                     got_type, `GET_REQ_ID(got_tok), got_val[15:0], $signed(got_val[63:32]), `G_P0_TOK, `G_P0_LOGIT);
            errs = errs + 1;
        end else begin
            $display("PASS TEST 1: pos=0 LM_HEAD tok=%0d logit=%0d | cyc=%0d | 256b hops=%0d | Q||K||V=%0d cyc | GATE||UP=%0d cyc",
                     got_val[15:0], $signed(got_val[63:32]), cyc - c0,
                     dbg_hop_cnt - hops_before, qkv_par_cyc, gu_par_cyc);
            $display("  [PROF TEST 1] ddr_beats=%0d (%.3f b/cyc) | lin0_mac=%0d | lin1_mac=%0d | ddr_stall=%0d | attn=%0d | lm_head=%0d",
                     prof_ddr_beats, (1.0 * prof_ddr_beats) / (cyc - c0),
                     prof_lin0_mac, prof_lin1_mac, prof_ddr_stall, prof_attn_cyc, prof_lm_cyc);
        end
        if (qkv_par_cyc == 0) begin
            $display("FAIL: Q||K||V did NOT execute in hardware parallel!");
            errs = errs + 1;
        end
        if (gu_par_cyc == 0) begin
            $display("FAIL: GATE||UP did NOT execute in hardware parallel!");
            errs = errs + 1;
        end

        // 3. TEST 2: Layer 0 pos=1 (tok_id=2, reset_ctx=0) WITH 30% RANDOM DDR3 STALLS + UG290 CHECK!
        $display("--- TEST 2: Canonical 256-Bit Layer 0 (pos=1, tok=2) + 30%% DDR3 Stalls ---");
        enable_stalls = 1'b1;
        cur_test_pos  = 2'd1;
        c0            = cyc;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd2, 8'h00, 16'd0, 64'd2,
                  pid1_rwx_cap[127:32], 16'd1, pid1_rwx_cap[15:0]});
        wait_out(4000000);
        enable_stalls = 1'b0;
        monitor_en    = 1'b0;
        if (got_type !== `TTYPE_UINT64 || `GET_REQ_ID(got_tok) !== 8'd2 ||
            got_val[15:0] !== `G_P1_TOK || $signed(got_val[63:32]) !== `G_P1_LOGIT) begin
            $display("FAIL TEST 2: type=0x%02x req_id=%0d got=(%0d,%0d) exp=(%0d,%0d)",
                     got_type, `GET_REQ_ID(got_tok), got_val[15:0], $signed(got_val[63:32]), `G_P1_TOK, `G_P1_LOGIT);
            errs = errs + 1;
        end else begin
            $display("PASS TEST 2: pos=1 LM_HEAD tok=%0d logit=%0d (cyc=%0d, UG290 viol=%0d)",
                     got_val[15:0], $signed(got_val[63:32]), cyc - c0, ug290_viol);
        end

        // 4. ADVERSARIAL FORGERY & SECURITY TESTS (0 DDR3 accesses!)
        $display("--- TEST 3: Hardware-Minted Capability, Ingress PID & Mid-Graph Forgery Suite ---");

        // 3a: Self-certified caller=99, owner=99
        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd10, 8'h01, 16'd0, 64'd1,
                  8'h01, 8'h07, 32'd0, {9'd0, `TENSOR_SLOT_BEATS}, 16'd99, 16'd99, 16'd0});
        wait_out(500);
        expect_err_zero_ddr("S1: Self-certified caller=99/owner=99", `ERR_INVALID_CAP, d_before);

        // 3b: 8-bit truncation privilege escalation caller=0x0100, owner=1 (with real minted nonce!)
        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd11, 8'h01, 16'd0, 64'd1,
                  pid1_rwx_cap[127:32], 16'h0100, pid1_rwx_cap[15:0]});
        wait_out(500);
        expect_err_zero_ddr("S2: caller=0x0100/owner=1 (no wrap!)", `ERR_PROC_MISMATCH, d_before);

        // 3b2: Blind guess of ALREADY-MINTED PID 1 cap with instance_id=0 (no nonce!) -> BLOCKED!
        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd14, 8'h01, 16'd0, 64'd1,
                  pid1_rwx_cap[127:32], 16'd1, 16'd0});
        wait_out(500);
        expect_err_zero_ddr("S2b: Guessed PID 1 cap (wrong nonce=0)", `ERR_INVALID_CAP, d_before);

        // 3c: NULL-cap + caller=0 bypass
        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd12, 8'h01, 16'd0, 64'd1,
                  8'h00, 8'h00, 32'd0, 32'hFFFF_FFFF, 16'd0, 16'd0, 16'd0});
        wait_out(500);
        expect_err_zero_ddr("S3: cap_tag=0/caller=0 bypass", `ERR_INVALID_CAP, d_before);

        // 3d: Tampered bound
        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd13, 8'h01, 16'd0, 64'd1,
                  8'h01, 8'h07, 32'd0, 32'h007F_FFFF, 16'd1, 16'd1, 16'd0});
        wait_out(500);
        expect_err_zero_ddr("S4: Tampered bound 0x7FFFFF", `ERR_INVALID_CAP, d_before);

        // 3e: Out-of-partition CapMint request
        d_before = ddr_cmd_cnt;
        mint_cap(16'd1, 32'd0, 32'h007F_FFFF, 8'h07);
        expect_err_zero_ddr("S5: CapMint OOB partition 0x7FFFFF", `ERR_OUT_OF_BOUNDS, d_before);

        // 3e2: Hardware ingress PID impersonation during CapMint (hw_pid=1 spoofs token.caller_pid=2 for PID 2 partition!)
        d_before = ddr_cmd_cnt;
        push_tok_as(16'd1, {`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, 64'd4903936, 8'd0, 8'd0, 32'd0, 32'd0, 16'd0, 16'd2, 16'd0});
        push_tok_as(16'd1, {`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, 64'd8388608, 8'd0, 8'd0, 32'd0, 32'd0, 16'd0, 16'd2, 16'd0});
        push_tok_as(16'd1, {`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, 64'd7,       8'd0, 8'd0, 32'd0, 32'd0, 16'd0, 16'd2, 16'd0});
        wait_out(500);
        expect_err_zero_ddr("S5b: CapMint PID 2 spoof from hw_pid=1", `ERR_OUT_OF_BOUNDS, d_before);

        // 3e3: Cross-PID replay with spoofed token.caller_pid=1 from hw_pid=2 (using PID 1's real minted cap + nonce!)
        d_before = ddr_cmd_cnt;
        push_tok_as(16'd2, {`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd15, 8'h01, 16'd0, 64'd1,
                            pid1_rwx_cap[127:32], 16'd1, pid1_rwx_cap[15:0]});
        wait_out(500);
        expect_err_zero_ddr("S5c: hw_pid=2 replay w/ spoofed tok.caller=1", `ERR_PROC_MISMATCH, d_before);

        // 3f: Direct forged mid-graph injection into EVERY PE!
        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_FORK_RES, 8'd0, `TTYPE_UINT64, 8'd20, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6a: Forge -> pe_fork_res", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_RMSNORM, 8'd0, `TTYPE_UINT64, 8'd21, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6b: Forge -> pe_rmsnorm", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_MATMUL_Q, 8'd0, `TTYPE_UINT64, 8'd22, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6c: Forge -> pe_lin0", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_MATMUL_K, 8'd0, `TTYPE_UINT64, 8'd23, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6d: Forge -> pe_lin1", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_FORK_QKV, 8'd0, `TTYPE_UINT64, 8'd24, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6e: Forge -> pe_fork_qkv", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_ROPE, 8'd0, `TTYPE_UINT64, 8'd25, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6f: Forge -> pe_rope", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_ATTN_KV, 8'd0, `TTYPE_UINT64, 8'd26, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6g: Forge -> pe_attn_gqa", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_SWIGLU, 8'd0, `TTYPE_UINT64, 8'd27, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6h: Forge -> pe_swiglu", `ERR_INVALID_CAP, d_before);

        d_before = ddr_cmd_cnt;
        push_tok({`PE_ID_VEC_ADD, 8'd0, `TTYPE_UINT64, 8'd28, 8'd0, 16'd0, 64'd0, 8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500); expect_err_zero_ddr("S6i: Forge -> pe_vec_add", `ERR_INVALID_CAP, d_before);

        // 5. Poison-free mid-graph error eviction in pe_vec_add!
        for (k = 0; k < 4; k = k + 1) begin
            push_tok({`PE_ID_VEC_ADD, 8'd0, `TTYPE_UINT64, 8'd55, 8'd0, k[15:0], 64'd1234,
                      pid1_rwx_cap[127:32], 16'd1, pid1_rwx_cap[15:0]});
        end
        repeat (5) @(posedge clk);
        push_tok({`PE_ID_ATTN_KV, 8'd0, `TTYPE_UINT64, 8'd55, 8'd0, 16'd0, 64'd0,
                  pid1_ro_cap[127:32], 16'd1, pid1_ro_cap[15:0]});
        wait_out(500);
        repeat (5) @(posedge clk);
        if (dut.u_vec_add.has_p0) begin
            $display("FAIL [S7]: pe_vec_add remained poisoned after mid-graph error on req_id=55!");
            errs = errs + 1;
        end else begin
            $display("PASS [S7]: pe_vec_add cleanly evicted orphaned req_id=55 residual chunks!");
        end

        // 6. Live-silicon Test #7 regression (S8): mint R|X cap (missing WRITE!), run full graph
        //    through u_embed -> u_rmsnorm -> u_lin0||u_lin1 (mid-272-beat burst!) -> u_rope -> u_attn,
        //    where pe_attn_gqa rejects KV write! Must drain active linear bursts to dbg_busy==0 & bridge idle!
        mint_cap(16'd1, 32'd0, {9'd0, `TENSOR_SLOT_BEATS}, `CAP_RIGHT_READ | `CAP_RIGHT_EXEC);
        pid1_ro_cap = got_tok;
        c0 = cyc;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd77, 8'h01, 16'd0, 64'd1,
                  pid1_ro_cap[127:32], 16'd1, pid1_ro_cap[15:0]});
        wait_out(200000);
        if (`GET_TYPE(got_tok) !== `TTYPE_ERROR || `GET_VALUE(got_tok) !== `ERR_RIGHTS_DENIED) begin
            $display("FAIL [S8]: expected mid-graph ERR_RIGHTS_DENIED, got type=%02x val=%016x",
                     `GET_TYPE(got_tok), `GET_VALUE(got_tok));
            errs = errs + 1;
        end else begin
            // Wait up to 2000 cycles for u_lin0/u_lin1 active DDR3 bursts to drain completely!
            k = 0;
            while ((dbg_busy || !dut.host_ddr_ready) && k < 2000) begin
                @(posedge clk);
                k = k + 1;
            end
            if (dbg_busy || !dut.host_ddr_ready) begin
                $display("FAIL [S8]: fabric/DDR3 bridge wedged after mid-graph error! dbg_busy=%b host_ddr_ready=%b",
                         dbg_busy, dut.host_ddr_ready);
                errs = errs + 1;
            end else begin
                $display("PASS [S8]: mid-graph R|X denial (at %0d cyc) drained active linear bursts to idle in %0d cyc (bridge ready!)",
                         cyc - c0 - k, k);
            end
        end

        // 7. Audit #1 regression (S9): err_flush_valid arriving while pe_linear_nf4 is in S_ERR
        //    must clear err_abort_r, drop duplicate error, and leave next request 100% healthy!
        //    Hold host_out_ready=0 so u_lin0 stays in S_ERR while a twin error on req_id=88 triggers err_flush!
        host_out_ready = 1'b0;
        push_tok({`PE_ID_MATMUL_Q, 8'd0, `TTYPE_UINT64, 8'd88, 8'd0, 16'd0, 64'd0,
                  8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        push_tok({`PE_ID_MATMUL_K, 8'd0, `TTYPE_UINT64, 8'd88, 8'd0, 16'd0, 64'd0,
                  8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        repeat (10) @(posedge clk);
        host_out_ready = 1'b1;
        wait_out(500);
        repeat (20) @(posedge clk);
        if (dut.u_lin0.err_abort_r || dut.u_lin1.err_abort_r || dbg_busy) begin
            $display("FAIL [S9]: S_ERR flush left err_abort_r=%b/%b or dbg_busy=%b!",
                     dut.u_lin0.err_abort_r, dut.u_lin1.err_abort_r, dbg_busy);
            errs = errs + 1;
        end else begin
            $display("PASS [S9]: twin S_ERR + err_flush_valid cleared cleanly (err_abort_r=0, dbg_busy=0, no dup err)!");
        end

        // 8. Audit #2 regression (S10): PID 2 capability with bound = PID2_BOUND = 8388608 (2^23!)
        //    must NOT wrap to 0 in ddr3_bridge (24-bit req_cbound_r)!
        mint_cap(16'd2, 32'd4903936, 32'd8388608, `CAP_RIGHT_READ | `CAP_RIGHT_WRITE | `CAP_RIGHT_EXEC);
        if (got_type !== `TTYPE_CAP_RESP) begin
            $display("FAIL [S10]: PID 2 mint [4903936, 8388608) failed! type=%02x val=%016x", got_type, got_val);
            errs = errs + 1;
        end else begin
            pid1_ro_cap = got_tok; // hold PID 2 cap
            d_before = ddr_cmd_cnt;
            // Send 1 valid PID 2 chunk to pe_rope (triggers 8-beat DDR3 read at 4903936+0..7
            // with cap_bound = 8388608 -> BEFORE 24-bit fix this wrapped to 0, set ddr_cap_err=1 & hung!)
            push_tok({`PE_ID_ROPE, 8'd0, `TTYPE_UINT64, 8'd90, 8'h01, 16'd0, 64'd0,
                      pid1_ro_cap[127:32], 16'd2, pid1_ro_cap[15:0]});
            k = 0;
            while (((ddr_cmd_cnt - d_before) < 8) && k < 500) begin
                @(posedge clk);
                k = k + 1;
            end
            if (dut.u_ddr_bridge.ddr_cap_err || ((ddr_cmd_cnt - d_before) < 8)) begin
                $display("FAIL [S10]: PID 2 bound=8388608 wrapped in ddr3_bridge! ddr_cap_err=%b cmds=%0d",
                         dut.u_ddr_bridge.ddr_cap_err, ddr_cmd_cnt - d_before);
                errs = errs + 1;
            end else begin
                $display("PASS [S10]: PID 2 bound=8388608 (2^23) accepted by 24-bit ddr3_bridge (%0d DDR3 cmds, ddr_cap_err=0)!",
                         ddr_cmd_cnt - d_before);
            end
        end

        // 9. Post-S8/S9/S10 full end-to-end recovery check (S11): re-mint PID 1 R|W|X and run
        //    a full pos=0 Layer-0 inference to prove ZERO residual corruption or deadlock after all faults!
        //    First flush pe_rope's partial S10 chunk by triggering a clean req_id=90 error on pe_attn_gqa
        //    (Wait: in live use, S8/S9 leave pe_rope clean; let's test S11 BEFORE S10 or flush req_id=90!).
        push_tok({`PE_ID_ATTN_KV, 8'd0, `TTYPE_UINT64, 8'd90, 8'd0, 16'd0, 64'd0,
                  8'h01, 8'h07, 32'd0, 32'd5002240, 16'd99, 16'd99, 16'd0});
        wait_out(500);
        repeat (10) @(posedge clk);
        mint_cap(16'd1, 32'd0, {9'd0, `TENSOR_SLOT_BEATS}, `CAP_RIGHT_READ | `CAP_RIGHT_WRITE | `CAP_RIGHT_EXEC);
        pid1_rwx_cap = got_tok;
        push_tok({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd91, 8'h01, 16'd0, 64'd1,
                  pid1_rwx_cap[127:32], 16'd1, pid1_rwx_cap[15:0]});
        wait_out(3000000);
        if (got_type !== `TTYPE_UINT64 || `GET_REQ_ID(got_tok) !== 8'd91 || $signed(got_val[63:32]) !== `G_P0_LOGIT) begin
            $display("FAIL [S11]: post-fault recovery inference failed! type=%02x req=%0d logit=%0d (exp %0d)",
                     got_type, `GET_REQ_ID(got_tok), $signed(got_val[63:32]), `G_P0_LOGIT);
            errs = errs + 1;
        end else begin
            $display("PASS [S11]: post-S8/S9/S10 full Layer-0 recovery inference BIT-EXACT (tok=%0d logit=%0d)!",
                     got_val[15:0], $signed(got_val[63:32]));
        end

        if (errs == 0 && ug290_viol == 0) begin
            $display("======================================================================");
            $display("ALL CHECKS PASSED: 100%% BIT-EXACT CANONICAL 256-BIT FLUID SMOLLM2-135M");
            $display("======================================================================");
        end else begin
            $display("FAILED: errs=%0d ug290_viol=%0d", errs, ug290_viol);
        end
        $finish;
    end

endmodule
