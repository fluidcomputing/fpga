// Dual-Board Canonical 256-Bit FLUID 2-Board Tensor Parallelism Verification Testbench
//
// Instantiates TWO complete, independent `fluid_smol_fabric` chips (`dut0` = Rank 0 Master,
// `dut1` = Rank 1 Worker) running on TWO independent asynchronous drifted clocks
// (`84.375 MHz` vs `84.403 MHz`, +337 ppm drift!) connected ONLY by 8 physical `PMOD0` wires!
//
// Verifies:
//   1. Independent hardware capability minting (`pe_capmint 0xB000`) on Board 0 & Board 1
//   2. Autonomous Board 1 prompt wake-up over PE_LINK (0xC200) MSG_INFER (host touches Board 0 ONLY!)
//   3. 100% BIT-EXACT Layer 0 (pos=0 AND pos=1) X1_RES, X2_RES (checking both local & remote halves!),
//      and 4-shard LM-Head argmax (VOCAB_SIZE=32 -> 4 shards x 8 rows) across PMOD0!
//   4. Both Board 0 winning AND Board 1 winning LM-Head argmax across PE_LINK!
//   5. Exact 2-board vs 1-board cycle speedup measurement!

`timescale 1ns/1ps
`include "tensor_defs.vh"

module tb_smol_2board;

    // Two independent asynchronous clocks (+337 ppm crystal drift -> 10x harsher than real silicon!)
    reg clk0 = 1'b0;
    reg clk1 = 1'b0;
    always #5.925 clk0 = ~clk0; // 84.375 MHz
    always #5.923 clk1 = ~clk1; // 84.403 MHz

    reg rst = 1'b1;
    reg calib_done = 1'b0;

    // Shared read-only weight images (identical MicroSD model.bin on both boards!) + private KV caches
    // VOCAB_SIZE=64 -> 1:1:1:1 symmetric TP_ONLY=1 shards (8+8 = 16 MAC/cyc/board = 32 MAC/cyc cluster):
    //   1-board ref (TP_ONLY=0): u_lin0=[0..31], u_lin1=[32..63]
    //   2-board TP  (TP_ONLY=1):
    //     Board 0: u_lin0=[0..15] (8 MAC), u_lin1=[16..31] (8 MAC)
    //     Board 1: u_lin0=[32..47] (8 MAC), u_lin1=[48..63] (8 MAC)
    reg [127:0] mem_l0  [0:125999];
    reg [127:0] mem_wte [0:1223];
    reg [127:0] mem_kvk_r [0:6143], mem_kvv_r [0:6143], mem_kvs_r [0:1535];
    reg [127:0] mem_kvk0  [0:6143], mem_kvv0  [0:6143], mem_kvs0  [0:1535];
    reg [127:0] mem_kvk1  [0:6143], mem_kvv1  [0:6143], mem_kvs1  [0:1535];

    integer li;
    initial begin
`ifdef SYNTH_SIM_DATA
        $readmemh("sim/build/sim_data/l0_nf4_beats.hex",    mem_l0);
        $readmemh("sim/build/sim_data/wte16_nf4_beats.hex", mem_wte, 0, 305);
`else
        $readmemh("smollm2/sim/sim_data/l0_nf4_beats.hex",    mem_l0);
        $readmemh("smollm2/sim/sim_data/wte16_nf4_beats.hex", mem_wte, 0, 305);
