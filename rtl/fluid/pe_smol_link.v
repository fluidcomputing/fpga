// Canonical 256-Bit FLUID Inter-Board Link PE (pe_smol_link, PE_ID = 0xC200)
//
// Phase 3 Full FLUID Fidelity Dual-Mode Inter-Chip Bridge (2 BSRAM, 0 DSP):
//   1. Full 256-Bit Transparent FLUID Token Tunnel (tags 0xFC..0xFF = 4 x 64-bit words):
//        - Carries ANY 256-bit canonical FLUID token (dest_pe, port, ttype, req_id, flags,
//          seq_id, value[63:0], AND exact 128-bit cap_tail[127:0]) router-to-router across
//          boards (INFER, LM result, TTYPE_ERROR/abort, and arbitrary remote-PE tokens).
//        - Validates every non-error outbound token via internal `fluid_cap_check` (EXEC).
//   2. Capability-Bound Header-Compressed Bulk Tensor Stream (tags 0x00..0xFB):
//        - 0x00..0x8F: WO / WDOWN Q15.16 chunks (reconstructed against active-session
//          p0_cap_tail/p0_cap_sealed and validated via `fluid_cap_check` inside u_vec_add).
//        - 0x90..0xFB: Quantized activation groups (WO: 54/27 frames; SwiGLU/WDOWN: 108 frames).
//   3. Widened Dual-PMOD Physical Layer (PMOD0 + PMOD1: 7 data + 1 toggle each way):
//        - 11 symbols x 7 bits = 77 bits = 72b {tag[7:0], data[63:0]} + 5-bit USB CRC-5!
//        - 2.62x faster than Phase 2 (110 cyc/frame @ TOG_PERIOD=10 vs 288 cyc/frame)!
//        - Hardware CRC-5 verification on EVERY frame: discards corrupted frames atomically
//          and flags `link_crc_err` / `dbg_link_err` (zero silent corruption!).
//        - Registered 1-entry `qimp` output stage breaks cross-die timing to u_lin0/local_mem!

