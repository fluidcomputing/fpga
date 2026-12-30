// Canonical 256-Bit FLUID Inter-Board Link PE (pe_link, PE_ID = 0xC200)
//
// Compact Area-Optimized Hardened Full-FLUID Inter-Chip Bridge (2 BSRAM, 0 DSP):
//   1. Full 256-Bit Transparent FLUID Token Tunnel (tags 0xFC..0xFF = 4 x 64-bit words):
//        - Carries ANY 256-bit canonical FLUID token (including full 16-bit nonce [15:0])
//          router-to-router across boards (INFER, LM result, TTYPE_ERROR/abort, remote PEs).
//        - Outbound tokens validated via internal `fluid_cap_check` (EXEC).
//        - Inbound tokens authenticated independently by peer's `pe_capmint` with hardware-pinned
//          `link_caller_pid` and exact bounds + monotone rights attenuation.
//   2. Capability-Bound Header-Compressed Bulk Tensor Stream (tags 0x00..0xFB):
//        - 0x00..0x8F: WO / WDOWN Q15.16 chunks (validated via `fluid_cap_check` inside u_vec_add).
//        - 0x90..0xFB: Quantized activation groups (WO: 54/27 frames; SwiGLU/WDOWN: 108 frames).
//   3. Reliable Dual-PMOD Link Layer (PMOD0 + PMOD1: 7 data + 1 toggle each way):
//        - 14 symbols x 7 bits = 98 bits = 10b link hdr + 72b {tag, data} + 16b CRC-16-CCITT!
//        - 2-bit/cycle time-shared CRC-16-CCITT (~24 LUTs total, 0 critical path!).
//        - Idle-gap frame alignment & automatic resync (`rx_synced=0` on reset/consecutive CRC err
//          refuses all misaligned symbols until >=36-cycle idle gap; periodic 48-cycle gap / 32 frames).
//        - 3-bit modulo-8 Go-Back-N retransmit (window 6 frames) from `tx_fifo` BSRAM.
//        - Hysteresis RX FIFO flow control (`rx_pause` 192/128) + atomic `rx_wptr += 2` commit!

