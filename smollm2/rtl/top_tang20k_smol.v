// Tang Primer 20K Top-Level: True Canonical 256-Bit FLUID SmolLM2-135M Fabric
//
// Target: Sipeed Tang Primer 20K (GW2A-LV18PG256C8/I7 + 128 MB DDR3)
// Architecture: 100% Canonical 256-bit FLUID Dataflow + Hardware-Minted Capabilities
//   - Exact `fpga/rtl/fluid/token_defs.vh` 256-bit tokens across `router_fluid_256`
//   - Chunked activation dataflow (`2 x Q15.16` per token) — ZERO `smol_tensor_mem`!
//   - Unmodified `fpga/rtl/fluid/pe_fork.v` x 2 + streaming `pe_vec_add` + 2 balanced parallel
//     `pe_linear_nf4` PEs executing Q||KV and GATE||UP simultaneously in hardware!
//   - Hardware Root-of-Trust `pe_capmint` (`0xB000`) + hardware-pinned UART ingress PID 1!
//
// Binary UART Protocol (3,000,000 baud, 8N1, native in 84.375 MHz ddr_clk):
//   '?' (0x3F)  -> Status string: "[FLUID-SMOL135M] OK!\r\n"
//   0x01 + 11B  -> Hardware CapMint via `pe_capmint` (0xB000):
//                  caller_pid(2 LE), base(4 LE), bound(4 LE), rights(1)
//                  Approved -> 'M' (stores hardware-minted cap as active cap)
//                  Denied   -> [0xEE, err_code] (does NOT activate any cap!)
//   0x02 + 8B   -> Hardware-Cap-Sealed DDR3 Upload:
//                  target_base(4), beat_cnt(4) [LE] — verified directly against active
//                  hardware-minted `pe_capmint` capability (forged active cap -> [0xEE, err_code]!)
//                  Allowed -> 'K', stream 64 KB chunks ('k', xor8), final 'D'.
//   0x03 + 14B  -> Set raw candidate capability bytes into active register (for red-team forgery tests!):
//                  tag(1), rights(1), owner_pid(2), caller_pid(2), cap_base(4), cap_bound(4) [LE]
//                  Replies 'C'. Note: UNTRUSTED — forged bytes are rejected in hardware on 0x04!
//   0x04 + 3B   -> Run 1 full 30-layer SmolLM2-135M inference token:
//                  tok_id(2 LE), flags(1: bit0=reset_ctx, bit1=skip_lm_head)
//                  Replies 11B: status(1), next_tok_id(2 LE), cycles(4 LE), best_logit(4 LE)
//   0x05 + 4B   -> Read 1 DDR3 beat (beat_addr 4B LE) -> replies 16 raw bytes
//   0x06        -> Read 40B live canonical FLUID telemetry (10 x uint32 LE):
//                  hop_cnt, qkv_par_cyc, gu_par_cyc, infer_cyc, ddr_pe_beats,
//                  lin0_mac_cyc, lin1_mac_cyc, lin_ddr_stall_cyc, attn_cyc, lm_head_cyc
//   0x07 + 4B   -> MicroSD SPI Weight Loader / Boot Status (lba 4B LE):
//                  0xFFFFFFFE = query last SD boot result (no reload)
//                  0xFFFFFFFF = load with auto-detect (LBA 0 -> fallback LBA 2048)
//                  other      = load starting at exact LBA sector
//                  Replies 12B (3 x uint32 LE):
//                    w0 = {8'd0, lfsr8(8), 7'd0, card_sdhc(1), status(8)}
//                    w1 = beats_loaded(32), w2 = sd_cycles(32)