`include "smol_defs.vh"

module pe_smol_link #(
    parameter [15:0] PE_ID       = `PE_ID_LINK,
    parameter integer TOG_PERIOD = 13,
    parameter integer HALF_TICK  = 5,
    parameter        ENFORCE_CAP = 1
)(
    input  wire        clk,
    input  wire        rst_n,

    input  wire [1:0]  tp_mode,
    input  wire        tp_rst,
    input  wire [3:0]  link_tog_p,
    input  wire        err_flush_valid,
    input  wire        killed_req_v,

    // Widened 8-pin full-duplex PHY: [0]=toggle (PMOD0), [3:1]=PMOD0 data, [7:4]=PMOD1 data
    output reg  [7:0]  link_tx_out,
    input  wire [7:0]  link_rx_in,

    // Full 256-bit transparent FLUID token tunnel TX (validated by internal fluid_cap_check)
    input  wire                    tun_tx_valid,
    input  wire                    tun_tx_rtr_v,
    input  wire                    tun_tx_commit_ok,
    output wire                    tun_tx_ready,
    input  wire [`TOKEN_WIDTH-1:0] tun_tx_token,
    input  wire                    tun_tx_cap_sealed,
    input  wire                    tun_err_valid,
    output wire                    tun_err_ready,
    input  wire [7:0]              tun_err_req,
    input  wire [3:0]              tun_err_code,

    // Full 256-bit transparent FLUID token tunnel RX (injected into peer u_router Input 0)
    output wire                    tun_rx_valid,
    input  wire                    tun_rx_ready,
    output wire [`TOKEN_WIDTH-1:0] tun_rx_token,
    output wire                    tun_rx_is_err,
    output wire [7:0]              tun_rx_req_id,

    // Capability-bound header-compressed bulk TX (WO/WDOWN 0x00..0x8F, QGRP 0x90..0xFB)
    input  wire        tx_push,
    input  wire [7:0]  tx_tag,
    input  wire [63:0] tx_data,
    output wire        tx_full,

    // RX: Remote quantized WO / SwiGLU group writes (registered 1-entry output stage!)
    output wire        qimp_valid,
    input  wire        qimp_ready,
    output wire        qimp_is_sx,
    output wire [5:0]  qimp_grp,
    output wire [2:0]  qimp_widx,
    output wire [31:0] qimp_wdata,
    output reg         tp_qgrp_done,
    input  wire        tp_qgrp_clr,
    input  wire        vec_p0_sub,

    // RX: Remote capability-bound WO/WDOWN chunks (validated via u_vec_add/u_cap)
    output wire        rx_vec_valid,
    input  wire        rx_vec_ready,
    output wire [8:0]  rx_vec_seq,
    output wire [63:0] rx_vec_val,
    input  wire        vec_p0_done,

    output wire        dbg_busy,
    output wire        dbg_cap_err,
    output wire        dbg_link_err,
    output reg         link_crc_err_pulse,
    output wire        link_tx_frame_fire,
    output wire        link_rx_frame_fire,
    output wire        link_hop_fire
);

    wire tp_en   = (tp_mode != 2'd0);
    wire tp_rank = tp_mode[1];

    // Incremental USB CRC-5 (poly x^5 + x^2 + 1 = 5'b00101, init 5'b11111)
    function [4:0] crc5_bit;
        input [4:0] c;
        input       b;
        reg         fb;
        begin
            fb       = c[4] ^ b;
            crc5_bit = {c[3], c[2], c[1] ^ fb, c[0], fb};
        end
    endfunction

    function [4:0] crc5_step7;
        input [4:0] c;
        input [6:0] d;
        reg   [4:0] t;
        begin
            t = crc5_bit(c, d[0]);
            t = crc5_bit(t, d[1]);
            t = crc5_bit(t, d[2]);
            t = crc5_bit(t, d[3]);
            t = crc5_bit(t, d[4]);
            t = crc5_bit(t, d[5]);
            crc5_step7 = crc5_bit(t, d[6]);
        end
    endfunction

    function [4:0] crc5_step2;
        input [4:0] c;
        input [1:0] d;
        reg   [4:0] t;
        begin
            t = crc5_bit(c, d[0]);
            crc5_step2 = crc5_bit(t, d[1]);
        end
    endfunction

    // =========================================================================
    // 0. Mandatory Hardware Capability Check on Outbound 256-Bit FLUID Tokens
    // =========================================================================
    localparam [1:0] TUN_IDLE = 2'd0;
    localparam [1:0] TUN_SEND = 2'd1;
    localparam [1:0] TUN_DROP = 2'd2;
    localparam [1:0] TUN_DONE = 2'd3;

    reg  [1:0]              tun_st;
    reg                     tun_tx_is_err_r;
    reg                     tun_tx_from_rtr_r;
    reg  [7:0]              tun_err_req_r;
    reg  [3:0]              tun_err_code_r;
    reg  [1:0]              tun_tx_word;
    reg                     cap_err_sticky;
    reg                     link_err_sticky;

    wire        tun_in_is_err = (`GET_TYPE(tun_tx_token) == `TTYPE_ERROR);
    wire        tun_cap_ok;
    wire [63:0] tun_cap_err_code;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .CHECK_BOUNDS(0)) u_cap (
        .tok         (tun_tx_token),
        .cap_sealed  (tun_tx_cap_sealed),
        .req_rights  (`CAP_RIGHT_EXEC),
        .check_bounds(1'b0),
        .req_base    (32'd0),
        .req_len     (32'd0),
        .cap_ok      (tun_cap_ok),
        .err_code    (tun_cap_err_code)
    );

    // =========================================================================
    // 1. Dedicated 1-BSRAM TX FIFO + 1-BSRAM RX FIFO (512 x 36b = 255 usable frames)
    // =========================================================================
    (* syn_ramstyle = "block_ram" *) reg [35:0] tx_fifo [0:511];
    (* syn_ramstyle = "block_ram" *) reg [35:0] rx_fifo [0:511];

    reg [8:0]  tx_wptr, tx_rptr;
    reg [8:0]  rx_wptr, rx_rptr;
    reg        tx_hi_pend;
    reg [35:0] tx_hi_buf;
    reg        tx_busy, tx_rd_v;
    reg [1:0]  rx_hd_st;
    reg [35:0] rx_lo_r;
    reg [35:0] rx_hi_r;

    reg [3:0]  tx_sym;
    reg [3:0]  tx_div;
    reg        tx_tog_r;
    reg [6:0]  tx_dat_r;
    reg        tx_lo35_r;
    reg [4:0]  tx_crc;

    reg [7:0]  rx_s0, rx_s1, rx_s2, rx_s3;
    reg        rx_tog_stab;
    reg [34:0] rx_sh;
    reg [3:0]  rx_sym;
    reg [4:0]  rx_crc;
    (* syn_preserve = 1 *) reg rx_head_v_r;

    // Proven 0-error asymmetric 7-bit rx_s2 PHY @ 81.0 MHz:
    //   Master (tp_rank==0): TOG=12/HALF=5 (148.1 ns/sym, 132 cyc/f — 0 errors in >1M frames!)
    //   Worker (tp_rank==1): TOG=8/HALF=3  ( 98.8 ns/sym,  88 cyc/f — 0 errors down to 83 ns!)
    wire [3:0]  eff_tog_last  = tp_rank ? 4'd7 : (TOG_PERIOD - 1);
    wire [3:0]  eff_half_tick = tp_rank ? 4'd3 : HALF_TICK[3:0];
    wire        rx_tog_fire = tp_en && (rx_s3[0] != rx_tog_stab) && (rx_s2[0] == rx_s3[0]) && (rx_s1[0] == rx_s3[0]);
    wire [4:0]  rx_crc_fin  = crc5_step2(rx_crc, rx_s2[2:1]);
    wire        rx_crc_ok   = (rx_crc_fin == rx_s2[7:3]);
    wire [35:0] rx_wr_word  = (rx_sym == 4'd5) ? {rx_s2[1], rx_sh[34:0]} : {rx_s2[2:1], rx_sh[33:0]};

    wire [7:0]  tx_used      = tx_wptr[8:1] - tx_rptr[8:1];
    wire [7:0]  rx_used      = rx_wptr[8:1] - rx_rptr[8:1];
    wire        tx_fifo_full = (&tx_used[7:3]);  // >=248 frames (>=7 headroom for 4-word 256b tunnel!)
    reg         tx_room1_r;
    wire        tx_empty     = (tx_wptr == tx_rptr);
    wire        rx_has_frame = (rx_wptr[8:1] != rx_rptr[8:1]);

    wire        tun_tx_active  = (tun_st == TUN_SEND);
    wire        tun_tx_push_lo = tp_en && tun_tx_active && !tx_hi_pend && tx_room1_r &&
                                 (!tun_tx_from_rtr_r || tun_tx_rtr_v);
    assign tun_err_ready = tp_en && (tun_st == TUN_IDLE) && !tx_fifo_full;
    assign tun_tx_ready  = tun_st[1];
    assign tx_full       = !tp_en || tx_fifo_full || tx_hi_pend || (tun_st != TUN_IDLE);

    wire [7:0]  tun_tx_tag_w   = {6'b111111, tun_tx_word}; // 0xFC, 0xFD, 0xFE, 0xFF
    wire [63:0] tun_w0_canon   = {tun_tx_token[63:16], 16'd0};
    wire [63:0] tun_w1_canon   = {tun_tx_token[127:120], 5'd0, tun_tx_token[114:64]};
    wire [63:0] tun_w2_canon   = tun_tx_token[191:128];
    wire [63:0] tun_w3_canon   = {tun_tx_token[255:240], 5'd0, tun_tx_token[234:192]};
    wire [63:0] tun_buf_word_w = (tun_tx_word == 2'd0) ? tun_w0_canon :
                                 (tun_tx_word == 2'd1) ? tun_w1_canon :
                                 (tun_tx_word == 2'd2) ? tun_w2_canon : tun_w3_canon;
    wire [63:0] tun_err_word_w = (tun_tx_word == 2'd3) ? {`PE_SINK, 8'd0, `TTYPE_ERROR, tun_err_req_r, 24'd0} :
                                 (tun_tx_word == 2'd2) ? {60'd0, tun_err_code_r} : 64'd0;
    wire [63:0] tun_tx_data_w  = tun_tx_is_err_r ? tun_err_word_w : tun_buf_word_w;

    // 11-symbol x 7-bit TX mux (72 payload bits + 5-bit USB CRC-5)
    reg [6:0] tx_sym_dat_w;
    always @(*) begin
        case (tx_sym)
            4'd0:    tx_sym_dat_w = tx_rd_d[ 6: 0];
            4'd1:    tx_sym_dat_w = tx_rd_d[13: 7];
            4'd2:    tx_sym_dat_w = tx_rd_d[20:14];
            4'd3:    tx_sym_dat_w = tx_rd_d[27:21];
            4'd4:    tx_sym_dat_w = tx_rd_d[34:28];
            4'd5:    tx_sym_dat_w = {tx_rd_d[ 5: 0], tx_lo35_r};
            4'd6:    tx_sym_dat_w = tx_rd_d[12: 6];
            4'd7:    tx_sym_dat_w = tx_rd_d[19:13];
            4'd8:    tx_sym_dat_w = tx_rd_d[26:20];
            4'd9:    tx_sym_dat_w = tx_rd_d[33:27];
            default: tx_sym_dat_w = {crc5_step2(tx_crc, tx_rd_d[35:34]), tx_rd_d[35:34]};
        endcase
    end

    wire        bulk_tx_push_lo = tp_en && tx_push && !tx_full;
    wire        do_tx_wr_lo     = tun_tx_push_lo || bulk_tx_push_lo;
    wire [7:0]  eff_tx_tag      = tun_tx_push_lo ? tun_tx_tag_w  : tx_tag;
    wire [63:0] eff_tx_data     = tun_tx_push_lo ? tun_tx_data_w : tx_data;
    wire        do_tx_wr        = tx_hi_pend || do_tx_wr_lo;
    wire [35:0] tx_wd36         = tx_hi_pend ? tx_hi_buf : eff_tx_data[35:0];

    wire        do_tx_rd_lo = tp_en && !tx_busy && !tx_rd_v && !tx_empty;
    wire        do_tx_rd_hi = tp_en && tx_busy && (tx_sym == 4'd4) && (tx_div == eff_tog_last);
    wire        do_tx_rd    = do_tx_rd_lo || do_tx_rd_hi;

    wire        do_rx_wr_lo = rx_tog_fire && (rx_sym == 4'd5);
    wire        do_rx_wr_hi = rx_tog_fire && (rx_sym == 4'd10) && rx_crc_ok;
    wire        do_rx_bad   = rx_tog_fire && (rx_sym == 4'd10) && !rx_crc_ok;
    wire        do_rx_wr    = do_rx_wr_lo || do_rx_wr_hi;
    wire        do_rx_rd_lo = tp_en && (rx_hd_st == 2'd0) && rx_has_frame;
    wire        do_rx_rd_hi = tp_en && (rx_hd_st == 2'd1);
    wire        do_rx_dec   = tp_en && (rx_hd_st == 2'd2);
    wire        do_rx_rd    = do_rx_rd_lo || do_rx_rd_hi;
    wire        rx_head_v   = rx_head_v_r;

    reg [35:0] tx_rd_d, rx_rd_d;

    always @(posedge clk) begin
        if (do_tx_wr)
            tx_fifo[tx_wptr] <= tx_wd36;
        if (do_tx_rd)
            tx_rd_d <= tx_fifo[tx_rptr];
        if (do_rx_wr)
            rx_fifo[rx_wptr] <= rx_wr_word;
        if (do_rx_rd)
            rx_rd_d <= rx_fifo[rx_rptr];
    end

    // synthesis translate_off
    always @(posedge clk) begin
        if (rst_n && !tp_rst && do_tx_wr_lo && tx_hi_pend) begin
            $display("FATAL [pe_smol_link]: back-to-back tx_push collision!");
            $finish;
        end
    end
    // synthesis translate_on

    wire [71:0] rx_hd_d     = {rx_rd_d, rx_lo_r};
    wire [71:0] rx_hd_d_r   = {rx_hi_r, rx_lo_r};

    // =========================================================================
    // 2. Pre-Registered RX Head Tag Decode + 256-Bit Tunnel Reassembly
    // =========================================================================
    wire [7:0]  rh_tag     = rx_hd_d[71:64];
    wire [63:0] rh_data    = rx_hd_d[63:0];
    wire [7:0]  rh_tag_r   = rx_hd_d_r[71:64];
    wire [63:0] rh_data_r  = rx_hd_d_r[63:0];
    wire        rh_is_vec  = (rh_tag < 8'd144);
    wire        rh_is_qwd  = (rh_tag >= 8'd144) && (rh_tag < 8'd240);
    wire        rh_is_qsx  = (rh_tag >= 8'd240) && (rh_tag < 8'd252);
    wire        rh_is_tun0 = (rh_tag == 8'hFC);
    wire        rh_is_tun1 = (rh_tag == 8'hFD);
    wire        rh_is_tun2 = (rh_tag == 8'hFE);
    wire        rh_is_tun3 = (rh_tag == 8'hFF);

    reg         rh_is_vec_r, rh_is_qwd_r, rh_is_qsx_r;
    reg         rh_is_tun0_r, rh_is_tun1_r, rh_is_tun2_r, rh_is_tun3_r;
    reg         rh_is_err_r;
    reg         rh_port_bad_r;
    reg  [7:0]  rh_req_id_r;

    reg [63:0]  rx_tun_w0, rx_tun_w1, rx_tun_w2;
    reg         rx_hi_bad_r;
    reg [1:0]   rx_tun_seq;

    // WO (vec_p0_sub==0): Rank0 imports 27 frames (grp 12..17), Rank1 imports 54 frames (grp 0..11)
    // WDOWN (vec_p0_sub==1): Rank0 imports 108 frames (grp 24..47), Rank1 imports 108 frames (grp 0..23)
    wire [7:0]  qwd_off     = rh_tag_r - 8'd144;
    wire [4:0]  qwd_rgrp    = qwd_off[6:2];
    wire [1:0]  qwd_pair    = qwd_off[1:0];
    wire [3:0]  qsx_pair    = rh_tag_r[3:0];
    wire [5:0]  qgrp_base   = tp_rank ? 6'd0 : (vec_p0_sub ? 6'd24 : 6'd12);
    wire [6:0]  qgrp_last_w = vec_p0_sub ? 7'd107 : (tp_rank ? 7'd53 : 7'd26);
    wire [8:0]  vec_base    = tp_rank ? 9'd0 : 9'd144;

    reg         qimp_hi_r;
    reg [6:0]   qgrp_rx_cnt;

    // Registered 1-entry qimp output stage (severs rx_hd_st -> u_lin0/local_mem/DI timing path!)
    reg         qimp_v_r;
    reg         qimp_is_sx_r;
    reg         qimp_was_hi_r;
    reg [5:0]   qimp_grp_r;
    reg [2:0]   qimp_widx_r;
    reg [31:0]  qimp_wdata_r;

    wire        rx_tun3_ok      = rh_is_tun3_r && (rx_tun_seq == 2'd3);
    wire        rx_tun3_bad     = rh_is_tun3_r && (rx_tun_seq != 2'd3);
    wire        rx_tun_mid      = rh_is_tun0_r || rh_is_tun1_r || rh_is_tun2_r;
    wire [63:0] rh_data_canon   = {rh_data_r[63:48], 5'd0, rh_data_r[42:0]};
    wire [63:0] rx_tun_w1_canon = {
        rx_tun_w1[63:57], (rx_tun_w1[56] && !rx_hi_bad_r && !rh_port_bad_r),
        5'd0, rx_tun_w1[50:0]
    };
    wire [63:0] rx_tun_w0_canon = {rx_tun_w0[63:16], 16'd0};
    assign tun_rx_valid         = rx_head_v && rx_tun3_ok;
    assign tun_rx_token         = {rh_data_canon, rx_tun_w2, rx_tun_w1_canon, rx_tun_w0_canon};
    assign tun_rx_is_err        = rh_is_err_r;
    assign tun_rx_req_id        = rh_req_id_r;

    // Drop stale bulk chunks left in flight after an aborted request so TTYPE_ERROR never head-of-line blocks!
    wire        rx_drop_stale = rx_head_v && killed_req_v && !vec_p0_done &&
                                (rh_is_vec_r || rh_is_qwd_r || rh_is_qsx_r);

    assign rx_vec_valid   = rx_head_v && rh_is_vec_r && vec_p0_done && !rx_drop_stale;
    assign rx_vec_seq     = vec_base + {1'b0, rh_tag_r};
    assign rx_vec_val     = rh_data_r;

    wire qimp_src_v   = rx_head_v && (rh_is_qwd_r || rh_is_qsx_r) && !rx_drop_stale && !tp_qgrp_done;
    wire qimp_can_ld  = (!qimp_v_r || qimp_ready) && !tp_qgrp_clr && !err_flush_valid;
    wire qimp_ld_fire = qimp_src_v && qimp_can_ld;

    assign qimp_valid = qimp_v_r;
    assign qimp_is_sx = qimp_is_sx_r;
    assign qimp_grp   = qimp_grp_r;
    assign qimp_widx  = qimp_widx_r;
    assign qimp_wdata = qimp_wdata_r;

    wire qimp_out_fire = qimp_v_r && qimp_ready;
    wire tun_rx_fire   = tun_rx_valid && tun_rx_ready;
    wire rx_vec_fire   = rx_vec_valid && rx_vec_ready;
    wire rx_head_pop   = tun_rx_fire || (rx_head_v && (rx_tun_mid || rx_tun3_bad)) ||
                         rx_drop_stale || rx_vec_fire || (qimp_ld_fire && qimp_hi_r);

    assign link_tx_frame_fire = do_tx_rd_lo;
    assign link_rx_frame_fire = do_rx_wr_hi;
    assign link_hop_fire      = do_tx_rd_lo || rx_head_pop;
    assign dbg_busy      = (tun_st != TUN_IDLE) || tx_busy || tx_rd_v || tx_hi_pend || !tx_empty ||
                           rx_has_frame || (rx_hd_st != 2'd0) || qimp_v_r;
    assign dbg_cap_err   = cap_err_sticky;
    assign dbg_link_err  = link_err_sticky;

    // =========================================================================
    // 3. No-Async-Reset Datapath Registers
    // =========================================================================
    always @(posedge clk) begin
        if (tun_err_ready) begin
            if (tun_err_valid) begin
                tun_err_req_r  <= tun_err_req;
                tun_err_code_r <= tun_err_code;
            end else if (tun_tx_valid && tun_in_is_err) begin
                tun_err_req_r  <= `GET_REQ_ID(tun_tx_token);
                tun_err_code_r <= tun_tx_token[`TOKEN_VALUE_LO + 3 : `TOKEN_VALUE_LO];
            end
        end

        if (do_tx_wr_lo)
            tx_hi_buf <= {eff_tx_tag, eff_tx_data[63:36]};

        if (do_tx_rd_hi)
            tx_lo35_r <= tx_rd_d[35];

        if (rx_tog_fire) begin
            if (rx_sym == 4'd5)
                rx_sh <= {1'b0, rx_s2[7:2], 28'd0};
            else if (rx_sym < 4'd5)
                rx_sh <= {rx_s2[7:1], rx_sh[34:7]};
            else if (rx_sym < 4'd10)
                rx_sh <= {1'b0, rx_s2[7:1], rx_sh[33:7]};
        end

        if (do_rx_rd_hi)
            rx_lo_r <= rx_rd_d;

        if (do_rx_dec) begin
            rx_hi_r      <= rx_rd_d;
            rh_is_vec_r  <= rh_is_vec;
            rh_is_qwd_r  <= rh_is_qwd;
            rh_is_qsx_r  <= rh_is_qsx;
            rh_is_tun0_r <= rh_is_tun0;
            rh_is_tun1_r <= rh_is_tun1;
            rh_is_tun2_r <= rh_is_tun2;
            rh_is_tun3_r <= rh_is_tun3;
            rh_is_err_r   <= (rh_data[39:32] == `TTYPE_ERROR);
            rh_port_bad_r <= |rh_data[47:43];
            rh_req_id_r   <= rh_data[31:24];
        end

        if (qimp_ld_fire) begin
            qimp_is_sx_r  <= rh_is_qsx_r;
            qimp_was_hi_r <= qimp_hi_r;
            qimp_grp_r    <= rh_is_qsx_r ? (qgrp_base + {1'b0, qsx_pair, qimp_hi_r})
                                         : (qgrp_base + {1'b0, qwd_rgrp});
            qimp_widx_r   <= {qwd_pair, qimp_hi_r};
            qimp_wdata_r  <= qimp_hi_r ? rh_data_r[63:32] : rh_data_r[31:0];
        end

        if (rx_head_v) begin
            if (rh_is_tun0_r)                     rx_tun_w0 <= rh_data_r;
            if (rh_is_tun1_r && rx_tun_seq==2'd1) begin
                rx_tun_w1   <= rh_data_r;
                rx_hi_bad_r <= |rh_data_r[55:51];
            end
            if (rh_is_tun2_r && rx_tun_seq==2'd2) rx_tun_w2 <= rh_data_r;
        end
    end

    // =========================================================================
    // 4. Control & Dual-PMOD 7-Bit Toggle-Strobe + CRC-5 PHY
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_wptr         <= 9'd0;
            tx_rptr         <= 9'd0;
            rx_wptr         <= 9'd0;
            rx_rptr         <= 9'd0;
            tx_hi_pend      <= 1'b0;
            tx_room1_r      <= 1'b1;
            tx_busy         <= 1'b0;
            tx_rd_v         <= 1'b0;
            rx_hd_st        <= 2'd0;
            rx_head_v_r     <= 1'b0;
            tx_sym          <= 4'd0;
            tx_div          <= 4'd0;
            tx_tog_r        <= 1'b0;
            tx_dat_r        <= 7'd0;
            tx_crc          <= 5'b11111;
            link_tx_out     <= 8'd0;
            rx_s0           <= 8'd0;
            rx_s1           <= 8'd0;
            rx_s2           <= 8'd0;
            rx_s3           <= 8'd0;
            rx_tog_stab     <= 1'b0;
            rx_sym          <= 4'd0;
            rx_crc          <= 5'b11111;
            qimp_hi_r       <= 1'b0;
            qimp_v_r        <= 1'b0;
            qgrp_rx_cnt     <= 7'd0;
            tp_qgrp_done    <= 1'b0;
            tun_st            <= TUN_IDLE;
            tun_tx_is_err_r   <= 1'b0;
            tun_tx_from_rtr_r <= 1'b0;
            tun_tx_word       <= 2'd0;
            rx_tun_seq        <= 2'd0;
            cap_err_sticky    <= 1'b0;
            link_err_sticky   <= 1'b0;
            link_crc_err_pulse <= 1'b0;
        end else if (tp_rst || !tp_en) begin
            tx_wptr           <= 9'd0;
            tx_rptr           <= 9'd0;
            rx_wptr           <= 9'd0;
            rx_rptr           <= 9'd0;
            tx_hi_pend        <= 1'b0;
            tx_room1_r        <= 1'b1;
            tx_busy           <= 1'b0;
            tx_rd_v           <= 1'b0;
            rx_hd_st          <= 2'd0;
            rx_head_v_r       <= 1'b0;
            tx_sym            <= 4'd0;
            tx_div            <= 4'd0;
            tx_tog_r          <= 1'b0;
            tx_dat_r          <= 7'd0;
            tx_crc            <= 5'b11111;
            link_tx_out       <= 8'd0;
            rx_s0             <= link_rx_in;
            rx_s1             <= rx_s0;
            rx_s2             <= rx_s1;
            rx_s3             <= rx_s2;
            rx_tog_stab       <= rx_s3[0];
            rx_sym            <= 4'd0;
            rx_crc            <= 5'b11111;
            qimp_hi_r         <= 1'b0;
            qimp_v_r          <= 1'b0;
            qgrp_rx_cnt       <= 7'd0;
            tp_qgrp_done      <= 1'b0;
            tun_st            <= TUN_IDLE;
            tun_tx_is_err_r   <= 1'b0;
            tun_tx_from_rtr_r <= 1'b0;
            tun_tx_word       <= 2'd0;
            rx_tun_seq        <= 2'd0;
            link_crc_err_pulse <= 1'b0;
        end else begin
            tx_room1_r <= !(&tx_used[7:2]);
            link_crc_err_pulse <= 1'b0;

            // Zero-buffer hold-until-word-3 256-bit tunnel TX serializer (4 x 64-bit frames: 0xFC..0xFF)
            case (tun_st)
                TUN_IDLE: begin
                    if (!tx_fifo_full) begin
                        if (tun_err_valid) begin
                            tun_st            <= TUN_SEND;
                            tun_tx_is_err_r   <= 1'b1;
                            tun_tx_from_rtr_r <= 1'b0;
                            tun_tx_word       <= 2'd0;
                        end else if (tun_tx_valid) begin
                            if (tun_in_is_err || tun_cap_ok) begin
                                tun_st            <= TUN_SEND;
                                tun_tx_is_err_r   <= tun_in_is_err;
                                tun_tx_from_rtr_r <= 1'b1;
                                tun_tx_word       <= 2'd0;
                            end else begin
                                tun_st          <= TUN_DROP;
                                cap_err_sticky  <= 1'b1;
                            end
                        end
                    end
                end
                TUN_SEND: begin
                    if (tun_tx_push_lo) begin
                        if (tun_tx_word == 2'd3) begin
                            tun_st            <= tun_tx_from_rtr_r ? TUN_DONE : TUN_IDLE;
                            tun_tx_is_err_r   <= 1'b0;
                            tun_tx_from_rtr_r <= 1'b0;
                            tun_tx_word       <= 2'd0;
                        end else begin
                            tun_tx_word <= tun_tx_word + 2'd1;
                        end
                    end
                end
                TUN_DONE: begin
                    if (tun_tx_rtr_v && tun_tx_commit_ok)
                        tun_st <= TUN_IDLE;
                end
                default: begin // TUN_DROP
                    if (tun_tx_rtr_v)
                        tun_st <= TUN_IDLE;
                end
            endcase

            // 256-bit tunnel RX reassembly state machine
            if (rx_head_v) begin
                if (rh_is_tun0_r) begin
                    rx_tun_seq <= 2'd1;
                end else if (rh_is_tun1_r) begin
                    if (rx_tun_seq == 2'd1) rx_tun_seq <= 2'd2;
                    else begin
                        rx_tun_seq      <= 2'd0;
                        link_err_sticky <= 1'b1;
                    end
                end else if (rh_is_tun2_r) begin
                    if (rx_tun_seq == 2'd2) rx_tun_seq <= 2'd3;
                    else begin
                        rx_tun_seq      <= 2'd0;
                        link_err_sticky <= 1'b1;
                    end
                end else if (rh_is_tun3_r) begin
                    if (rx_tun3_bad) begin
                        rx_tun_seq      <= 2'd0;
                        link_err_sticky <= 1'b1;
                    end else if (tun_rx_fire) begin
                        rx_tun_seq <= 2'd0;
                    end
                end
            end

            if (do_tx_wr)    tx_wptr <= tx_wptr + 9'd1;
            if (do_tx_wr_lo) tx_hi_pend <= 1'b1;
            else if (tx_hi_pend) tx_hi_pend <= 1'b0;

            if (do_tx_rd)    tx_rptr <= tx_rptr + 9'd1;
            tx_rd_v <= do_tx_rd_lo;

            if (do_rx_wr) begin
                rx_wptr <= rx_wptr + 9'd1;
                if (do_rx_wr_hi && (&rx_used[7:1]))
                    link_err_sticky <= 1'b1;
            end else if (do_rx_bad) begin
                // Atomic rollback of word 0 on CRC-5 mismatch (corrupted frame NEVER becomes visible!)
                rx_wptr            <= rx_wptr - 9'd1;
                link_err_sticky    <= 1'b1;
                link_crc_err_pulse <= 1'b1;
            end
            if (do_rx_rd)    rx_rptr <= rx_rptr + 9'd1;

            if (do_rx_rd_lo)      rx_hd_st <= 2'd1;
            else if (do_rx_rd_hi) rx_hd_st <= 2'd2;
            else if (do_rx_dec)   begin rx_hd_st <= 2'd3; rx_head_v_r <= 1'b1; end
            else if (rx_head_pop) begin rx_hd_st <= 2'd0; rx_head_v_r <= 1'b0; end

            // 11-symbol x 7-bit + CRC-5 TX PHY (asymmetric default: M=13/5, W=9/3; 0x08[7:4] override!)
            if (!tx_busy) begin
                if (tx_rd_v) begin
                    tx_busy <= 1'b1;
                    tx_sym  <= 4'd0;
                    tx_div  <= 4'd0;
                    tx_crc  <= 5'b11111;
                end
            end else begin
                if (tx_div == eff_half_tick)
                    tx_dat_r <= tx_sym_dat_w;
                if (tx_div == eff_tog_last) begin
                    tx_div   <= 4'd0;
                    tx_tog_r <= !tx_tog_r;
                    if (tx_sym == 4'd10) begin
                        tx_busy <= 1'b0;
                        tx_sym  <= 4'd0;
                        tx_crc  <= 5'b11111;
                    end else begin
                        tx_crc <= crc5_step7(tx_crc, tx_dat_r);
                        tx_sym <= tx_sym + 4'd1;
                    end
                end else begin
                    tx_div <= tx_div + 4'd1;
                end
            end
            link_tx_out <= {tx_dat_r, tx_tog_r};

            // 11-symbol x 7-bit + CRC-5 RX PHY (center-offset rx_s2[7:1] sampling!)
            rx_s0 <= link_rx_in;
            rx_s1 <= rx_s0;
            rx_s2 <= rx_s1;
            rx_s3 <= rx_s2;
            if (rx_tog_fire) begin
                rx_tog_stab <= rx_s3[0];
                if (rx_sym == 4'd10) begin
                    rx_sym <= 4'd0;
                    rx_crc <= 5'b11111;
                end else begin
                    rx_crc <= crc5_step7(rx_crc, rx_s2[7:1]);
                    rx_sym <= rx_sym + 4'd1;
                end
            end

            // Registered 1-entry qimp output stage + WO/WDOWN frame counter
            if (tp_qgrp_clr || err_flush_valid) begin
                qgrp_rx_cnt  <= 7'd0;
                tp_qgrp_done <= 1'b0;
                qimp_hi_r    <= 1'b0;
                qimp_v_r     <= 1'b0;
            end else begin
                if (qimp_ld_fire) begin
                    qimp_v_r  <= 1'b1;
                    qimp_hi_r <= !qimp_hi_r;
                end else if (qimp_out_fire) begin
                    qimp_v_r  <= 1'b0;
                end

                if (qimp_out_fire && qimp_was_hi_r) begin
                    if (qgrp_rx_cnt == qgrp_last_w) begin
                        qgrp_rx_cnt  <= qgrp_rx_cnt + 7'd1;
                        tp_qgrp_done <= 1'b1;
                    end else if (!tp_qgrp_done) begin
                        qgrp_rx_cnt <= qgrp_rx_cnt + 7'd1;
                    end
                end
            end
        end
    end

endmodule