`include "tensor_defs.vh"

module pe_link #(
    parameter [15:0] PE_ID       = `PE_ID_LINK,
    parameter integer TOG_PERIOD = 12,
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

    // Ultra-compact 1-bit & 2-bit CRC-16-CCITT steppers (poly 0x1021, init 0xFFFF — ~12 LUTs each!)
    function [15:0] crc16_bit;
        input [15:0] c;
        input        b;
        reg          fb;
        begin
            fb        = c[15] ^ b;
            crc16_bit = {c[14:12], c[11] ^ fb, c[10:5], c[4] ^ fb, c[3:0], fb};
        end
    endfunction

    function [15:0] crc16_step2;
        input [15:0] c;
        input [1:0]  d;
        begin
            crc16_step2 = crc16_bit(crc16_bit(c, d[0]), d[1]);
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
    // 1. Dedicated 1-BSRAM TX FIFO + 1-BSRAM RX FIFO (512 x 36b = 255 frames)
    // =========================================================================
    (* syn_ramstyle = "block_ram" *) reg [35:0] tx_fifo [0:511];
    (* syn_ramstyle = "block_ram" *) reg [35:0] rx_fifo [0:511];

    reg [8:0]  tx_wptr, tx_rptr;
    reg [7:0]  tx_ack_ptr; // frame-aligned (even word address = {tx_ack_ptr, 1'b0})
    reg [7:0]  rx_wptr;    // frame-aligned (even word address = {rx_wptr, do_rx_wr_hi})
    reg [8:0]  rx_rptr;
    reg        tx_hi_pend;
    reg [35:0] tx_hi_buf;
    reg        tx_busy, tx_rd_v;
    reg        tx_is_ctrl_r;
    reg        tx_nak_r;
    reg        tx_sync_r;
    reg [2:0]  tx_seq_base;
    reg [2:0]  tx_seq_send;
    reg        tx_rewind_pend;
    reg        peer_pause_r;
    reg [5:0]  tx_gap_cnt;
    reg [4:0]  tx_gap_stride;
    reg [10:0] tx_rto_cnt;
    reg [5:0]  tx_idle_ack_cnt;

    reg [1:0]  rx_hd_st;
    reg [35:0] rx_lo_r;
    reg [35:0] rx_hi_r;

    reg [3:0]  tx_sym;
    reg [3:0]  tx_div;
    reg        tx_tog_r;
    reg [6:0]  tx_dat_r;
    reg [3:0]  tx_lo_rem_r;
    reg [15:0] tx_crc;

    reg [7:0]  rx_s0, rx_s1, rx_s2, rx_s3;
    reg        rx_tog_stab;
    reg [31:0] rx_sh;
    reg [9:0]  rx_hdr;
    reg [3:0]  rx_sym;
    reg [15:0] rx_crc;
    reg [6:0]  rx_crc_buf;
    reg [2:0]  rx_crc_st;
    reg [1:0]  rx_crc_lo2_r;
    reg        rx_crc_ok_r;
    reg        rx_synced;
    reg [5:0]  rx_idle_cnt;
    reg        rx_crc_consec;
    reg [2:0]  rx_expect_seq;
    reg        rx_ack_dirty;
    reg [2:0]  rx_unacked_cnt;
    reg        rx_nak_req;
    reg        rx_sync_tx_pend;
    reg        local_rx_pause;
    reg        last_sent_pause;
    (* syn_preserve = 1 *) reg rx_head_v_r;

    // Proven 0-error asymmetric 7-bit rx_s2 PHY @ 81.0 MHz:
    //   Master (tp_rank==0): TOG=12/HALF=5 (148.1 ns/sym, 61.7 ns setup / 86.4 ns hold) + CRC-16 + Go-Back-N
    //   Worker (tp_rank==1): TOG=8/HALF=3  ( 98.8 ns/sym, 49.4 ns setup / 49.4 ns hold) + CRC-16 + Go-Back-N
    wire [3:0]  eff_tog_last  = tp_rank ? 4'd7 : (TOG_PERIOD - 1);
    wire [3:0]  eff_half_tick = tp_rank ? 4'd3 : HALF_TICK[3:0];
    wire        rx_tog_fire   = tp_en && (rx_s3[0] != rx_tog_stab) && (rx_s2[0] == rx_s3[0]) && (rx_s1[0] == rx_s3[0]);

    wire [7:0]  tx_used        = tx_wptr[8:1] - tx_ack_ptr;
    wire [2:0]  tx_inflight    = tx_rptr[3:1] - tx_ack_ptr[2:0]; // provably 0..6 (window <= 6)
    wire [7:0]  rx_used        = rx_wptr - rx_rptr[8:1];
    wire        tx_fifo_full   = (&tx_used[7:3]);
    wire        rx_fifo_full   = (&rx_used[7:1]);
    reg         tx_room1_r;
    wire        tx_has_unsent  = (tx_wptr != tx_rptr);
    wire        tx_has_unack   = (tx_wptr[8:1] != tx_ack_ptr) || tx_wptr[0];
    wire        rx_has_frame   = (rx_wptr != rx_rptr[8:1]);
    wire        rx_pause_dirty = (local_rx_pause != last_sent_pause);

    wire        can_send_data  = tp_en && tx_has_unsent && (tx_inflight < 3'd6) && !peer_pause_r &&
                                 !tx_rewind_pend && (tx_gap_cnt == 6'd0);
    wire        need_ctrl_tx   = tp_en && !tx_rewind_pend && (tx_gap_cnt == 6'd0) &&
                                 (rx_sync_tx_pend ||
                                  (!can_send_data && (rx_nak_req || rx_pause_dirty ||
                                                      (rx_ack_dirty && ((rx_unacked_cnt >= 3'd3) || (tx_idle_ack_cnt >= 6'd32))))));

    wire        tun_tx_active  = (tun_st == TUN_SEND);
    wire        tun_tx_push_lo = tp_en && tun_tx_active && !tx_hi_pend && tx_room1_r &&
                                 (!tun_tx_from_rtr_r || tun_tx_rtr_v);
    assign tun_err_ready = tp_en && (tun_st == TUN_IDLE) && !tx_fifo_full;
    assign tun_tx_ready  = tun_st[1];
    assign tx_full       = !tp_en || tx_fifo_full || tx_hi_pend || (tun_st != TUN_IDLE);

    // Full 256-bit canonical tunnel serialization (preserves full 16-bit hardware nonce in [15:0]!)
    wire [7:0]  tun_tx_tag_w   = {6'b111111, tun_tx_word}; // 0xFC, 0xFD, 0xFE, 0xFF
    wire [63:0] tun_w0_canon   = tun_tx_token[63:0];
    wire [63:0] tun_w1_canon   = {tun_tx_token[127:120], 5'd0, tun_tx_token[114:64]};
    wire [63:0] tun_w2_canon   = tun_tx_token[191:128];
    wire [63:0] tun_w3_canon   = {tun_tx_token[255:240], 5'd0, tun_tx_token[234:192]};
    wire [63:0] tun_buf_word_w = (tun_tx_word == 2'd0) ? tun_w0_canon :
                                 (tun_tx_word == 2'd1) ? tun_w1_canon :
                                 (tun_tx_word == 2'd2) ? tun_w2_canon : tun_w3_canon;
    wire [63:0] tun_err_word_w = (tun_tx_word == 2'd3) ? {`PE_SINK, 8'd0, `TTYPE_ERROR, tun_err_req_r, 24'd0} :
                                 (tun_tx_word == 2'd2) ? {60'd0, tun_err_code_r} : 64'd0;
    wire [63:0] tun_tx_data_w  = tun_tx_is_err_r ? tun_err_word_w : tun_buf_word_w;

    // 14-symbol x 7-bit TX mux (mask only the 7-bit symbol output on ctrl frames -> saves 36 LUTs!)
    reg [35:0]  tx_rd_d, rx_rd_d;
    wire [9:0]  tx_hdr_w   = {tx_is_ctrl_r, local_rx_pause, tx_nak_r, rx_expect_seq, tx_seq_send, tx_sync_r};

    reg [6:0] tx_sym_raw_w;
    always @(*) begin
        case (tx_sym)
            4'd0:    tx_sym_raw_w = tx_hdr_w[6:0];
            4'd1:    tx_sym_raw_w = {tx_is_ctrl_r ? 4'd0 : tx_rd_d[3:0], tx_hdr_w[9:7]};
            4'd2:    tx_sym_raw_w = tx_rd_d[10:4];
            4'd3:    tx_sym_raw_w = tx_rd_d[17:11];
            4'd4:    tx_sym_raw_w = tx_rd_d[24:18];
            4'd5:    tx_sym_raw_w = tx_rd_d[31:25];
            4'd6:    tx_sym_raw_w = {tx_rd_d[2:0], tx_lo_rem_r};
            4'd7:    tx_sym_raw_w = tx_rd_d[9:3];
            4'd8:    tx_sym_raw_w = tx_rd_d[16:10];
            4'd9:    tx_sym_raw_w = tx_rd_d[23:17];
            4'd10:   tx_sym_raw_w = tx_rd_d[30:24];
            4'd11:   tx_sym_raw_w = {tx_crc[1:0], tx_is_ctrl_r ? 5'd0 : tx_rd_d[35:31]};
            4'd12:   tx_sym_raw_w = tx_crc[8:2];
            default: tx_sym_raw_w = tx_crc[15:9];
        endcase
    end
    wire [6:0] tx_sym_dat_w = (tx_is_ctrl_r && (tx_sym >= 4'd2) && (tx_sym <= 4'd10)) ? 7'd0 : tx_sym_raw_w;

    // RX header & atomic rx_fifo write (uncommitted until sym 13 passes CRC-16 -> 0 rollback logic!)
    wire        rx_hdr_ctrl   = rx_hdr[9];
    wire        rx_hdr_pause  = rx_hdr[8];
    wire        rx_hdr_nak    = rx_hdr[7];
    wire [2:0]  rx_hdr_ack    = rx_hdr[6:4];
    wire [2:0]  rx_hdr_seq    = rx_hdr[3:1];
    wire        rx_hdr_sync   = rx_hdr[0];
    wire        rx_seq_match  = (rx_hdr_seq == rx_expect_seq);
    wire        rx_end_crc_ok = rx_crc_ok_r && (rx_s2[7:1] == rx_crc[15:9]);
    wire [35:0] rx_word0_w    = {rx_s2[4:1], rx_sh[31:0]};
    wire [35:0] rx_word1_w    = {rx_s2[5:1], rx_sh[30:0]};

    wire        bulk_tx_push_lo = tp_en && tx_push && !tx_full;
    wire        do_tx_wr_lo     = tun_tx_push_lo || bulk_tx_push_lo;
    wire [7:0]  eff_tx_tag      = tun_tx_push_lo ? tun_tx_tag_w  : tx_tag;
    wire [63:0] eff_tx_data     = tun_tx_push_lo ? tun_tx_data_w : tx_data;
    wire        do_tx_wr        = tx_hi_pend || do_tx_wr_lo;
    wire [35:0] tx_wd36         = tx_hi_pend ? tx_hi_buf : eff_tx_data[35:0];

    wire        do_tx_rd_lo = !tx_busy && !tx_rd_v && !need_ctrl_tx && can_send_data;
    wire        do_tx_rd_hi = tp_en && tx_busy && !tx_is_ctrl_r && (tx_sym == 4'd5) && (tx_div == eff_tog_last);
    wire        do_tx_rd    = do_tx_rd_lo || do_tx_rd_hi;

    wire        rx_sym_fire = rx_tog_fire && rx_synced;
    wire        rx_data_en  = !rx_hdr_ctrl && rx_seq_match && !rx_fifo_full;
    wire        do_rx_wr_lo = rx_sym_fire && (rx_sym == 4'd6)  && rx_data_en;
    wire        do_rx_wr_hi = rx_sym_fire && (rx_sym == 4'd11) && rx_data_en;
    wire        do_rx_end   = rx_sym_fire && (rx_sym == 4'd13);
    wire        do_rx_ok    = do_rx_end && rx_end_crc_ok;
    wire        do_rx_commit = do_rx_ok && rx_data_en;
    wire        do_rx_wr    = do_rx_wr_lo || do_rx_wr_hi;
    wire [8:0]  rx_wr_addr  = {rx_wptr, do_rx_wr_hi};
    wire [35:0] rx_wr_word  = do_rx_wr_lo ? rx_word0_w : rx_word1_w;

    wire        do_rx_rd_lo = tp_en && (rx_hd_st == 2'd0) && rx_has_frame;
    wire        do_rx_rd_hi = tp_en && (rx_hd_st == 2'd1);
    wire        do_rx_dec   = tp_en && (rx_hd_st == 2'd2);
    wire        do_rx_rd    = do_rx_rd_lo || do_rx_rd_hi;
    wire        rx_head_v   = rx_head_v_r;

    always @(posedge clk) begin
        if (do_tx_wr)
            tx_fifo[tx_wptr] <= tx_wd36;
        if (do_tx_rd)
            tx_rd_d <= tx_fifo[tx_rptr];
        if (do_rx_wr)
            rx_fifo[rx_wr_addr] <= rx_wr_word;
        if (do_rx_rd)
            rx_rd_d <= rx_fifo[rx_rptr];
    end

    // synthesis translate_off
    always @(posedge clk) begin
        if (rst_n && !tp_rst && do_tx_wr_lo && tx_hi_pend) begin
            $display("FATAL [pe_link]: back-to-back tx_push collision!");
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

    wire [7:0]  qwd_off     = rh_tag_r - 8'd144;
    wire [4:0]  qwd_rgrp    = qwd_off[6:2];
    wire [1:0]  qwd_pair    = qwd_off[1:0];
    wire [3:0]  qsx_pair    = rh_tag_r[3:0];
    wire [5:0]  qgrp_base   = tp_rank ? 6'd0 : (vec_p0_sub ? 6'd24 : 6'd12);
    wire [6:0]  qgrp_last_w = vec_p0_sub ? 7'd107 : (tp_rank ? 7'd53 : 7'd26);
    wire [8:0]  vec_base    = tp_rank ? 9'd0 : 9'd144;

    reg         qimp_hi_r;
    reg [6:0]   qgrp_rx_cnt;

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
    wire [63:0] rx_tun_w0_canon = rx_tun_w0;
    assign tun_rx_valid         = rx_head_v && rx_tun3_ok;
    assign tun_rx_token         = {rh_data_canon, rx_tun_w2, rx_tun_w1_canon, rx_tun_w0_canon};
    assign tun_rx_is_err        = rh_is_err_r;
    assign tun_rx_req_id        = rh_req_id_r;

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
    assign link_rx_frame_fire = do_rx_commit;
    assign link_hop_fire      = do_tx_rd_lo || rx_head_pop;
    assign dbg_busy      = (tun_st != TUN_IDLE) || tx_busy || tx_rd_v || tx_hi_pend || tx_has_unack ||
                           rx_has_frame || (rx_hd_st != 2'd0) || qimp_v_r;
    assign dbg_cap_err   = cap_err_sticky;
    assign dbg_link_err  = link_err_sticky;

    wire [2:0]  ack_delta    = rx_hdr_ack - tx_seq_base;
    wire        ack_valid_ok = (ack_delta != 3'd0) && (ack_delta <= tx_inflight);
    wire        rx_is_dup    = (rx_hdr_seq == (rx_expect_seq - 3'd1));

    // =========================================================================
    // 3. No-Async-Reset Datapath, Counters & Single Shared TX/RX 2b/cyc CRC-16
    // =========================================================================
    wire [3:0] tx_div_p1 = eff_half_tick + 4'd1;
    wire [3:0] tx_div_p2 = eff_half_tick + 4'd2;
    wire [3:0] tx_div_p3 = eff_half_tick + 4'd3;

    // Single shared TX CRC-16 engine (~20 LUTs instead of 7 branches = -150 LUTs!)
    wire [4:0] tx_hi5_m  = tx_is_ctrl_r ? 5'd0 : tx_rd_d[35:31];
    wire       tx_c_en   = tx_busy &&
                           (((tx_sym < 4'd11) && ((tx_div == tx_div_p1) || (tx_div == tx_div_p2) ||
                                                  (tx_div == tx_div_p3) || (tx_div == eff_tog_last))) ||
                            ((tx_sym == 4'd11) && (tx_div <= 4'd2)));
    wire       tx_c_1b   = (tx_sym < 4'd11) ? (tx_div == eff_tog_last) : (tx_div == 4'd2);
    wire [1:0] tx_c_d    = (tx_sym == 4'd11)
                           ? ((tx_div == 4'd0) ? tx_hi5_m[1:0] :
                              (tx_div == 4'd1) ? tx_hi5_m[3:2] : {1'b0, tx_hi5_m[4]})
                           : ((tx_div == tx_div_p1) ? tx_dat_r[1:0] :
                              (tx_div == tx_div_p2) ? tx_dat_r[3:2] :
                              (tx_div == tx_div_p3) ? tx_dat_r[5:4] : {1'b0, tx_dat_r[6]});
    wire [15:0] tx_crc_next = tx_c_1b ? crc16_bit(tx_crc, tx_c_d[0]) : crc16_step2(tx_crc, tx_c_d);
    wire [15:0] rx_crc_next = (rx_crc_st == 3'd1) ? crc16_bit(rx_crc, rx_crc_buf[0])
                                                  : crc16_step2(rx_crc, rx_crc_buf[1:0]);
    wire        link_sync_rst = !rst_n || tp_rst || !tp_en;

    always @(posedge clk) begin
        rx_s0 <= link_rx_in;
        rx_s1 <= rx_s0;
        rx_s2 <= rx_s1;
        rx_s3 <= rx_s2;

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
            tx_lo_rem_r <= tx_rd_d[35:32];

        // TX dat_r + shared 2-bit/cycle CRC-16-CCITT
        if (link_sync_rst || !tx_busy) begin
            tx_crc <= 16'hFFFF;
            if (link_sync_rst) tx_dat_r <= 7'd0;
        end else begin
            if (tx_div == eff_half_tick)
                tx_dat_r <= tx_sym_dat_w;
            if (tx_c_en)
                tx_crc <= tx_crc_next;
        end

        // RX shift registers & shared 2-bit/cycle CRC-16-CCITT
        if (link_sync_rst || (!rx_tog_fire && (rx_idle_cnt == 6'd36))) begin
            rx_crc    <= 16'hFFFF;
            rx_crc_st <= 3'd0;
        end else if (rx_sym_fire) begin
            if (rx_sym == 4'd0) begin
                rx_hdr[6:0] <= rx_s2[7:1];
                rx_crc      <= 16'hFFFF;
                rx_crc_buf  <= rx_s2[7:1];
                rx_crc_st   <= 3'd4;
            end else if (rx_sym == 4'd1) begin
                rx_hdr[9:7] <= rx_s2[3:1];
                rx_sh       <= {rx_s2[7:4], 28'd0};
                rx_crc_buf  <= rx_s2[7:1];
                rx_crc_st   <= 3'd4;
            end else if (rx_sym < 4'd6) begin
                rx_sh       <= {rx_s2[7:1], rx_sh[31:7]};
                rx_crc_buf  <= rx_s2[7:1];
                rx_crc_st   <= 3'd4;
            end else if (rx_sym == 4'd6) begin
                rx_sh       <= {1'b0, rx_s2[7:5], 28'd0};
                rx_crc_buf  <= rx_s2[7:1];
                rx_crc_st   <= 3'd4;
            end else if (rx_sym < 4'd11) begin
                rx_sh       <= {1'b0, rx_s2[7:1], rx_sh[30:7]};
                rx_crc_buf  <= rx_s2[7:1];
                rx_crc_st   <= 3'd4;
            end else if (rx_sym == 4'd11) begin
                rx_crc_lo2_r <= rx_s2[7:6];
                rx_crc_buf   <= {2'd0, rx_s2[5:1]};
                rx_crc_st    <= 3'd3;
            end else if (rx_sym == 4'd12) begin
                rx_crc_ok_r <= (rx_crc_lo2_r == rx_crc[1:0]) && (rx_s2[7:1] == rx_crc[8:2]);
            end
        end else if (rx_crc_st != 3'd0) begin
            rx_crc     <= rx_crc_next;
            rx_crc_buf <= {2'd0, rx_crc_buf[6:2]};
            rx_crc_st  <= rx_crc_st - 3'd1;
        end

        // Self-clearing timers (no link_sync_rst fanout!)
        if ((tx_inflight == 3'd0) || (do_rx_ok && ack_valid_ok) || tx_rewind_pend)
            tx_rto_cnt <= 11'd0;
        else if (tx_rto_cnt == 11'd2047)
            tx_rto_cnt <= 11'd0;
        else
            tx_rto_cnt <= tx_rto_cnt + 11'd1;

        if (!rx_ack_dirty || tx_busy || tx_rd_v)
            tx_idle_ack_cnt <= 6'd0;
        else if (tx_idle_ack_cnt != 6'd63)
            tx_idle_ack_cnt <= tx_idle_ack_cnt + 6'd1;

        if (!tx_busy) begin
            if (tx_rd_v || need_ctrl_tx) begin
                tx_sym <= 4'd0;
                tx_div <= 4'd0;
            end
        end else if (tx_div == eff_tog_last) begin
            tx_div <= 4'd0;
            if (tx_sym == 4'd13) tx_sym <= 4'd0;
            else                 tx_sym <= tx_sym + 4'd1;
        end else begin
            tx_div <= tx_div + 4'd1;
        end

        // Sync-reset-only FIFO pointers & gap/idle timers (<60 loads -> frees LW clock!)
        if (link_sync_rst) begin
            tx_wptr         <= 9'd0;
            tx_rptr         <= 9'd0;
            tx_ack_ptr      <= 8'd0;
            rx_wptr         <= 8'd0;
            rx_rptr         <= 9'd0;
            tx_gap_cnt      <= 6'd48;
            tx_gap_stride   <= 5'd0;
            rx_idle_cnt     <= 6'd0;
            qgrp_rx_cnt     <= 7'd0;
            rx_sym          <= 4'd0;
        end else begin
            if (do_tx_wr) tx_wptr <= tx_wptr + 9'd1;
            if (do_rx_rd) rx_rptr <= rx_rptr + 9'd1;

            if (do_tx_rd)
                tx_rptr <= tx_rptr + 9'd1;
            else if (!tx_busy && !tx_rd_v && (tx_gap_cnt == 6'd0) && tx_rewind_pend && !(do_rx_ok && ack_valid_ok))
                tx_rptr <= {tx_ack_ptr, 1'b0};

            if (!tx_busy) begin
                if (!(tx_rd_v || need_ctrl_tx)) begin
                    if (tx_gap_cnt != 6'd0) begin
                        tx_gap_cnt <= tx_gap_cnt - 6'd1;
                    end else if (tx_rewind_pend && !(do_rx_ok && ack_valid_ok)) begin
                        tx_gap_cnt    <= 6'd48;
                        tx_gap_stride <= 5'd0;
                    end
                end
            end else if ((tx_div == eff_tog_last) && (tx_sym == 4'd13)) begin
                if (tx_gap_stride == 5'd31) begin
                    tx_gap_stride <= 5'd0;
                    tx_gap_cnt    <= 6'd48;
                end else begin
                    tx_gap_stride <= tx_gap_stride + 5'd1;
                end
            end

            if (rx_tog_fire) begin
                rx_idle_cnt <= 6'd0;
                if (rx_synced) begin
                    if (rx_sym != 4'd13) rx_sym <= rx_sym + 4'd1;
                    else                 rx_sym <= 4'd0;
                end
                if (do_rx_ok) begin
                    if (!(rx_hdr_ctrl && rx_hdr_sync) && ack_valid_ok)
                        tx_ack_ptr <= tx_ack_ptr + {5'd0, ack_delta};
                    if (do_rx_commit)
                        rx_wptr <= rx_wptr + 8'd1;
                end
            end else begin
                if (rx_idle_cnt == 6'd36) begin
                    rx_sym      <= 4'd0;
                    rx_idle_cnt <= 6'd37;
                end else if (rx_idle_cnt != 6'd63) begin
                    rx_idle_cnt <= rx_idle_cnt + 6'd1;
                end
            end

            if (tp_qgrp_clr || err_flush_valid) begin
                qgrp_rx_cnt <= 7'd0;
            end else if (qimp_out_fire && qimp_was_hi_r && !tp_qgrp_done) begin
                qgrp_rx_cnt <= qgrp_rx_cnt + 7'd1;
            end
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
    // 4. Control & Reliable Dual-PMOD 7-Bit Toggle-Strobe PHY (Async-Reset Control Only)
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_hi_pend         <= 1'b0;
            tx_room1_r         <= 1'b1;
            tx_busy            <= 1'b0;
            tx_rd_v            <= 1'b0;
            tx_is_ctrl_r       <= 1'b0;
            tx_nak_r           <= 1'b0;
            tx_sync_r          <= 1'b0;
            tx_seq_base        <= 3'd0;
            tx_seq_send        <= 3'd0;
            tx_rewind_pend     <= 1'b0;
            peer_pause_r       <= 1'b0;
            rx_hd_st           <= 2'd0;
            rx_head_v_r        <= 1'b0;
            tx_tog_r           <= 1'b0;
            link_tx_out        <= 8'd0;
            rx_tog_stab        <= 1'b0;
            rx_synced          <= 1'b0;
            rx_crc_consec      <= 1'b0;
            rx_expect_seq      <= 3'd0;
            rx_ack_dirty       <= 1'b0;
            rx_unacked_cnt     <= 3'd0;
            rx_nak_req         <= 1'b0;
            rx_sync_tx_pend    <= 1'b1;
            local_rx_pause     <= 1'b0;
            last_sent_pause    <= 1'b0;
            qimp_hi_r          <= 1'b0;
            qimp_v_r           <= 1'b0;
            tp_qgrp_done       <= 1'b0;
            tun_st             <= TUN_IDLE;
            tun_tx_is_err_r    <= 1'b0;
            tun_tx_from_rtr_r  <= 1'b0;
            tun_tx_word        <= 2'd0;
            rx_tun_seq         <= 2'd0;
            cap_err_sticky     <= 1'b0;
            link_err_sticky    <= 1'b0;
            link_crc_err_pulse <= 1'b0;
        end else if (tp_rst || !tp_en) begin
            tx_hi_pend         <= 1'b0;
            tx_room1_r         <= 1'b1;
            tx_busy            <= 1'b0;
            tx_rd_v            <= 1'b0;
            tx_is_ctrl_r       <= 1'b0;
            tx_nak_r           <= 1'b0;
            tx_sync_r          <= 1'b0;
            tx_seq_base        <= 3'd0;
            tx_seq_send        <= 3'd0;
            tx_rewind_pend     <= 1'b0;
            peer_pause_r       <= 1'b0;
            rx_hd_st           <= 2'd0;
            rx_head_v_r        <= 1'b0;
            tx_tog_r           <= 1'b0;
            link_tx_out        <= 8'd0;
            rx_tog_stab        <= rx_s3[0];
            rx_synced          <= 1'b0;
            rx_crc_consec      <= 1'b0;
            rx_expect_seq      <= 3'd0;
            rx_ack_dirty       <= 1'b0;
            rx_unacked_cnt     <= 3'd0;
            rx_nak_req         <= 1'b0;
            rx_sync_tx_pend    <= 1'b1;
            local_rx_pause     <= 1'b0;
            last_sent_pause    <= 1'b0;
            qimp_hi_r          <= 1'b0;
            qimp_v_r           <= 1'b0;
            tp_qgrp_done       <= 1'b0;
            tun_st             <= TUN_IDLE;
            tun_tx_is_err_r    <= 1'b0;
            tun_tx_from_rtr_r  <= 1'b0;
            tun_tx_word        <= 2'd0;
            rx_tun_seq         <= 2'd0;
            link_crc_err_pulse <= 1'b0;
        end else begin
            tx_room1_r         <= !(&tx_used[7:2]);
            link_crc_err_pulse <= 1'b0;

            if (&rx_used[7:6])      local_rx_pause <= 1'b1;
            else if (!rx_used[7])   local_rx_pause <= 1'b0;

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
                default: begin
                    if (tun_tx_rtr_v)
                        tun_st <= TUN_IDLE;
                end
            endcase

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

            if (do_tx_wr_lo)     tx_hi_pend <= 1'b1;
            else if (tx_hi_pend) tx_hi_pend <= 1'b0;

            if (!((tx_inflight == 3'd0) || (do_rx_ok && ack_valid_ok) || tx_rewind_pend) &&
                (tx_rto_cnt == 11'd2047)) begin
                tx_rewind_pend  <= 1'b1;
                link_err_sticky <= 1'b1;
            end

            if (do_rx_rd_lo)      rx_hd_st <= 2'd1;
            else if (do_rx_rd_hi) rx_hd_st <= 2'd2;
            else if (do_rx_dec)   begin rx_hd_st <= 2'd3; rx_head_v_r <= 1'b1; end
            else if (rx_head_pop) begin rx_hd_st <= 2'd0; rx_head_v_r <= 1'b0; end

            tx_rd_v <= do_tx_rd_lo;
            if (do_tx_rd_lo)
                tx_seq_send <= tx_seq_base + tx_inflight[2:0];

            if (!tx_busy) begin
                if (tx_rd_v) begin
                    tx_busy         <= 1'b1;
                    tx_is_ctrl_r    <= 1'b0;
                    tx_nak_r        <= rx_nak_req;
                    tx_sync_r       <= 1'b0;
                    rx_nak_req      <= 1'b0;
                    rx_ack_dirty    <= 1'b0;
                    rx_unacked_cnt  <= 3'd0;
                    last_sent_pause <= local_rx_pause;
                end else if (tx_gap_cnt == 6'd0) begin
                    if (tx_rewind_pend && !(do_rx_ok && ack_valid_ok)) begin
                        tx_rewind_pend <= 1'b0;
                    end else if (need_ctrl_tx) begin
                        tx_busy         <= 1'b1;
                        tx_is_ctrl_r    <= 1'b1;
                        tx_nak_r        <= rx_nak_req;
                        tx_sync_r       <= rx_sync_tx_pend;
                        rx_nak_req      <= 1'b0;
                        rx_sync_tx_pend <= 1'b0;
                        rx_ack_dirty    <= 1'b0;
                        rx_unacked_cnt  <= 3'd0;
                        last_sent_pause <= local_rx_pause;
                    end
                end
            end else if (tx_div == eff_tog_last) begin
                tx_tog_r <= !tx_tog_r;
                if (tx_sym == 4'd13)
                    tx_busy <= 1'b0;
            end
            link_tx_out <= {tx_dat_r, tx_tog_r};

            if (rx_tog_fire) begin
                rx_tog_stab <= rx_s3[0];
                if (do_rx_end) begin
                    if (rx_end_crc_ok) begin
                        rx_crc_consec <= 1'b0;
                        peer_pause_r  <= rx_hdr_pause;

                        if (rx_hdr_ctrl && rx_hdr_sync) begin
                            rx_expect_seq  <= 3'd0;
                            rx_ack_dirty   <= 1'b1;
                            rx_unacked_cnt <= 3'd0;
                            if (tx_inflight != 3'd0) begin
                                tx_seq_base    <= 3'd0;
                                tx_rewind_pend <= 1'b1;
                            end
                        end else begin
                            if (ack_valid_ok)
                                tx_seq_base <= rx_hdr_ack;
                            if (rx_hdr_nak)
                                tx_rewind_pend <= 1'b1;
                        end

                        if (!rx_hdr_ctrl) begin
                            if (rx_seq_match && !rx_fifo_full) begin
                                rx_expect_seq <= rx_expect_seq + 3'd1;
                                rx_ack_dirty  <= 1'b1;
                                if (rx_unacked_cnt != 3'd7)
                                    rx_unacked_cnt <= rx_unacked_cnt + 3'd1;
                            end else if (rx_is_dup) begin
                                rx_ack_dirty <= 1'b1;
                            end else begin
                                rx_nak_req      <= 1'b1;
                                link_err_sticky <= 1'b1;
                            end
                        end
                    end else begin
                        link_err_sticky    <= 1'b1;
                        link_crc_err_pulse <= 1'b1;
                        rx_nak_req         <= 1'b1;
                        if (rx_crc_consec) begin
                            rx_synced     <= 1'b0;
                            rx_crc_consec <= 1'b0;
                        end else begin
                            rx_crc_consec <= 1'b1;
                        end
                    end
                end
            end else if (rx_idle_cnt == 6'd36) begin
                rx_synced     <= 1'b1;
                rx_crc_consec <= 1'b0;
            end

            if (tp_qgrp_clr || err_flush_valid) begin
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

                if (qimp_out_fire && qimp_was_hi_r && (qgrp_rx_cnt == qgrp_last_w))
                    tp_qgrp_done <= 1'b1;
            end
        end
    end

endmodule