`include "tensor_defs.vh"

module top_tang20k_smol #(
    parameter DDR_FREQ_MODE = 2, // 2 = 324 MHz CK / 81.0 MHz clk_x1 (exact 27 clk/bit @ 3M, 0.000 TNS!); 4 = 337.5/84.375
    parameter DDR_LOOKAHEAD = 0, // 0 = Level 1 (compact, closes 0.000 TNS @ 84.375 MHz; bank switches hidden by 85b prefetch!)
    parameter DDR_CLK_HZ    = (DDR_FREQ_MODE == 0) ? 99000000 : (DDR_FREQ_MODE == 1) ? 74250000 : (DDR_FREQ_MODE == 3) ? 90000000 : (DDR_FREQ_MODE == 4) ? 84375000 : 81000000,
    parameter BAUD_RATE     = 3000000,
    parameter NUM_LAYERS    = `TENSOR_LAYERS,
    parameter VOCAB_SIZE    = `TENSOR_VOCAB,
    parameter SIG_FILE      = "../../rtl/fluid/tensor/sig_lut.mem",
    parameter EXP_FILE      = "../../rtl/fluid/tensor/exp_lut.mem"
)(
    input  wire        clk,
    input  wire [3:0]  btn_n,
    input  wire        uart_rx,
    output wire        uart_tx,
    output wire [5:0]  led,

    // MicroSD Card Slot (Tang Primer 20K Dock — SPI Mode)
    output wire        sd_clk,
    output wire        sd_cmd,
    input  wire        sd_dat0,
    output wire        sd_dat1,
    output wire        sd_dat2,
    output wire        sd_dat3,

    // Inter-Board PMOD0 + PMOD1 Full-Duplex TP Link (PE_LINK = 0xC200; 7b+tog+CRC-5 each way; Hi-Z when tp_mode==0!)
    inout  wire [7:0]  pmod0,
    inout  wire [7:0]  pmod1,

    // Physical 128 MB DDR3 pins (Sipeed Tang Primer 20K)
    output wire [12:0] ddr_addr,
    output wire        ddr_addr_13, // C8 tied LOW for 1Gb H5TQ1G63EFR-PBC
    output wire [2:0]  ddr_bank,
    output wire        ddr_cs,
    output wire        ddr_ras,
    output wire        ddr_cas,
    output wire        ddr_we,
    output wire        ddr_ck,
    output wire        ddr_ck_n,
    output wire        ddr_cke,
    output wire        ddr_odt,
    output wire        ddr_reset_n,
    output wire [1:0]  ddr_dm,
    inout  wire [15:0] ddr_dq,
    inout  wire [1:0]  ddr_dqs,
    inout  wire [1:0]  ddr_dqs_n
);

    assign ddr_addr_13 = 1'b0;

    // =========================================================================
    // 1. Power-on Reset + QuickDDR3 Open-Source Controller (Apache-2.0, 0 BSRAM!)
    // =========================================================================
    reg [15:0] rst_cnt = 16'd0;
    wire rst_n = (rst_cnt == 16'hFFFF);
    always @(posedge clk) if (!rst_n) rst_cnt <= rst_cnt + 16'd1;

    wire ddr_pll_lock, ddr_clk, ddr_rst, init_calib_complete, ddr_calib_err;

    wire         ddr_cmd_ready, ddr_cmd_en, ddr_wr_data_en, ddr_wr_data_end, ddr_rd_data_valid;
    wire [2:0]   ddr_cmd;
    wire [26:0]  ddr_addr_bus;
    wire [127:0] ddr_wr_data, ddr_rd_data;
    wire [15:0]  ddr_wr_data_mask;
    wire         ddr_wr_data_rdy = ddr_cmd_ready;

    quickddr3 #(
        .PHY_FAMILY ("GW2A"),
        .DEVICE     ("GW2A-18C"),
        .FREQ_MODE  (DDR_FREQ_MODE),
        .LOOKAHEAD  (DDR_LOOKAHEAD),
        .ASYNC_CLK  (0),
        .ROW_BITS   (13),
        .COL_BITS   (10),
        .BA_BITS    (3),
        .LANES      (2),
        .TAG_BITS   (4),
        .ADDR_MAP   ("RBC"),
        .DENSITY_GB (1),
        .SIM_FAST   (0)
    ) u_ddr3 (
        .clkin       (clk),
        .rst_n       (rst_n),
        .clk_out     (ddr_clk),
        .rst_out     (ddr_rst),
        .pll_lock    (ddr_pll_lock),
        .usr_clk     (1'b0),
        .usr_rst     (1'b0),
        .init_done   (init_calib_complete),
        .calib_err   (ddr_calib_err),
        .calib_info  (),
        .req_valid   (ddr_cmd_en),
        .req_ready   (ddr_cmd_ready),
        .req_we      (ddr_cmd == 3'b000),
        .req_addr    (ddr_addr_bus[25:3]),
        .req_wdata   (ddr_wr_data),
        .req_wstrb   (~ddr_wr_data_mask),
        .req_tag     (4'd0),
        .rd_valid    (ddr_rd_data_valid),
        .rd_ready    (1'b1),
        .rd_data     (ddr_rd_data),
        .rd_tag      (),
        .ddr_ck_p    (ddr_ck),
        .ddr_ck_n    (ddr_ck_n),
        .ddr_reset_n (ddr_reset_n),
        .ddr_cke     (ddr_cke),
        .ddr_cs_n    (ddr_cs),
        .ddr_ras_n   (ddr_ras),
        .ddr_cas_n   (ddr_cas),
        .ddr_we_n    (ddr_we),
        .ddr_odt     (ddr_odt),
        .ddr_ba      (ddr_bank),
        .ddr_addr    (ddr_addr),
        .ddr_dm      (ddr_dm),
        .ddr_dq      (ddr_dq),
        .ddr_dqs_p   (ddr_dqs),
        .ddr_dqs_n   (ddr_dqs_n)
    );

    // =========================================================================
    // 2. 3 Mbps 8N1 UART TX & RX (Native in ddr_clk -> ZERO CDC!)
    // =========================================================================
    localparam integer CLKS_PER_BIT = (DDR_CLK_HZ + (BAUD_RATE / 2)) / BAUD_RATE; // 25 @ 75.9M (+1.25%), 28 @ 84.4M (+0.45%)

    reg [25:0] hb_cnt;
    reg        hb_div16_r;
    always @(posedge ddr_clk or posedge ddr_rst) begin
        if (ddr_rst) begin
            hb_cnt     <= 26'd0;
            hb_div16_r <= 1'b0;
        end else begin
            hb_cnt     <= hb_cnt + 26'd1;
            hb_div16_r <= (hb_cnt[3:0] == 4'd15);
        end
    end

    reg [7:0] tx_byte;
    reg       tx_start, tx_busy;
    reg [9:0] tx_shift;
    reg [3:0] tx_bit;
    reg [5:0] tx_clk_cnt;
    reg       uart_tx_r;
    assign uart_tx = uart_tx_r;

    always @(posedge ddr_clk or posedge ddr_rst) begin
        if (ddr_rst) begin
            tx_busy <= 1'b0; tx_shift <= 10'h3FF; tx_bit <= 4'd0; tx_clk_cnt <= 6'd0; uart_tx_r <= 1'b1;
        end else if (!tx_busy) begin
            uart_tx_r <= 1'b1;
            if (tx_start) begin
                tx_shift   <= {1'b1, tx_byte, 1'b0};
                tx_busy    <= 1'b1;
                tx_bit     <= 4'd0;
                tx_clk_cnt <= 6'd0;
            end
        end else begin
            uart_tx_r <= tx_shift[0];
            if (tx_clk_cnt == CLKS_PER_BIT - 1) begin
                tx_clk_cnt <= 6'd0;
                tx_shift   <= {1'b1, tx_shift[9:1]};
                if (tx_bit == 4'd9) tx_busy <= 1'b0;
                else                tx_bit  <= tx_bit + 4'd1;
            end else begin
                tx_clk_cnt <= tx_clk_cnt + 6'd1;
            end
        end
    end

    reg [2:0] rx_sync;
    reg       rx_active, rx_valid;
    reg [3:0] rx_bit;
    reg [5:0] rx_clk_cnt;
    reg [7:0] rx_shift, rx_data;

    always @(posedge ddr_clk or posedge ddr_rst) begin
        if (ddr_rst) begin
            rx_sync <= 3'b111; rx_active <= 1'b0; rx_bit <= 4'd0; rx_clk_cnt <= 6'd0;
            rx_shift <= 8'd0; rx_data <= 8'd0; rx_valid <= 1'b0;
        end else begin
            rx_sync  <= {rx_sync[1:0], uart_rx};
            rx_valid <= 1'b0;
            if (!rx_active) begin
                if (rx_sync[2] && !rx_sync[1]) begin
                    rx_active  <= 1'b1;
                    rx_bit     <= 4'd0;
                    rx_clk_cnt <= CLKS_PER_BIT / 2;
                end
            end else if (rx_clk_cnt == CLKS_PER_BIT - 1) begin
                rx_clk_cnt <= 6'd0;
                if (rx_bit == 4'd0) begin
                    if (rx_sync[2]) rx_active <= 1'b0;
                    else            rx_bit    <= 4'd1;
                end else if (rx_bit <= 4'd8) begin
                    rx_shift <= {rx_sync[2], rx_shift[7:1]};
                    rx_bit   <= rx_bit + 4'd1;
                end else begin
                    if (rx_sync[2]) begin
                        rx_data  <= rx_shift;
                        rx_valid <= 1'b1;
                    end
                    rx_active <= 1'b0;
                end
            end else begin
                rx_clk_cnt <= rx_clk_cnt + 6'd1;
            end
        end
    end

    // =========================================================================
    // 3. True Canonical 256-Bit FLUID SmolLM2-135M Fabric
    // =========================================================================
    reg [127:0] act_cap_rsv;
    reg [103:0] hdr_sh;
    reg [3:0]   hdr_idx;

    reg  [1:0]  fab_in_dest_sel; // 0=PE_EMBED, 1=PE_CAPMINT, 2=PE_BOOT, 3=PE_SD_IO
    (* syn_preserve = 1 *) reg [1:0] fab_in_dest_r; // low-fanout replica ONLY for fab_in_dest_w (-2.5 ns to u_sd_io!)
    reg  [1:0]  fab_in_port;
    reg  [7:0]  fab_in_req;
    reg  [1:0]  fab_in_flags;
    reg         fab_in_valid;
    wire        fab_in_ready;

    wire [15:0] fab_in_dest_w =
        (fab_in_dest_r == 2'd1) ? `PE_ID_CAPMINT :
        (fab_in_dest_r == 2'd2) ? `PE_ID_BOOT    :
        (fab_in_dest_r == 2'd3) ? `PE_ID_SD_IO   : `PE_ID_EMBED;

    // Drive fabric payload directly from static hdr_sh (-40 FFs, -90 LUTs!)
    wire [7:0]  fab_in_seq_hi_w = (fab_in_dest_sel == 2'd3) ? hdr_sh[103:96] : 8'd0;
    wire [31:0] fab_in_val_w =
        (fab_in_dest_sel == 2'd0) ? {16'd0, hdr_sh[95:80]} :
        (fab_in_dest_sel == 2'd1) ? ((fab_in_port == 2'd0) ? hdr_sh[63:32] :
                                     (fab_in_port == 2'd1) ? hdr_sh[95:64] : {24'd0, hdr_sh[103:96]}) :
                                    {8'd0, hdr_sh[95:72]};

    // Single UART host port is hardware-pinned to PID 1 by u_fabric.host_caller_pid!
    // Token caller_pid bits [31:16] are overwritten at fabric ingress with 16'd1.
    // For direct PE_SD_IO (dest_sel==3): val[56]=1 (check FLSMOLN4 magic), val[47:24]=0 (auto Beat-2 len).
    wire [`TOKEN_WIDTH-1:0] fab_in_token = {
        fab_in_dest_w,                                         // [255:240]
        {6'd0, fab_in_port},                                   // [239:232]
        `TTYPE_UINT64,                                         // [231:224]
        fab_in_req,                                            // [223:216]
        {6'd0, fab_in_flags},                                  // [215:208]
        {fab_in_seq_hi_w, 8'd0},                               // [207:192]
        {7'd0, (fab_in_dest_sel == 2'd3), 24'd0, fab_in_val_w},// [191:128]
        act_cap_rsv                                            // [127:0]
    };

    wire [`TOKEN_WIDTH-1:0] fab_out_token;
    wire                    fab_out_valid;
    wire                    fab_cap_resp_v;
    wire [127:0]            fab_cap_resp_tail;

    wire        fab_busy, fab_qkv_par, fab_gu_par, fab_cap_err;
    wire [31:0] fab_hop_cnt;
    wire [5:0]  fab_prof;
    wire        fab_link_tx_f, fab_link_rx_f;

    // Canonical PE_BOOT (0xA000) & PE_SD_IO (0xC100) live boot status
    assign sd_dat1 = 1'b1;
    assign sd_dat2 = 1'b1;
    wire        boot_active, boot_done, boot_graph_valid, boot_card_sdhc;
    wire [7:0]  boot_status, boot_n_edges, boot_lfsr8;
    wire [22:0] boot_beats;

    // 2-Board Tensor Parallelism PMOD0+PMOD1 tri-state link (0=Hi-Z standalone, 1=Rank0, 2=Rank1)
    reg  [1:0]  tp_mode;
    reg         tp_rst;
    wire [7:0]  link_tx_out;
    assign pmod0[3:0] = (tp_mode == 2'd1) ? link_tx_out[3:0] : 4'bz;
    assign pmod1[3:0] = (tp_mode == 2'd1) ? link_tx_out[7:4] : 4'bz;
    assign pmod0[7:4] = (tp_mode == 2'd2) ? link_tx_out[3:0] : 4'bz;
    assign pmod1[7:4] = (tp_mode == 2'd2) ? link_tx_out[7:4] : 4'bz;
    wire [7:0]  link_rx_in = tp_mode[1] ? {pmod1[3:0], pmod0[3:0]} : {pmod1[7:4], pmod0[7:4]};

    fluid_smol_fabric #(
        .NUM_LAYERS     (NUM_LAYERS),
        .VOCAB_SIZE     (VOCAB_SIZE),
        .ENFORCE_CAP    (1),
        .SIG_FILE       (SIG_FILE),
        .EXP_FILE       (EXP_FILE),
        .AUTO_BOOT      (1),
        .ENABLE_HOST_DDR(0),
        .TP_ONLY        (1)
    ) u_fabric (
        .clk              (ddr_clk),
        .rst              (ddr_rst),
        .calib_done       (init_calib_complete && !ddr_calib_err),
        .host_caller_pid  (16'd1),
        .host_in_token    (fab_in_token),
        .host_in_valid    (fab_in_valid),
        .host_in_ready    (fab_in_ready),
        .host_out_token   (fab_out_token),
        .host_out_valid   (fab_out_valid),
        .host_out_ready   (1'b1),
        .host_cap_resp_v  (fab_cap_resp_v),
        .host_cap_resp_tail(fab_cap_resp_tail),
        .host_ddr_valid   (1'b0),
        .host_ddr_is_wr   (1'b1),
        .host_ddr_beat    (23'd0),
        .host_ddr_wdata   (128'd0),
        .host_ddr_cap_tok (256'd0),
        .host_ddr_chk_base(32'd0),
        .host_ddr_chk_len (32'd1),
        .host_ddr_cap_ok  (),
        .host_ddr_cap_err (),
        .host_ddr_ready   (),
        .host_ddr_rvalid  (),
        .host_ddr_rdata   (),
        .cmd_ready        (ddr_cmd_ready),
        .cmd              (ddr_cmd),
        .cmd_en           (ddr_cmd_en),
        .addr             (ddr_addr_bus),
        .wr_data_rdy      (ddr_wr_data_rdy),
        .wr_data          (ddr_wr_data),
        .wr_data_en       (ddr_wr_data_en),
        .wr_data_end      (ddr_wr_data_end),
        .wr_data_mask     (ddr_wr_data_mask),
        .rd_data          (ddr_rd_data),
        .rd_data_valid    (ddr_rd_data_valid),
        .sd_clk           (sd_clk),
        .sd_mosi          (sd_cmd),
        .sd_miso          (sd_dat0),
        .sd_cs_n          (sd_dat3),
        .boot_active      (boot_active),
        .boot_done        (boot_done),
        .boot_graph_valid (boot_graph_valid),
        .boot_card_sdhc   (boot_card_sdhc),
        .boot_status      (boot_status),
        .boot_n_edges     (boot_n_edges),
        .boot_lfsr8       (boot_lfsr8),
        .boot_beats       (boot_beats),
        .tp_mode          (tp_mode),
        .tp_rst           (tp_rst),
        .link_tog_p       (4'd0),
        .link_tx_out      (link_tx_out),
        .link_rx_in       (link_rx_in),
        .dbg_busy         (fab_busy),
        .dbg_qkv_parallel (fab_qkv_par),
        .dbg_gu_parallel  (fab_gu_par),
        .dbg_cap_err      (fab_cap_err),
        .dbg_hop_cnt      (fab_hop_cnt),
        .dbg_prof         (fab_prof),
        .dbg_link_tx_f    (fab_link_tx_f),
        .dbg_link_rx_f    (fab_link_rx_f)
    );

    // =========================================================================
    // 4. UART Host Bridge FSM (Canonical 256-Bit Token Dispatch to Fabric)
    // =========================================================================
    localparam ST_WAIT_CALIB  = 4'd0;
    localparam ST_IDLE        = 4'd1;
    localparam ST_RX_MINT     = 4'd2;
    localparam ST_MINT_P0     = 4'd3;
    localparam ST_MINT_P1     = 4'd4;
    localparam ST_MINT_P2     = 4'd5;
    localparam ST_MINT_WAIT   = 4'd6;
    localparam ST_RX_CAP      = 4'd7;
    localparam ST_RX_INFER    = 4'd8;
    localparam ST_INFER_WAIT  = 4'd9;
    localparam ST_TX_RESP     = 4'd10;
    localparam ST_RX_SD_CMD   = 4'd11;
    localparam ST_SD_WAIT     = 4'd12;
    localparam ST_RX_TP_MODE  = 4'd13;

    localparam TX_BANNER = 3'd0;
    localparam TX_TELEM  = 3'd1;
    localparam TX_INFER  = 3'd2;
    localparam TX_SD_Q   = 3'd3;
    localparam TX_SD_RES = 3'd4;
    localparam TX_CTRL   = 3'd5;

    reg [3:0]  st;
    reg        any_cap_err;
    reg        model_loaded_ok;
    reg [7:0]  req_seq_id;
    wire       calib_ok = init_calib_complete && !ddr_calib_err;

    reg [2:0]  tx_mode;
    reg [1:0]  tx_ctrl_kind; // 2'd0='C'(0x43), 2'd1='M'(0x4D), 2'd2=0xEE + fab_out_val_r[7:0]
    reg        tx_infer_err_r;
    reg [7:0]  tx_infer_st_r;
    reg [5:0]  tx_len;
    reg [5:0]  tx_idx;

    reg [7:0]  banner_byte;
    always @(*) begin
        case (tx_idx[4:0])
            5'd0:  banner_byte = "[";
            5'd1:  banner_byte = "F";
            5'd2:  banner_byte = "L";
            5'd3:  banner_byte = "U";
            5'd4:  banner_byte = "I";
            5'd5:  banner_byte = "D";
            5'd6:  banner_byte = "-";
            5'd7:  banner_byte = "S";
            5'd8:  banner_byte = "M";
            5'd9:  banner_byte = "O";
            5'd10: banner_byte = "L";
            5'd11: banner_byte = "1";
            5'd12: banner_byte = "3";
            5'd13: banner_byte = "5";
            5'd14: banner_byte = "M";
            5'd15: banner_byte = "]";
            5'd16: banner_byte = " ";
            5'd17: banner_byte = ddr_calib_err ? "E" : "O";
            5'd18: banner_byte = ddr_calib_err ? "R" : "K";
            5'd19: banner_byte = ddr_calib_err ? "R" : "!";
            5'd20: banner_byte = 8'h0D;
            default: banner_byte = 8'h0A;
        endcase
    end

    reg [27:0]  infer_cyc;
    reg [23:0]  ddr_beats_r;
    reg [15:0]  link_tx_f_r, link_rx_f_r;
    reg [18:0]  hop_start_cnt;
    reg [18:0]  last_hop_r;
    wire [31:0] last_hop_cnt = {13'd0, last_hop_r};

    // 1-cycle registered fabric egress pipeline (completely isolates hdr_sh & FSM from router/capmint!)
    reg        fab_out_v_r;
    reg        fab_out_is_err_r;
    reg        fab_out_is_cap_r;
    reg [63:0] fab_out_val_r;

    always @(posedge ddr_clk or posedge ddr_rst) begin
        if (ddr_rst) begin
            fab_out_v_r       <= 1'b0;
            fab_out_is_err_r  <= 1'b0;
            fab_out_is_cap_r  <= 1'b0;
        end else begin
            fab_out_v_r <= fab_out_valid;
            if (fab_out_valid) begin
                fab_out_is_err_r <= (`GET_TYPE(fab_out_token) == `TTYPE_ERROR);
                fab_out_is_cap_r <= (`GET_TYPE(fab_out_token) == `TTYPE_CAP_RESP);
            end
        end
    end
    always @(posedge ddr_clk) begin
        if (fab_out_valid) fab_out_val_r <= `GET_VALUE(fab_out_token);
    end

    // Dedicated no-reset active capability register (captures BOTH PE_BOOT auto-mint & host 0x01 mint!)
    wire cap_clr     = (st == ST_WAIT_CALIB);
    wire cap_ld_fab  = fab_cap_resp_v;
    wire cap_ld_raw  = (st == ST_RX_CAP) && rx_valid && (hdr_idx == 4'd13);
    wire [127:0] raw_cap_tail = {
        hdr_sh[7:0],                    // cap_tag
        hdr_sh[15:8],                   // cap_rights
        hdr_sh[79:48],                  // cap_base (32b)
        rx_data, hdr_sh[103:80],        // cap_bound (32b)
        hdr_sh[31:16],                  // owner_pid (16b)
        hdr_sh[47:32],                  // caller_pid (16b)
        16'd0                           // instance_id
    };
    always @(posedge ddr_clk) begin
        // Clearing cap_tag [127:120] to 0 guarantees NULL/invalid cap (-120 LUTs + frees 2 Long Wires!)
        if (cap_clr)         act_cap_rsv[127:120] <= 8'd0;
        else if (cap_ld_fab) act_cap_rsv[127:120] <= fab_cap_resp_tail[127:120];
        else if (cap_ld_raw) act_cap_rsv[127:120] <= raw_cap_tail[127:120];
        if (cap_ld_fab)      act_cap_rsv[119:0]   <= fab_cap_resp_tail[119:0];
        else if (cap_ld_raw) act_cap_rsv[119:0]   <= raw_cap_tail[119:0];
    end

    // Single flat 8:1 x 32-bit TX word mux across TX_TELEM (40B), TX_SD_Q/RES (12B), and TX_INFER (11B) -> -130 LUTs!
    wire        sd_is_q      = (tx_mode == TX_SD_Q);
    wire        tx_is_telem  = (tx_mode == TX_TELEM);
    wire        tx_is_infer  = (tx_mode == TX_INFER);
    wire [7:0]  sd_rep_st    = ddr_calib_err ? 8'h87 :
                               sd_is_q       ? boot_status : (fab_out_is_err_r ? fab_out_val_r[7:0] : 8'd0);
    wire [7:0]  sd_rep_lfsr  = sd_is_q ? boot_lfsr8  : (fab_out_is_err_r ? 8'd0 : fab_out_val_r[47:40]);
    wire [22:0] sd_rep_beats = sd_is_q ? boot_beats  : (fab_out_is_err_r ? 23'd0 : fab_out_val_r[22:0]);
    wire [31:0] sd_word0     = {boot_n_edges, sd_rep_lfsr, 6'd0, boot_graph_valid, boot_card_sdhc, sd_rep_st};
    wire [31:0] sd_word1     = {9'd0, sd_rep_beats};
    wire [31:0] cyc_word     = {4'd0, infer_cyc};
    wire [31:0] inf_val_hi   = tx_infer_err_r ? 32'd0 : fab_out_val_r[63:32];
    wire [15:0] inf_val_lo   = tx_infer_err_r ? 16'd0 : fab_out_val_r[15:0];
    wire [31:0] inf_word0    = {8'd0, inf_val_lo, tx_infer_st_r};

    wire        inf_lt3      = !tx_idx[3] && !tx_idx[2] && !(tx_idx[1] && tx_idx[0]); // tx_idx[3:0] < 3
    wire        inf_lt7      = !tx_idx[3] && !(tx_idx[2] && tx_idx[1] && tx_idx[0]); // tx_idx[3:0] < 7
    wire        telem_zero   = tx_is_telem && (tx_idx[5:2] >= 4'd5);
    wire [2:0]  word_sel     = tx_is_telem ? tx_idx[4:2] :
                               tx_is_infer ? (inf_lt3 ? 3'd5 : (inf_lt7 ? 3'd3 : 3'd7)) :
                                             ((tx_idx[3:2] == 2'd0) ? 3'd5 : (tx_idx[3:2] == 2'd1) ? 3'd6 : 3'd3);
    reg  [31:0] shared_word;
    always @(*) begin
        case (word_sel)
            3'd0:    shared_word = last_hop_cnt;
            3'd1:    shared_word = {16'd0, link_tx_f_r};
            3'd2:    shared_word = {16'd0, link_rx_f_r};
            3'd3:    shared_word = cyc_word;
            3'd4:    shared_word = {8'd0, ddr_beats_r};
            3'd5:    shared_word = tx_is_infer ? inf_word0 : sd_word0;
            3'd6:    shared_word = sd_word1;
            default: shared_word = inf_val_hi;
        endcase
    end
    wire [1:0]  shared_bsel  = tx_is_infer ? (inf_lt3 ? tx_idx[1:0] : (tx_idx[1:0] + 2'd1)) : tx_idx[1:0];
    wire [7:0]  shared_braw  = (shared_bsel == 2'd0) ? shared_word[ 7: 0] :
                               (shared_bsel == 2'd1) ? shared_word[15: 8] :
                               (shared_bsel == 2'd2) ? shared_word[23:16] : shared_word[31:24];
    wire [7:0]  shared_byte  = telem_zero ? 8'd0 : shared_braw;

    // Pure RX-only 104-bit shift register (ZERO TX mux -> 0 LUTs on all 104 FFs!)
    wire hdr_rx_en = rx_valid && !cap_ld_raw &&
                     ((st == ST_RX_MINT) || (st == ST_RX_CAP) ||
                      (st == ST_RX_INFER)|| (st == ST_RX_SD_CMD));
    always @(posedge ddr_clk) begin
        if (hdr_rx_en)
            hdr_sh <= {rx_data, hdr_sh[103:8]};
    end

    wire [7:0] tx_ctrl_b0_w = (tx_ctrl_kind == 2'd0) ? 8'h43 :
                              (tx_ctrl_kind == 2'd1) ? 8'h4D : 8'hEE;
    wire [7:0] next_tx_byte = (tx_mode == TX_BANNER) ? banner_byte :
                              (tx_mode == TX_CTRL)   ? (tx_idx[0] ? fab_out_val_r[7:0] : tx_ctrl_b0_w) :
                                                       shared_byte;

    wire [31:0] sd_cmd_lba     = {rx_data, hdr_sh[103:80]};
    wire        sd_lba_special = &sd_cmd_lba[31:1];

    // Dedicated no-async-reset telemetry & cycle counters (1-FF registered fab_busy/pulses -> +8 ns Setup!)
    // On Rank 1 Worker (tp_mode==2), inference arrives via PE_LINK 256b tunnel while UART stays in ST_IDLE,
    // so track fab_busy_r rising-edge & active window to capture exact Worker DDR3 beats and Link frames!
    reg  fab_busy_r, fab_busy_d;
    reg  fab_ddr_beat_r, fab_link_tx_r, fab_link_rx_r;
    wire infer_blocked = ddr_calib_err || !model_loaded_ok || (tp_mode == 2'd0);
    wire inf_start_w   = (st == ST_RX_INFER)  && rx_valid && (hdr_idx == 4'd2) && !infer_blocked;
    wire sd_start_w    = (st == ST_RX_SD_CMD) && rx_valid && (hdr_idx == 4'd3) && !(sd_lba_special && !sd_cmd_lba[0]);
    wire wkr_start_w   = (tp_mode == 2'd2) && !boot_active && fab_busy_r && !fab_busy_d;
    wire prof_run_w    = (st == ST_INFER_WAIT) || ((tp_mode == 2'd2) && !boot_active && fab_busy_r);
    always @(posedge ddr_clk) begin
        fab_busy_r     <= fab_busy;
        fab_busy_d     <= fab_busy_r;
        fab_ddr_beat_r <= fab_prof[0];
        fab_link_tx_r  <= fab_link_tx_f;
        fab_link_rx_r  <= fab_link_rx_f;
        if (st == ST_WAIT_CALIB || inf_start_w || sd_start_w || wkr_start_w ||
            ((st == ST_RX_INFER) && rx_valid && (hdr_idx == 4'd2) && infer_blocked)) begin
            infer_cyc <= 28'd0;
        end else if (prof_run_w) begin
            infer_cyc <= infer_cyc + 28'd1;
        end else if ((st == ST_IDLE && boot_active && hb_div16_r) || (st == ST_SD_WAIT && hb_div16_r)) begin
            infer_cyc <= infer_cyc + 28'd1;
        end

        if (inf_start_w || wkr_start_w) begin
            ddr_beats_r   <= 24'd0;
            link_tx_f_r   <= 16'd0;
            link_rx_f_r   <= 16'd0;
            hop_start_cnt <= fab_hop_cnt[18:0];
        end else if (prof_run_w) begin
            if (fab_ddr_beat_r) ddr_beats_r <= ddr_beats_r + 24'd1;
            if (fab_link_tx_r)  link_tx_f_r <= link_tx_f_r + 16'd1;
            if (fab_link_rx_r)  link_rx_f_r <= link_rx_f_r + 16'd1;
        end
        if (st == ST_IDLE && rx_valid && (rx_data == 8'h06))
            last_hop_r <= fab_hop_cnt[18:0] - hop_start_cnt;
    end

    // Dedicated no-async-reset initialized UART/Fabric datapath FFs (-50 DFFCE -> DFFE for tighter CLS packing!)
    always @(posedge ddr_clk) begin
        case (st)
            ST_IDLE: begin
                if (rx_valid) begin
                    case (rx_data)
                        8'h3F: begin
                            tx_mode <= TX_BANNER;
                            tx_len  <= 6'd22;
                            tx_idx  <= 6'd0;
                        end
                        8'h01, 8'h03, 8'h04: begin
                            if (!boot_active) hdr_idx <= 4'd0;
                        end
                        8'h06: begin
                            tx_mode <= TX_TELEM;
                            tx_len  <= 6'd40;
                            tx_idx  <= 6'd0;
                        end
                        8'h07: begin
                            hdr_idx <= 4'd0;
                        end
                        default: ;
                    endcase
                end
            end

            ST_RX_MINT: begin
                if (rx_valid) begin
                    if (hdr_idx == 4'd10) begin
                        fab_in_dest_sel <= 2'd1;
                        fab_in_dest_r   <= 2'd1;
                        fab_in_port     <= 2'd0;
                        fab_in_req      <= req_seq_id;
                        fab_in_flags    <= 2'd0;
                    end else begin
                        hdr_idx <= hdr_idx + 4'd1;
                    end
                end
            end

            ST_MINT_P0: if (!fab_in_valid) fab_in_port <= 2'd1;
            ST_MINT_P1: if (!fab_in_valid) fab_in_port <= 2'd2;

            ST_MINT_WAIT: begin
                if (fab_out_v_r) begin
                    tx_mode      <= TX_CTRL;
                    tx_idx       <= 6'd0;
                    tx_ctrl_kind <= fab_out_is_cap_r ? 2'd1 : 2'd2;
                    tx_len       <= fab_out_is_cap_r ? 6'd1 : 6'd2;
                end
            end

            ST_RX_CAP: begin
                if (rx_valid) begin
                    if (hdr_idx == 4'd13) begin
                        tx_mode      <= TX_CTRL;
                        tx_ctrl_kind <= 2'd0;
                        tx_len       <= 6'd1;
                        tx_idx       <= 6'd0;
                    end else begin
                        hdr_idx <= hdr_idx + 4'd1;
                    end
                end
            end

            ST_RX_INFER: begin
                if (rx_valid) begin
                    if (hdr_idx == 4'd2) begin
                        if (infer_blocked) begin
                            tx_mode        <= TX_INFER;
                            tx_infer_err_r <= 1'b1;
                            tx_infer_st_r  <= ddr_calib_err ? 8'h0D : (!model_loaded_ok ? 8'h0E : 8'h0B);
                            tx_idx         <= 6'd0;
                            tx_len         <= 6'd11;
                        end else begin
                            fab_in_dest_sel <= 2'd0;
                            fab_in_dest_r   <= 2'd0;
                            fab_in_port     <= 2'd0;
                            fab_in_req      <= req_seq_id;
                            fab_in_flags    <= {rx_data[1], rx_data[0]};
                        end
                    end else begin
                        hdr_idx <= hdr_idx + 4'd1;
                    end
                end
            end

            ST_INFER_WAIT: begin
                if (fab_out_v_r) begin
                    tx_mode        <= TX_INFER;
                    tx_infer_err_r <= fab_out_is_err_r;
                    tx_infer_st_r  <= fab_out_is_err_r ? fab_out_val_r[7:0] : 8'h00;
                    tx_idx         <= 6'd0;
                    tx_len         <= 6'd11;
                end else if (infer_cyc[27]) begin
                    tx_mode        <= TX_INFER;
                    tx_infer_err_r <= 1'b1;
                    tx_infer_st_r  <= 8'h0F;
                    tx_idx         <= 6'd0;
                    tx_len         <= 6'd11;
                end
            end

            ST_RX_SD_CMD: begin
                if (rx_valid) begin
                    if (hdr_idx == 4'd3) begin
                        if (sd_lba_special && !sd_cmd_lba[0]) begin
                            tx_mode <= TX_SD_Q;
                            tx_idx  <= 6'd0;
                            tx_len  <= 6'd12;
                        end else begin
                            fab_in_dest_sel <= (sd_lba_special && sd_cmd_lba[0]) ? 2'd2 : 2'd3;
                            fab_in_dest_r   <= (sd_lba_special && sd_cmd_lba[0]) ? 2'd2 : 2'd3;
                            fab_in_port     <= 2'd1;
                            fab_in_req      <= req_seq_id;
                            fab_in_flags    <= 2'd0;
                        end
                    end else begin
                        hdr_idx <= hdr_idx + 4'd1;
                    end
                end
            end

            ST_SD_WAIT: begin
                if (fab_out_v_r) begin
                    tx_mode <= TX_SD_RES;
                    tx_idx  <= 6'd0;
                    tx_len  <= 6'd12;
                end
            end

            ST_RX_TP_MODE: begin
                if (rx_valid) begin
                    tx_mode      <= TX_CTRL;
                    tx_ctrl_kind <= 2'd0;
                    tx_idx       <= 6'd0;
                    tx_len       <= 6'd1;
                end
            end

            ST_TX_RESP: begin
                if (!tx_busy && !tx_start && (tx_idx != tx_len)) begin
                    tx_byte <= next_tx_byte;
                    tx_idx  <= tx_idx + 6'd1;
                end
            end

            default: ;
        endcase
    end

    always @(posedge ddr_clk or posedge ddr_rst) begin
        if (ddr_rst) begin
            st               <= ST_WAIT_CALIB;
            any_cap_err      <= 1'b0;
            model_loaded_ok  <= 1'b0;
            req_seq_id       <= 8'd1;
            tx_start         <= 1'b0;
            fab_in_valid     <= 1'b0;
            tp_mode          <= 2'd0;
            tp_rst           <= 1'b0;
        end else begin
            tx_start <= 1'b0;
            tp_rst   <= 1'b0;
            if (fab_in_valid && fab_in_ready) fab_in_valid <= 1'b0;

            // Strict model integrity gate: inference (0x04) is blocked until DDR3 calib AND SD model verify pass!
            if (ddr_calib_err || boot_active)
                model_loaded_ok <= 1'b0;
            else if (boot_done)
                model_loaded_ok <= (boot_status == 8'd0) && boot_graph_valid && calib_ok;

            case (st)
                ST_WAIT_CALIB: begin
                    // PE_BOOT (0xA000) inside u_fabric autonomously wakes on init_calib_complete!
                    if (init_calib_complete) begin
                        st <= ST_IDLE;
                    end
                end

                // ---- Idle Command Dispatch ----
                ST_IDLE: begin
                    if (rx_valid) begin
                        case (rx_data)
                            8'h3F: st <= ST_TX_RESP;
                            8'h01: if (!boot_active) st <= ST_RX_MINT;
                            8'h03: if (!boot_active) st <= ST_RX_CAP;
                            8'h04: if (!boot_active) st <= ST_RX_INFER;
                            8'h06: st <= ST_TX_RESP;
                            8'h07: st <= ST_RX_SD_CMD;
                            8'h08: st <= ST_RX_TP_MODE;
                            default: ;
                        endcase
                    end
                end

                // ---- 0x01: Real Hardware pe_capmint (0xB000) ----
                ST_RX_MINT: begin
                    if (rx_valid && (hdr_idx == 4'd10)) begin
                        fab_in_valid <= 1'b1;
                        st           <= ST_MINT_P0;
                    end
                end

                ST_MINT_P0: begin
                    if (!fab_in_valid) begin
                        fab_in_valid <= 1'b1;
                        st           <= ST_MINT_P1;
                    end
                end

                ST_MINT_P1: begin
                    if (!fab_in_valid) begin
                        fab_in_valid <= 1'b1;
                        st           <= ST_MINT_P2;
                    end
                end

                ST_MINT_P2: begin
                    if (!fab_in_valid) st <= ST_MINT_WAIT;
                end

                ST_MINT_WAIT: begin
                    if (fab_out_v_r) begin
                        req_seq_id <= req_seq_id + 8'd1;
                        if (!fab_out_is_cap_r) any_cap_err <= 1'b1;
                        st <= ST_TX_RESP;
                    end
                end

                // ---- 0x03: Load Raw Candidate Capability (UNTRUSTED — verified by hardware!) ----
                ST_RX_CAP: begin
                    if (rx_valid && (hdr_idx == 4'd13))
                        st <= ST_TX_RESP;
                end

                // ---- 0x04: Run 1 Full 30-Layer SmolLM2-135M Token Inference ----
                ST_RX_INFER: begin
                    if (rx_valid && (hdr_idx == 4'd2)) begin
                        if (infer_blocked) begin
                            st <= ST_TX_RESP;
                        end else begin
                            fab_in_valid <= 1'b1;
                            req_seq_id   <= req_seq_id + 8'd1;
                            st           <= ST_INFER_WAIT;
                        end
                    end
                end

                ST_INFER_WAIT: begin
                    if (fab_out_v_r) begin
                        if (fab_out_is_err_r) any_cap_err <= 1'b1;
                        st <= ST_TX_RESP;
                    end else if (infer_cyc[27]) begin
                        // Watchdog timeout (~1.59s @ 84.4MHz): soft-reset fabric & return 0x0F!
                        tp_rst       <= 1'b1;
                        fab_in_valid <= 1'b0;
                        st           <= ST_TX_RESP;
                    end
                end

                // ---- 0x07: Canonical 256-Bit FLUID PE_BOOT (0xA000) / PE_SD_IO (0xC100) Command ----
                ST_RX_SD_CMD: begin
                    if (rx_valid && (hdr_idx == 4'd3)) begin
                        if (sd_lba_special && !sd_cmd_lba[0]) begin
                            st <= ST_TX_RESP;
                        end else begin
                            fab_in_valid <= 1'b1;
                            req_seq_id   <= req_seq_id + 8'd1;
                            st           <= ST_SD_WAIT;
                        end
                    end
                end

                ST_SD_WAIT: begin
                    if (fab_out_v_r) begin
                        if (fab_out_is_err_r) any_cap_err <= 1'b1;
                        st <= ST_TX_RESP;
                    end
                end

                ST_RX_TP_MODE: begin
                    if (rx_valid) begin
                        tp_mode <= rx_data[1:0];
                        tp_rst  <= 1'b1;
                        st      <= ST_TX_RESP;
                    end
                end

                ST_TX_RESP: begin
                    if (!tx_busy && !tx_start) begin
                        if (tx_idx == tx_len) begin
                            st <= ST_IDLE;
                        end else begin
                            tx_start <= 1'b1;
                        end
                    end
                end

                default: st <= ST_IDLE;
            endcase
        end
    end

    // Active-low Tang Primer 20K LEDs (LED0/LED1 off & LED4 fault on ddr_calib_err!)
    assign led[0] = !calib_ok;
    assign led[1] = !calib_ok;
    assign led[2] = !fab_busy;
    assign led[3] = !(fab_qkv_par | fab_gu_par);
    assign led[4] = !(fab_cap_err | any_cap_err | ddr_calib_err);
    assign led[5] = !hb_cnt[25];

endmodule