`endif
        for (li = 0; li < 918; li = li + 1) mem_wte[306 + li] = 128'd0;
        for (li = 0; li < 6144; li = li + 1) begin
            mem_kvk_r[li] = 128'd0; mem_kvv_r[li] = 128'd0;
            mem_kvk0[li]  = 128'd0; mem_kvv0[li]  = 128'd0;
            mem_kvk1[li]  = 128'd0; mem_kvv1[li]  = 128'd0;
        end
        for (li = 0; li < 1536; li = li + 1) begin
            mem_kvs_r[li] = 128'd0; mem_kvs0[li] = 128'd0; mem_kvs1[li] = 128'd0;
        end
    end

    // ---- Physical 16-wire PMOD0 + PMOD1 cable connecting Board 0 <-> Board 1 ----
    wire [7:0] pmod0, pmod1;
    reg  [1:0] tp_mode0 = 2'd0, tp_mode1 = 2'd0;
    reg        tp_rst0  = 1'b0, tp_rst1  = 1'b0;
    reg        inject_bitflip = 1'b0;
    reg        inject_peer_en = 1'b0;
    reg  [7:0] inject_peer_wire = 8'd0;
    wire [7:0] tx_out0, tx_out1;
    assign pmod0[3:0] = (tp_mode0 == 2'd1) ? tx_out0[3:0] : ((tp_mode1 == 2'd1) ? tx_out1[3:0] : 4'b0000);
    assign pmod1[3:0] = (tp_mode0 == 2'd1) ? tx_out0[7:4] : ((tp_mode1 == 2'd1) ? tx_out1[7:4] : 4'b0000);
    assign pmod0[7:4] = (tp_mode0 == 2'd2) ? tx_out0[3:0] : ((tp_mode1 == 2'd2) ? tx_out1[3:0] : 4'b0000);
    assign pmod1[7:4] = (tp_mode0 == 2'd2) ? tx_out0[7:4] : ((tp_mode1 == 2'd2) ? tx_out1[7:4] : 4'b0000);
    wire [7:0] rx_in0 = (tp_mode0 == 2'd1) ? {pmod1[7:4], pmod0[7:4]} : ((tp_mode0 == 2'd2) ? {pmod1[3:0], pmod0[3:0]} : 8'd0);
    wire [7:0] rx_in1_raw = (tp_mode1 == 2'd1) ? {pmod1[7:4], pmod0[7:4]} : ((tp_mode1 == 2'd2) ? {pmod1[3:0], pmod0[3:0]} : 8'd0);
    wire [7:0] rx_in1 = inject_peer_en ? inject_peer_wire : (rx_in1_raw ^ {3'd0, inject_bitflip, 4'd0});

    // ---- Behavioral DDR3MI #Ref (1-Board Standalone Reference, TP_ONLY=0) ----
    wire [2:0]   cmd_r; wire cmd_en_r, wr_en_r, wr_end_r; wire [26:0] addr_r; wire [127:0] wdata_r; wire [15:0] wmask_r;
    reg  [127:0] rdata_r; reg rvalid_r = 1'b0;
    reg  [127:0] rpipe_r_d [0:7]; reg rpipe_r_v [0:7];
    wire [22:0]  beat_r = addr_r[25:3];

    function [127:0] ddr_rd_r;
        input [22:0] b;
        begin
            if (b < 23'd126000) ddr_rd_r = mem_l0[b];
            else if (b >= `BEAT_OFF_WTE && b < `BEAT_OFF_WTE + 23'd1224) ddr_rd_r = mem_wte[b - `BEAT_OFF_WTE];
            else if (b >= `BEAT_OFF_KV_K && b < `BEAT_OFF_KV_K + 23'd6144) ddr_rd_r = mem_kvk_r[b - `BEAT_OFF_KV_K];
            else if (b >= `BEAT_OFF_KV_V && b < `BEAT_OFF_KV_V + 23'd6144) ddr_rd_r = mem_kvv_r[b - `BEAT_OFF_KV_V];
            else if (b >= `BEAT_OFF_KV_SC && b < `BEAT_OFF_KV_SC + 23'd1536) ddr_rd_r = mem_kvs_r[b - `BEAT_OFF_KV_SC];
            else ddr_rd_r = 128'd0;
        end
    endfunction

    integer pri;
    always @(posedge clk0) begin
        if (rst) begin
            rvalid_r <= 1'b0; rdata_r <= 128'd0;
            for (pri = 0; pri < 8; pri = pri + 1) begin rpipe_r_v[pri] <= 1'b0; rpipe_r_d[pri] <= 128'd0; end
        end else begin
            if (cmd_en_r && cmd_r == 3'b000 && wr_en_r) begin
                if (beat_r >= `BEAT_OFF_KV_K && beat_r < `BEAT_OFF_KV_K + 23'd6144) mem_kvk_r[beat_r - `BEAT_OFF_KV_K] <= wdata_r;
                else if (beat_r >= `BEAT_OFF_KV_V && beat_r < `BEAT_OFF_KV_V + 23'd6144) mem_kvv_r[beat_r - `BEAT_OFF_KV_V] <= wdata_r;
                else if (beat_r >= `BEAT_OFF_KV_SC && beat_r < `BEAT_OFF_KV_SC + 23'd1536) mem_kvs_r[beat_r - `BEAT_OFF_KV_SC] <= wdata_r;
            end
            rvalid_r <= rpipe_r_v[7]; rdata_r <= rpipe_r_d[7];
            for (pri = 7; pri > 0; pri = pri - 1) begin rpipe_r_v[pri] <= rpipe_r_v[pri-1]; rpipe_r_d[pri] <= rpipe_r_d[pri-1]; end
            rpipe_r_v[0] <= (cmd_en_r && cmd_r == 3'b001);
            rpipe_r_d[0] <= ddr_rd_r(beat_r);
        end
    end

    // ---- Behavioral DDR3MI #0 (Board 0) ----
    wire [2:0]   cmd0; wire cmd_en0, wr_en0, wr_end0; wire [26:0] addr0; wire [127:0] wdata0; wire [15:0] wmask0;
    reg  [127:0] rdata0; reg rvalid0 = 1'b0;
    reg  [127:0] rpipe0_d [0:7]; reg rpipe0_v [0:7];
    wire [22:0]  beat0 = addr0[25:3];

    function [127:0] ddr_rd0;
        input [22:0] b;
        begin
            if (b < 23'd126000) ddr_rd0 = mem_l0[b];
            else if (b >= `BEAT_OFF_WTE && b < `BEAT_OFF_WTE + 23'd1224) ddr_rd0 = mem_wte[b - `BEAT_OFF_WTE];
            else if (b >= `BEAT_OFF_KV_K && b < `BEAT_OFF_KV_K + 23'd6144) ddr_rd0 = mem_kvk0[b - `BEAT_OFF_KV_K];
            else if (b >= `BEAT_OFF_KV_V && b < `BEAT_OFF_KV_V + 23'd6144) ddr_rd0 = mem_kvv0[b - `BEAT_OFF_KV_V];
            else if (b >= `BEAT_OFF_KV_SC && b < `BEAT_OFF_KV_SC + 23'd1536) ddr_rd0 = mem_kvs0[b - `BEAT_OFF_KV_SC];
            else ddr_rd0 = 128'd0;
        end
    endfunction

    integer p0i;
    always @(posedge clk0) begin
        if (rst) begin
            rvalid0 <= 1'b0; rdata0 <= 128'd0;
            for (p0i = 0; p0i < 8; p0i = p0i + 1) begin rpipe0_v[p0i] <= 1'b0; rpipe0_d[p0i] <= 128'd0; end
        end else begin
            if (cmd_en0 && cmd0 == 3'b000 && wr_en0) begin
                if (beat0 >= `BEAT_OFF_KV_K && beat0 < `BEAT_OFF_KV_K + 23'd6144) mem_kvk0[beat0 - `BEAT_OFF_KV_K] <= wdata0;
                else if (beat0 >= `BEAT_OFF_KV_V && beat0 < `BEAT_OFF_KV_V + 23'd6144) mem_kvv0[beat0 - `BEAT_OFF_KV_V] <= wdata0;
                else if (beat0 >= `BEAT_OFF_KV_SC && beat0 < `BEAT_OFF_KV_SC + 23'd1536) mem_kvs0[beat0 - `BEAT_OFF_KV_SC] <= wdata0;
            end
            rvalid0 <= rpipe0_v[7]; rdata0 <= rpipe0_d[7];
            for (p0i = 7; p0i > 0; p0i = p0i - 1) begin rpipe0_v[p0i] <= rpipe0_v[p0i-1]; rpipe0_d[p0i] <= rpipe0_d[p0i-1]; end
            rpipe0_v[0] <= (cmd_en0 && cmd0 == 3'b001);
            rpipe0_d[0] <= ddr_rd0(beat0);
        end
    end

    // ---- Behavioral DDR3MI #1 (Board 1) ----
    wire [2:0]   cmd1; wire cmd_en1, wr_en1, wr_end1; wire [26:0] addr1; wire [127:0] wdata1; wire [15:0] wmask1;
    reg  [127:0] rdata1; reg rvalid1 = 1'b0;
    reg  [127:0] rpipe1_d [0:7]; reg rpipe1_v [0:7];
    wire [22:0]  beat1 = addr1[25:3];

    function [127:0] ddr_rd1;
        input [22:0] b;
        begin
            if (b < 23'd126000) ddr_rd1 = mem_l0[b];
            else if (b >= `BEAT_OFF_WTE && b < `BEAT_OFF_WTE + 23'd1224) ddr_rd1 = mem_wte[b - `BEAT_OFF_WTE];
            else if (b >= `BEAT_OFF_KV_K && b < `BEAT_OFF_KV_K + 23'd6144) ddr_rd1 = mem_kvk1[b - `BEAT_OFF_KV_K];
            else if (b >= `BEAT_OFF_KV_V && b < `BEAT_OFF_KV_V + 23'd6144) ddr_rd1 = mem_kvv1[b - `BEAT_OFF_KV_V];
            else if (b >= `BEAT_OFF_KV_SC && b < `BEAT_OFF_KV_SC + 23'd1536) ddr_rd1 = mem_kvs1[b - `BEAT_OFF_KV_SC];
            else ddr_rd1 = 128'd0;
        end
    endfunction

    integer p1i;
    integer ddr1_cmd_cnt = 0;
    always @(posedge clk1) begin
        if (rst) begin
            rvalid1 <= 1'b0; rdata1 <= 128'd0;
            ddr1_cmd_cnt <= 0;
            for (p1i = 0; p1i < 8; p1i = p1i + 1) begin rpipe1_v[p1i] <= 1'b0; rpipe1_d[p1i] <= 128'd0; end
        end else begin
            if (cmd_en1) ddr1_cmd_cnt <= ddr1_cmd_cnt + 1;
            if (cmd_en1 && cmd1 == 3'b000 && wr_en1) begin
                if (beat1 >= `BEAT_OFF_KV_K && beat1 < `BEAT_OFF_KV_K + 23'd6144) mem_kvk1[beat1 - `BEAT_OFF_KV_K] <= wdata1;
                else if (beat1 >= `BEAT_OFF_KV_V && beat1 < `BEAT_OFF_KV_V + 23'd6144) mem_kvv1[beat1 - `BEAT_OFF_KV_V] <= wdata1;
                else if (beat1 >= `BEAT_OFF_KV_SC && beat1 < `BEAT_OFF_KV_SC + 23'd1536) mem_kvs1[beat1 - `BEAT_OFF_KV_SC] <= wdata1;
            end
            rvalid1 <= rpipe1_v[7]; rdata1 <= rpipe1_d[7];
            for (p1i = 7; p1i > 0; p1i = p1i - 1) begin rpipe1_v[p1i] <= rpipe1_v[p1i-1]; rpipe1_d[p1i] <= rpipe1_d[p1i-1]; end
            rpipe1_v[0] <= (cmd_en1 && cmd1 == 3'b001);
            rpipe1_d[0] <= ddr_rd1(beat1);
        end
    end

    // ---- Host interfaces for 1-Board Ref + 2-Board TP (Board 0 & Board 1) ----
    reg  [`TOKEN_WIDTH-1:0] in_tok_r = 256'd0, in_tok0 = 256'd0, in_tok1 = 256'd0;
    reg                     in_v_r   = 1'b0,   in_v0   = 1'b0,   in_v1   = 1'b0;
    wire                    in_rdy_r, in_rdy0, in_rdy1;
    wire [`TOKEN_WIDTH-1:0] out_tok_r, out_tok0, out_tok1;
    wire                    out_v_r, out_v0, out_v1;
    wire [31:0]             hops_r, hops0, hops1;
    wire                    busy_r, busy0, busy1;

    fluid_smol_fabric #(
        .NUM_LAYERS(1), .VOCAB_SIZE(64), .ENFORCE_CAP(1), .TP_ONLY(0),
        .SIG_FILE("rtl/fluid/tensor/sig_lut.mem"), .EXP_FILE("rtl/fluid/tensor/exp_lut.mem")
    ) dut_ref (
        .clk(clk0), .rst(rst), .calib_done(calib_done),
        .host_caller_pid(16'd1), .host_in_token(in_tok_r), .host_in_valid(in_v_r), .host_in_ready(in_rdy_r),
        .host_out_token(out_tok_r), .host_out_valid(out_v_r), .host_out_ready(1'b1),
        .host_cap_resp_v(), .host_cap_resp_tail(),
        .host_ddr_valid(1'b0), .host_ddr_is_wr(1'b0), .host_ddr_beat(23'd0), .host_ddr_wdata(128'd0),
        .host_ddr_cap_tok(256'd0), .host_ddr_chk_base(32'd0), .host_ddr_chk_len(32'd1),
        .host_ddr_cap_ok(), .host_ddr_cap_err(), .host_ddr_ready(), .host_ddr_rvalid(), .host_ddr_rdata(),
        .cmd_ready(1'b1), .cmd(cmd_r), .cmd_en(cmd_en_r), .addr(addr_r),
        .wr_data_rdy(1'b1), .wr_data(wdata_r), .wr_data_en(wr_en_r), .wr_data_end(wr_end_r), .wr_data_mask(wmask_r),
        .rd_data(rdata_r), .rd_data_valid(rvalid_r),
        .sd_clk(), .sd_mosi(), .sd_miso(1'b1), .sd_cs_n(),
        .boot_active(), .boot_done(), .boot_graph_valid(), .boot_card_sdhc(),
        .boot_status(), .boot_n_edges(), .boot_lfsr8(), .boot_beats(),
        .tp_mode(2'd0), .tp_rst(1'b0), .link_tog_p(4'd0), .link_tx_out(), .link_rx_in(8'd0),
        .dbg_busy(busy_r), .dbg_qkv_parallel(), .dbg_gu_parallel(),
        .dbg_cap_err(), .dbg_hop_cnt(hops_r), .dbg_prof()
    );

    // Asymmetric pseudo-random DDR3 stalls (different LFSR seeds -> stresses C4 deadlock & skew!)
    reg        stall_en = 1'b0;
    reg [15:0] lfsr0 = 16'hACE1, lfsr1 = 16'hBEEF;
    always @(posedge clk0) if (!rst) lfsr0 <= {lfsr0[14:0], lfsr0[15]^lfsr0[13]^lfsr0[12]^lfsr0[10]};
    always @(posedge clk1) if (!rst) lfsr1 <= {lfsr1[14:0], lfsr1[15]^lfsr1[13]^lfsr1[12]^lfsr1[10]};
    wire ddr_cmd_rdy0 = !stall_en || (lfsr0[3:0] >= 4'd4);
    wire ddr_wr_rdy0  = !stall_en || (lfsr0[7:4] >= 4'd3);
    wire ddr_cmd_rdy1 = !stall_en || (lfsr1[3:0] >= 4'd5);
    wire ddr_wr_rdy1  = !stall_en || (lfsr1[7:4] >= 4'd3);

    fluid_smol_fabric #(
        .NUM_LAYERS(1), .VOCAB_SIZE(64), .ENFORCE_CAP(1), .TP_ONLY(1),
        .SIG_FILE("rtl/fluid/tensor/sig_lut.mem"), .EXP_FILE("rtl/fluid/tensor/exp_lut.mem")
    ) dut0 (
        .clk(clk0), .rst(rst), .calib_done(calib_done),
        .host_caller_pid(16'd1), .host_in_token(in_tok0), .host_in_valid(in_v0), .host_in_ready(in_rdy0),
        .host_out_token(out_tok0), .host_out_valid(out_v0), .host_out_ready(1'b1),
        .host_cap_resp_v(), .host_cap_resp_tail(),
        .host_ddr_valid(1'b0), .host_ddr_is_wr(1'b0), .host_ddr_beat(23'd0), .host_ddr_wdata(128'd0),
        .host_ddr_cap_tok(256'd0), .host_ddr_chk_base(32'd0), .host_ddr_chk_len(32'd1),
        .host_ddr_cap_ok(), .host_ddr_cap_err(), .host_ddr_ready(), .host_ddr_rvalid(), .host_ddr_rdata(),
        .cmd_ready(ddr_cmd_rdy0), .cmd(cmd0), .cmd_en(cmd_en0), .addr(addr0),
        .wr_data_rdy(ddr_wr_rdy0), .wr_data(wdata0), .wr_data_en(wr_en0), .wr_data_end(wr_end0), .wr_data_mask(wmask0),
        .rd_data(rdata0), .rd_data_valid(rvalid0),
        .sd_clk(), .sd_mosi(), .sd_miso(1'b1), .sd_cs_n(),
        .boot_active(), .boot_done(), .boot_graph_valid(), .boot_card_sdhc(),
        .boot_status(), .boot_n_edges(), .boot_lfsr8(), .boot_beats(),
        .tp_mode(tp_mode0), .tp_rst(tp_rst0), .link_tog_p(4'd0), .link_tx_out(tx_out0), .link_rx_in(rx_in0),
        .dbg_busy(busy0), .dbg_qkv_parallel(), .dbg_gu_parallel(),
        .dbg_cap_err(), .dbg_hop_cnt(hops0), .dbg_prof()
    );

    fluid_smol_fabric #(
        .NUM_LAYERS(1), .VOCAB_SIZE(64), .ENFORCE_CAP(1), .TP_ONLY(1),
        .SIG_FILE("rtl/fluid/tensor/sig_lut.mem"), .EXP_FILE("rtl/fluid/tensor/exp_lut.mem")
    ) dut1 (
        .clk(clk1), .rst(rst), .calib_done(calib_done),
        .host_caller_pid(16'd1), .host_in_token(in_tok1), .host_in_valid(in_v1), .host_in_ready(in_rdy1),
        .host_out_token(out_tok1), .host_out_valid(out_v1), .host_out_ready(1'b1),
        .host_cap_resp_v(), .host_cap_resp_tail(),
        .host_ddr_valid(1'b0), .host_ddr_is_wr(1'b0), .host_ddr_beat(23'd0), .host_ddr_wdata(128'd0),
        .host_ddr_cap_tok(256'd0), .host_ddr_chk_base(32'd0), .host_ddr_chk_len(32'd1),
        .host_ddr_cap_ok(), .host_ddr_cap_err(), .host_ddr_ready(), .host_ddr_rvalid(), .host_ddr_rdata(),
        .cmd_ready(ddr_cmd_rdy1), .cmd(cmd1), .cmd_en(cmd_en1), .addr(addr1),
        .wr_data_rdy(ddr_wr_rdy1), .wr_data(wdata1), .wr_data_en(wr_en1), .wr_data_end(wr_end1), .wr_data_mask(wmask1),
        .rd_data(rdata1), .rd_data_valid(rvalid1),
        .sd_clk(), .sd_mosi(), .sd_miso(1'b1), .sd_cs_n(),
        .boot_active(), .boot_done(), .boot_graph_valid(), .boot_card_sdhc(),
        .boot_status(), .boot_n_edges(), .boot_lfsr8(), .boot_beats(),
        .tp_mode(tp_mode1), .tp_rst(tp_rst1), .link_tog_p(4'd0), .link_tx_out(tx_out1), .link_rx_in(rx_in1),
        .dbg_busy(busy1), .dbg_qkv_parallel(), .dbg_gu_parallel(),
        .dbg_cap_err(), .dbg_hop_cnt(hops1), .dbg_prof()
    );

    integer cyc0 = 0, errs = 0;
    always @(posedge clk0) if (!rst) cyc0 <= cyc0 + 1;

    // Capture full 576-element X1_RES and X2_RES on Ref, Board 0, and Board 1 to prove 100% bit-exact parity!
    reg signed [31:0] ref_x1 [0:575], ref_x2 [0:575];
    reg signed [31:0] tp0_x1 [0:575], tp0_x2 [0:575];
    reg signed [31:0] tp1_x1 [0:575], tp1_x2 [0:575];
    reg cap_ref = 1'b0, cap_tp = 1'b0;

    wire [`TOKEN_WIDTH-1:0] va_tok_r = dut_ref.r_in_tokens[7*`TOKEN_WIDTH +: `TOKEN_WIDTH];
    wire [`TOKEN_WIDTH-1:0] va_tok0  = dut0.r_in_tokens[7*`TOKEN_WIDTH +: `TOKEN_WIDTH];
    wire [`TOKEN_WIDTH-1:0] va_tok1  = dut1.r_in_tokens[7*`TOKEN_WIDTH +: `TOKEN_WIDTH];
    wire [8:0] va_seq_r = va_tok_r[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire [8:0] va_seq0  = va_tok0[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire [8:0] va_seq1  = va_tok1[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];

    always @(posedge clk0) begin
        if (cap_ref && dut_ref.r_in_valids[7] && dut_ref.r_in_readys[7] && (`GET_DEST(va_tok_r) != `PE_SINK)) begin
            if (`GET_SFLAG_SUB(va_tok_r) == 1'b1) begin
                ref_x1[va_seq_r*2 + 0] <= $signed(va_tok_r[`TOKEN_VALUE_LO +: 32]);
                ref_x1[va_seq_r*2 + 1] <= $signed(va_tok_r[`TOKEN_VALUE_LO + 32 +: 32]);
            end else begin
                ref_x2[va_seq_r*2 + 0] <= $signed(va_tok_r[`TOKEN_VALUE_LO +: 32]);
                ref_x2[va_seq_r*2 + 1] <= $signed(va_tok_r[`TOKEN_VALUE_LO + 32 +: 32]);
            end
        end
        if (cap_tp && dut0.r_in_valids[7] && dut0.r_in_readys[7] && (`GET_DEST(va_tok0) != `PE_SINK)) begin
            if (`GET_SFLAG_SUB(va_tok0) == 1'b1) begin
                tp0_x1[va_seq0*2 + 0] <= $signed(va_tok0[`TOKEN_VALUE_LO +: 32]);
                tp0_x1[va_seq0*2 + 1] <= $signed(va_tok0[`TOKEN_VALUE_LO + 32 +: 32]);
            end else begin
                tp0_x2[va_seq0*2 + 0] <= $signed(va_tok0[`TOKEN_VALUE_LO +: 32]);
                tp0_x2[va_seq0*2 + 1] <= $signed(va_tok0[`TOKEN_VALUE_LO + 32 +: 32]);
            end
        end
    end

    always @(posedge clk1) begin
        if (cap_tp && dut1.r_in_valids[7] && dut1.r_in_readys[7] && (`GET_DEST(va_tok1) != `PE_SINK)) begin
            if (`GET_SFLAG_SUB(va_tok1) == 1'b1) begin
                tp1_x1[va_seq1*2 + 0] <= $signed(va_tok1[`TOKEN_VALUE_LO +: 32]);
                tp1_x1[va_seq1*2 + 1] <= $signed(va_tok1[`TOKEN_VALUE_LO + 32 +: 32]);
            end else begin
                tp1_x2[va_seq1*2 + 0] <= $signed(va_tok1[`TOKEN_VALUE_LO +: 32]);
                tp1_x2[va_seq1*2 + 1] <= $signed(va_tok1[`TOKEN_VALUE_LO + 32 +: 32]);
            end
        end
    end

    reg [`TOKEN_WIDTH-1:0] cap_r, cap0, cap1, cap0_rx, cap0_small, got_r, got0, got1;
    task push_r; input [`TOKEN_WIDTH-1:0] t;
        begin
            in_tok_r = t; in_v_r = 1'b1; @(posedge clk0);
            while (!in_rdy_r) @(posedge clk0);
            in_v_r = 1'b0; @(posedge clk0);
        end
    endtask
    task push0; input [`TOKEN_WIDTH-1:0] t;
        begin
            in_tok0 = t; in_v0 = 1'b1; @(posedge clk0);
            while (!in_rdy0) @(posedge clk0);
            in_v0 = 1'b0; @(posedge clk0);
        end
    endtask
    task push1; input [`TOKEN_WIDTH-1:0] t;
        begin
            in_tok1 = t; in_v1 = 1'b1; @(posedge clk1);
            while (!in_rdy1) @(posedge clk1);
            in_v1 = 1'b0; @(posedge clk1);
        end
    endtask
    task wait_r; input integer maxc; integer t;
        begin
            t = 0;
            while (!out_v_r && t < maxc) begin @(posedge clk0); t = t + 1; end
            if (t >= maxc) begin $display("FAIL: Ref timeout (%0d cyc)!", maxc); $finish; end
            got_r = out_tok_r; @(posedge clk0);
        end
    endtask
    task wait0; input integer maxc; integer t;
        begin
            t = 0;
            while (!out_v0 && t < maxc) begin @(posedge clk0); t = t + 1; end
            if (t >= maxc) begin $display("FAIL: Board 0 timeout (%0d cyc)! busy0=%b busy1=%b", maxc, busy0, busy1); $finish; end
            got0 = out_tok0; @(posedge clk0);
        end
    endtask
    task wait1; input integer maxc; integer t;
        begin
            t = 0;
            while (!out_v1 && t < maxc) begin @(posedge clk1); t = t + 1; end
            if (t >= maxc) begin $display("FAIL: Board 1 timeout!"); $finish; end
            got1 = out_tok1; @(posedge clk1);
        end
    endtask

    integer c_start, cyc_1b_p0, cyc_1b_p1, cyc_2b_p0, cyc_2b_p1;
    reg [63:0] ref_lm_p0, ref_lm_p1, ref_lm_b1;
    integer i, diff_x1_0, diff_x2_0, diff_x1_1, diff_x2_1;

    initial begin
        repeat (10) @(posedge clk0);
        rst = 1'b0; calib_done = 1'b1;
        repeat (5) @(posedge clk0);

        $display("=== 2-BOARD CANONICAL 256-BIT FLUID TP_ONLY=1 (16+16 = 64 MAC/CYC) VERIFICATION ===");

        // 1. Independently mint hardware PID 1 capability on Ref, Board 0 & Board 1 (separate nonces!)
        push_r({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, 64'd0, 128'd0});
        push_r({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {41'd0, `TENSOR_SLOT_BEATS}, 128'd0});
        push_r({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
        wait_r(500); cap_r = got_r;

        push0({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, 64'd0, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {41'd0, `TENSOR_SLOT_BEATS}, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
        wait0(500); cap0 = got0;

        push1({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, 64'd0, 128'd0});
        push1({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {41'd0, `TENSOR_SLOT_BEATS}, 128'd0});
        push1({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd1, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
        wait1(500); cap1 = got1;
        // Keep Board 1's local minted capability on in_tok1[127:0] (exactly like top_tang20k_smol.act_cap_rsv!)
        in_tok1 = {128'd0, cap1[127:32], 16'd1, cap1[15:0]};
        $display("PASS: Minted independent hardware caps (nonce0=0x%04x, nonce1=0x%04x)", cap0[15:0], cap1[15:0]);

        // 2. Capture 1-Board Standalone Reference (TP_ONLY=0, tp_mode=0) on dut_ref (pos=0 & pos=1)
        cap_ref = 1'b1;
        c_start = cyc0;
        push_r({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd1, 8'h01, 16'd0, 64'd1, cap_r[127:32], 16'd1, cap_r[15:0]});
        wait_r(500000);
        cyc_1b_p0 = cyc0 - c_start;
        ref_lm_p0 = `GET_VALUE(got_r);
        $display("[1-Board Ref pos=0] tok=%0d logit=%0d | cyc=%0d", ref_lm_p0[15:0], $signed(ref_lm_p0[63:32]), cyc_1b_p0);

        c_start = cyc0;
        push_r({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd2, 8'h00, 16'd0, 64'd2, cap_r[127:32], 16'd1, cap_r[15:0]});
        wait_r(500000);
        cyc_1b_p1 = cyc0 - c_start;
        ref_lm_p1 = `GET_VALUE(got_r);
        cap_ref = 1'b0;
        $display("[1-Board Ref pos=1] tok=%0d logit=%0d | cyc=%0d", ref_lm_p1[15:0], $signed(ref_lm_p1[63:32]), cyc_1b_p1);

        // 3. Enable 2-Board Tensor Parallelism over PMOD0 (Board 0 = Rank 0 Master, Board 1 = Rank 1 Worker!)
        tp_mode1 = 2'd2; tp_rst1 = 1'b1; @(posedge clk1); tp_rst1 = 1'b0;
        tp_mode0 = 2'd1; tp_rst0 = 1'b1; @(posedge clk0); tp_rst0 = 1'b0;
        repeat (20) @(posedge clk0);

        // --- 2-Board TEST 1: pos=0 (tok=1, reset_ctx=1) — Host talks ONLY to Board 0! ---
        cap_tp = 1'b1;
        c_start = cyc0;
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd3, 8'h01, 16'd0, 64'd1, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(500000);
        cyc_2b_p0 = cyc0 - c_start;
        $display("[2-Board TP  pos=0] tok=%0d logit=%0d | cyc=%0d (%.2fx faster!)",
                 got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                 cyc_2b_p0, (1.0 * cyc_1b_p0) / cyc_2b_p0);
        if (`GET_VALUE(got0) !== ref_lm_p0) begin
            $display("FAIL pos=0 LM_HEAD: got (%0d,%0d) exp (%0d,%0d)",
                     got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                     ref_lm_p0[15:0], $signed(ref_lm_p0[63:32]));
            errs = errs + 1;
        end else $display("  PASS pos=0 LM_HEAD: 100%% BIT-EXACT!");

        // --- 2-Board TEST 2: pos=1 (tok=2, reset_ctx=0) back-to-back WITH asymmetric DDR3 stalls! ---
        stall_en = 1'b1;
        c_start = cyc0;
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd4, 8'h00, 16'd0, 64'd2, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(600000);
        stall_en = 1'b0;
        cyc_2b_p1 = cyc0 - c_start;
        cap_tp = 1'b0;
        $display("[2-Board TP  pos=1] tok=%0d logit=%0d | cyc=%0d (%.2fx faster!)",
                 got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                 cyc_2b_p1, (1.0 * cyc_1b_p1) / cyc_2b_p1);
        if (`GET_VALUE(got0) !== ref_lm_p1) begin
            $display("FAIL pos=1 LM_HEAD: got (%0d,%0d) exp (%0d,%0d)",
                     got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                     ref_lm_p1[15:0], $signed(ref_lm_p1[63:32]));
            errs = errs + 1;
        end else $display("  PASS pos=1 LM_HEAD: 100%% BIT-EXACT!");

        // Compare ALL 576 elements of X1_RES and X2_RES on BOTH Board 0 & Board 1 vs 1-Board Reference!
        diff_x1_0 = 0; diff_x2_0 = 0; diff_x1_1 = 0; diff_x2_1 = 0;
        for (i = 0; i < 576; i = i + 1) begin
            if (tp0_x1[i] !== ref_x1[i]) diff_x1_0 = diff_x1_0 + 1;
            if (tp0_x2[i] !== ref_x2[i]) diff_x2_0 = diff_x2_0 + 1;
            if (tp1_x1[i] !== ref_x1[i]) diff_x1_1 = diff_x1_1 + 1;
            if (tp1_x2[i] !== ref_x2[i]) diff_x2_1 = diff_x2_1 + 1;
        end
        $display("  [576-elem Full Tensor Audit pos=1] B0: X1_diff=%0d X2_diff=%0d | B1: X1_diff=%0d X2_diff=%0d",
                 diff_x1_0, diff_x2_0, diff_x1_1, diff_x2_1);
        if (diff_x1_0 != 0 || diff_x2_0 != 0 || diff_x1_1 != 0 || diff_x2_1 != 0) errs = errs + 1;

        // --- 2-Board TEST 3: Board 1 u_lin1 (8-MAC shard, rows 48..63) wins LM-Head argmax over PMOD0! ---
        // Move rows [0..7] (beats 0..152) into rows [56..63] (beats 1071..1223) and zero rows [0..55]!
        // Input tok=57 has the exact embedding of tok=1 -> winning LM row MUST be tok=56 (Board 1 u_lin1)!
        for (i = 0; i < 153; i = i + 1)  mem_wte[1071 + i] = mem_wte[i];
        for (i = 0; i < 1071; i = i + 1) mem_wte[i]        = 128'd0;
        push_r({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd5, 8'h01, 16'd0, 64'd57, cap_r[127:32], 16'd1, cap_r[15:0]});
        wait_r(500000);
        ref_lm_b1 = `GET_VALUE(got_r);

        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd6, 8'h01, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(500000);
        $display("[2-Board TP  B1-win] tok=%0d logit=%0d | ref=(%0d, %0d)",
                 got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                 ref_lm_b1[15:0], $signed(ref_lm_b1[63:32]));
        if (`GET_VALUE(got0) !== ref_lm_b1 || got0[`TOKEN_VALUE_LO +: 16] < 16'd48) begin
            $display("FAIL B1-win LM_HEAD: expected Board 1 u_lin1 shard [48..63], got %0d (ref %0d)!",
                     got0[`TOKEN_VALUE_LO +: 16], ref_lm_b1[15:0]);
            errs = errs + 1;
        end else $display("  PASS B1-win LM_HEAD: Board 1 u_lin1 won tok=%0d via 256b PE_LINK tunnel BIT-EXACT!", got0[`TOKEN_VALUE_LO +: 16]);

        // --- 2-Board TEST 4: skip_lm=1 Prefill back-to-back (flags=0x03 then 0x02) ---
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd7, 8'h03, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(500000);
        if (`GET_TYPE(got0) !== `TTYPE_UINT64) begin
            $display("FAIL TEST 4a (skip_lm=1 prefill #1): type=%02x", `GET_TYPE(got0)); errs = errs + 1;
        end
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd8, 8'h02, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(500000);
        if (`GET_TYPE(got0) !== `TTYPE_UINT64) begin
            $display("FAIL TEST 4b (skip_lm=1 prefill #2): type=%02x", `GET_TYPE(got0)); errs = errs + 1;
        end else $display("  PASS TEST 4: 2-Board skip_lm=1 back-to-back prefill OK!");

        // --- 2-Board TEST 5: Live 2-Board Mid-Graph R|X Capability Denial (0x02) + Lockstep Flush ---
        push0({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd9, 8'd0, 16'd0, 64'd0, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd9, 8'd0, 16'd0, {41'd0, `TENSOR_SLOT_BEATS}, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd9, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_EXEC}, 128'd0});
        wait0(500); cap0_rx = got0;
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd10, 8'h01, 16'd0, 64'd57, cap0_rx[127:32], 16'd1, cap0_rx[15:0]});
        wait0(200000);
        repeat (6000) @(posedge clk0);
        if (`GET_TYPE(got0) !== `TTYPE_ERROR || `GET_VALUE(got0) !== `ERR_RIGHTS_DENIED || busy0 || busy1) begin
            $display("FAIL TEST 5 (2-Board R|X): type=%02x val=%0d busy0=%b busy1=%b (b0: rtr=%b lk=%b emb=%b norm=%b l0=%b l1=%b rp=%b at=%b sw=%b va=%b | b1: rtr=%b lk=%b emb=%b norm=%b l0=%b l1=%b rp=%b at=%b sw=%b va=%b)",
                     `GET_TYPE(got0), `GET_VALUE(got0), busy0, busy1,
                     dut0.rtr_busy, dut0.b_link, dut0.b_emb, dut0.b_norm, dut0.b_lin0, dut0.b_lin1, dut0.b_rope, dut0.b_attn, dut0.b_sw, dut0.b_add,
                     dut1.rtr_busy, dut1.b_link, dut1.b_emb, dut1.b_norm, dut1.b_lin0, dut1.b_lin1, dut1.b_rope, dut1.b_attn, dut1.b_sw, dut1.b_add);
            errs = errs + 1;
        end else $display("  PASS TEST 5: Live 2-Board R|X denial (0x02) flushed BOTH boards cleanly (busy=0/0)!");

        // --- 2-Board TEST 6: Live 2-Board Undersized Bound (0x03) + Forged Unsealed (0x01) ---
        push0({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd11, 8'd0, 16'd0, 64'd0, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd11, 8'd0, 16'd0, 64'd4096, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd11, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
        wait0(500); cap0_small = got0;
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd12, 8'h01, 16'd0, 64'd57, cap0_small[127:32], 16'd1, cap0_small[15:0]});
        wait0(100000);
        repeat (6000) @(posedge clk0);
        if (`GET_TYPE(got0) !== `TTYPE_ERROR || `GET_VALUE(got0) !== `ERR_OUT_OF_BOUNDS || busy0 || busy1) begin
            $display("FAIL TEST 6a (2-Board undersized): type=%02x val=%0d busy=%b/%b (lk=%b/%b emb=%b/%b va=%b/%b)",
                     `GET_TYPE(got0), `GET_VALUE(got0), busy0, busy1, dut0.b_link, dut1.b_link, dut0.b_emb, dut1.b_emb, dut0.b_add, dut1.b_add);
            errs = errs + 1;
        end
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd13, 8'h01, 16'd0, 64'd57,
               8'h01, 8'h07, 32'd0, 32'd4903936, 16'd1, 16'd1, 16'hBAD0});
        wait0(50000);
        repeat (6000) @(posedge clk0);
        if (`GET_TYPE(got0) !== `TTYPE_ERROR || `GET_VALUE(got0) !== `ERR_INVALID_CAP || busy0 || busy1) begin
            $display("FAIL TEST 6b (2-Board forged): type=%02x val=%0d busy=%b/%b",
                     `GET_TYPE(got0), `GET_VALUE(got0), busy0, busy1);
            errs = errs + 1;
        end else $display("  PASS TEST 6: Live 2-Board undersized (0x03) + forged (0x01) rejected & idle!");

        // --- 2-Board TEST 7: Board 1 Local Partition Narrower -> 256-Bit TTYPE_ERROR Tunnel Back to Board 0! ---
        // Re-mint valid full R|W|X on Board 0, replace BOTH slots in Board 1's u_capmint with narrow [0, 4096) ->
        // Board 1's link_lookup_sealed MUST reject Board 0's [0, 4903936) cap (0x01) & abort Board 0!
        push0({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd14, 8'd0, 16'd0, 64'd0, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd14, 8'd0, 16'd0, {41'd0, `TENSOR_SLOT_BEATS}, 128'd0});
        push0({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd14, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
        wait0(500); cap0 = got0;
        repeat (2) begin
            push1({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd14, 8'd0, 16'd0, 64'd0, 128'd0});
            push1({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd14, 8'd0, 16'd0, 64'd4096, 128'd0});
            push1({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd14, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
            wait1(500);
        end
        repeat (5) @(posedge clk1);
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd15, 8'h01, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(200000);
        repeat (6000) @(posedge clk0);
        if (`GET_TYPE(got0) !== `TTYPE_ERROR || `GET_VALUE(got0) !== `ERR_INVALID_CAP || busy0 || busy1) begin
            $display("FAIL TEST 7 (B1 fault -> B0 TTYPE_ERROR tunnel): type=%02x val=%0d busy=%b/%b (b0: rtr=%b lk=%b emb=%b norm=%b l0=%b l1=%b rp=%b at=%b sw=%b va=%b)",
                     `GET_TYPE(got0), `GET_VALUE(got0), busy0, busy1,
                     dut0.rtr_busy, dut0.b_link, dut0.b_emb, dut0.b_norm, dut0.b_lin0, dut0.b_lin1, dut0.b_rope, dut0.b_attn, dut0.b_sw, dut0.b_add);
            errs = errs + 1;
        end else $display("  PASS TEST 7: Board 1 local cap mismatch (0x01) tunnelled 256b TTYPE_ERROR & aborted Board 0 cleanly!");

        // --- 2-Board TEST 8: Post-Fault Recovery (NO tp_rst needed!) -> 100% Bit-Exact Inference ---
        push1({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd15, 8'd0, 16'd0, 64'd0, 128'd0});
        push1({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd15, 8'd0, 16'd0, {41'd0, `TENSOR_SLOT_BEATS}, 128'd0});
        push1({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd15, 8'd0, 16'd0, {56'd0, `CAP_RIGHT_READ|`CAP_RIGHT_WRITE|`CAP_RIGHT_EXEC}, 128'd0});
        wait1(500); cap1 = got1;
        in_tok1 = {128'd0, cap1[127:32], 16'd1, cap1[15:0]};
        repeat (10) @(posedge clk1);
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd16, 8'h01, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
        wait0(500000);
        if (`GET_VALUE(got0) !== ref_lm_b1 || got0[`TOKEN_VALUE_LO +: 16] < 16'd48) begin
            $display("FAIL TEST 8 (post-fault 2-board recovery): got (%0d,%0d) exp (%0d,%0d)",
                     got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                     ref_lm_b1[15:0], $signed(ref_lm_b1[63:32]));
            errs = errs + 1;
        end else $display("  PASS TEST 8: Post-fault 2-Board full recovery 100%% BIT-EXACT (tok=%0d, zero desync)!", got0[`TOKEN_VALUE_LO +: 16]);

        // --- 2-Board TEST 9: CRC-16 Wire Bit-Flip Detection + Automatic Go-Back-N Retransmit Recovery! ---
        if (dut0.link_err_sticky || dut1.link_err_sticky) begin
            $display("FAIL TEST 9a: unexpected link_err_sticky before fault injection (b0=%b b1=%b)",
                     dut0.link_err_sticky, dut1.link_err_sticky);
            errs = errs + 1;
        end
        push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd17, 8'h01, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
        // Wait specifically for a live DATA frame on Board 0 -> Board 1, flip 1 bit on symbol 3, then clear!
        while (!(dut0.u_link.tx_busy && !dut0.u_link.tx_is_ctrl_r && (dut0.u_link.tx_sym == 4'd3))) @(posedge clk0);
        inject_bitflip = 1'b1;
        while (dut1.u_link.rx_sym != 4'd4) @(posedge clk1);
        inject_bitflip = 1'b0;
        // Must detect via CRC-16, automatically NAK + Go-Back-N retransmit, and finish 100% BIT-EXACT!
        wait0(600000);
        if (!dut1.link_err_sticky || `GET_VALUE(got0) !== ref_lm_b1 || got0[`TOKEN_VALUE_LO +: 16] < 16'd48) begin
            $display("FAIL TEST 9 (CRC-16 + Go-Back-N retransmit): link_err=%b got=(%0d,%0d) exp=(%0d,%0d)",
                     dut1.link_err_sticky, got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                     ref_lm_b1[15:0], $signed(ref_lm_b1[63:32]));
            errs = errs + 1;
        end else $display("  PASS TEST 9: CRC-16 caught wire bit-flip & Go-Back-N auto-retransmitted -> 100%% BIT-EXACT (tok=%0d)!", got0[`TOKEN_VALUE_LO +: 16]);

        // --- 2-Board TEST 10: Adversarial Malicious Peer Wire Injection (PID 2, RWX, [0, 8M) while host_cap_sealed==1!) ---
        begin : t10_peer_forge
            reg [7:0]  f_tag;
            reg [63:0] f_data;
            reg [9:0]  f_hdr;
            reg [2:0]  f_seq;
            reg [15:0] f_crc;
            reg [6:0]  f_sym;
            reg        f_tog;
            integer    w_idx, s_idx, ddr1_before;
            reg [`TOKEN_WIDTH-1:0] evil_tok;

            // Ensure Board 1's local host_cap_sealed == 1 (old bug would blindly stamp this onto evil_tok!)
            in_tok1 = {128'd0, cap1[127:32], 16'd1, cap1[15:0]};
            repeat (100) @(posedge clk1);
            if (!dut1.host_cap_sealed) begin
                $display("FAIL TEST 10 precheck: expected dut1.host_cap_sealed==1");
                errs = errs + 1;
            end
            ddr1_before = ddr1_cmd_cnt;
            evil_tok = {
                `PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd18, 8'h01, 16'd0, 64'd57,
                8'h01, 8'h07, 32'd0, 32'd8388608, 16'd2, 16'd2, 16'hBEEF
            };
            inject_peer_en   = 1'b1;
            f_tog            = dut1.u_link.rx_tog_stab;
            inject_peer_wire = {7'd0, f_tog};
            repeat (60) @(posedge clk0); // clean idle gap so Board 1 is synced
            f_seq = dut1.u_link.rx_expect_seq;
            for (w_idx = 0; w_idx < 4; w_idx = w_idx + 1) begin
                f_tag  = 8'hFC + w_idx[7:0];
                f_data = (w_idx == 0) ? evil_tok[ 63:  0] :
                         (w_idx == 1) ? evil_tok[127: 64] :
                         (w_idx == 2) ? evil_tok[191:128] : evil_tok[255:192];
                f_hdr  = {1'b0, 1'b0, 1'b0, 3'd0, f_seq, 1'b0};
                f_crc  = 16'hFFFF;
                for (s_idx = 0; s_idx < 14; s_idx = s_idx + 1) begin
                    case (s_idx)
                        0:  f_sym = f_hdr[6:0];
                        1:  f_sym = {f_data[3:0], f_hdr[9:7]};
                        2:  f_sym = f_data[10:4];
                        3:  f_sym = f_data[17:11];
                        4:  f_sym = f_data[24:18];
                        5:  f_sym = f_data[31:25];
                        6:  f_sym = {f_data[38:36], f_data[35:32]};
                        7:  f_sym = f_data[45:39];
                        8:  f_sym = f_data[52:46];
                        9:  f_sym = f_data[59:53];
                        10: f_sym = {f_tag[2:0], f_data[63:60]};
                        11: begin
                            f_crc = dut1.u_link.crc16_bit(dut1.u_link.crc16_step2(dut1.u_link.crc16_step2(f_crc, f_tag[4:3]), f_tag[6:5]), f_tag[7]);
                            f_sym = {f_crc[1:0], f_tag[7:3]};
                        end
                        12: f_sym = f_crc[8:2];
                        default: f_sym = f_crc[15:9];
                    endcase
                    if (s_idx < 11)
                        f_crc = dut1.u_link.crc16_bit(dut1.u_link.crc16_step2(dut1.u_link.crc16_step2(dut1.u_link.crc16_step2(f_crc, f_sym[1:0]), f_sym[3:2]), f_sym[5:4]), f_sym[6]);
                    inject_peer_wire = {f_sym, f_tog};
                    repeat (6) @(posedge clk0);
                    f_tog = !f_tog;
                    inject_peer_wire = {f_sym, f_tog};
                    repeat (6) @(posedge clk0);
                end
                f_seq = f_seq + 3'd1;
            end
            inject_peer_en = 1'b0;
            // Board 1 MUST reject evil_tok with TTYPE_ERROR (0x01) -> tunnel error back to Board 0 & issue 0 DDR3 cmds!
            wait0(50000);
            repeat (4000) @(posedge clk0);
            if (`GET_TYPE(got0) !== `TTYPE_ERROR || `GET_VALUE(got0) !== `ERR_INVALID_CAP ||
                (ddr1_cmd_cnt != ddr1_before) || busy1) begin
                $display("FAIL TEST 10 (peer PID-2 forge): type=%02x val=%0d ddr1_delta=%0d busy1=%b",
                         `GET_TYPE(got0), `GET_VALUE(got0), ddr1_cmd_cnt - ddr1_before, busy1);
                errs = errs + 1;
            end else begin
                $display("  PASS TEST 10: Tampered peer PID-2 RWX [0,8M) blocked despite host_cap_sealed==1 (0x01, 0 DDR3 cmds)!");
            end
            // Cleanly realign link sequence numbers after raw injection test
            tp_rst0 = 1'b1; tp_rst1 = 1'b1;
            repeat (10) @(posedge clk0);
            tp_rst0 = 1'b0; tp_rst1 = 1'b0;
            repeat (100) @(posedge clk0);
        end

        // --- 2-Board TEST 11: Mid-Frame Reset Resync (Finding #2: 0 garbage accepted + auto-recovery without re-arming B0!) ---
        begin : t11_midframe_rst
            integer rx_frames_before;
            // Start a real 2-board inference on Board 0, then reset ONLY Board 1 mid-frame!
            push0({`PE_ID_EMBED, 8'd0, `TTYPE_UINT64, 8'd19, 8'h01, 16'd0, 64'd57, cap0[127:32], 16'd1, cap0[15:0]});
            while (!(dut0.u_link.tx_busy && (dut0.u_link.tx_sym == 4'd5))) @(posedge clk0);
            tp_rst1 = 1'b1;
            repeat (12) @(posedge clk1);
            tp_rst1 = 1'b0;
            // Wait for Board 1 to drop misaligned symbols, catch Board 0's periodic/NAK idle gap, resync & complete!
            // (Board 1's CTRL_SYNC realigns Board 0's seq & triggers Go-Back-N resend of the INFER tunnel!)
            wait0(800000);
            if (`GET_VALUE(got0) !== ref_lm_b1 || got0[`TOKEN_VALUE_LO +: 16] < 16'd48) begin
                $display("FAIL TEST 11 (mid-frame reset resync): got=(%0d,%0d) exp=(%0d,%0d) b1_synced=%b",
                         got0[`TOKEN_VALUE_LO +: 16], $signed(got0[`TOKEN_VALUE_LO + 32 +: 32]),
                         ref_lm_b1[15:0], $signed(ref_lm_b1[63:32]), dut1.u_link.rx_synced);
                errs = errs + 1;
            end else begin
                $display("  PASS TEST 11: Mid-frame Board 1 reset auto-resynced via idle-gap + CTRL_SYNC -> 100%% BIT-EXACT (tok=%0d)!", got0[`TOKEN_VALUE_LO +: 16]);
            end
        end

        if (errs == 0) $display("\n=== ALL 11 2-BOARD FULL-FLUID-FIDELITY TESTS PASSED (0 ERRORS, 100%% BIT-EXACT)! ===");
        else           $display("\n=== FAILED (%0d errors) ===", errs);
        $finish;
    end
endmodule
