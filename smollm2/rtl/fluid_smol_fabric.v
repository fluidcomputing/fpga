// FLUID-SmolLM2-135M True Canonical 256-Bit Composable Dataflow Fabric (fluid_smol_fabric)
//
// Target: Sipeed Tang Primer 20K (GW2A-LV18PG256C8/I7 + 128 MB DDR3)
//
// 100% CANONICAL FLUID ARCHITECTURE (EXACT WIRE COMPATIBILITY WITH fpga/rtl/fluid & emulator):
//   - Exact 256-bit FLUID tokens (`fpga/rtl/fluid/token_defs.vh`) preserved LOSSLESSLY across
//     `router_fluid_256.v` — ZERO custom 201-bit packets, ZERO stripped bits, ZERO sideband buses!
//   - Activation tensors flow as chunked 64-bit `value` payloads (`2 x Q15.16` per token,
//     `seq_id = 0..287 / 95 / 767`) across the router — ZERO global `smol_tensor_mem`!
//   - Real Dataflow Graph with unmodified `fpga/rtl/fluid/pe_fork.v` (`pe_fork_res`, `pe_fork_qkv`,
//     `pe_fork_gu`) and streaming tagged `pe_vec_add`!
//   - TRUE INTER-PE HARDWARE PARALLELISM (ZERO single-baton self-looping!):
//       * 2 balanced physical parallel `pe_linear_nf4` PEs (`0xD200` 16-MAC + `0xD201` 8-MAC)
//         execute `Q || KV` (576 rows @ 16 MAC/cyc || 384 rows @ 8 MAC/cyc) AND
//         `GATE || UP` (1536 rows @ 16 MAC/cyc || 1536 rows @ 8 MAC/cyc) simultaneously!
//   - HARDWARE-MINTED CAPABILITIES & INGRESS PID BINDING:
//       * Hardware root-of-trust `pe_capmint` (`0xB000`) + 16-bit LFSR nonce + `cap_sealed`
//       * Hardware `host_caller_pid` stamped at fabric ingress (untrusted token caller_pid ignored!)
//       * `fluid_cap_check` inside EVERY SINGLE PE (all 12 PEs!)
//       * Poison-free mid-graph error eviction via `err_flush_valid`/`err_flush_req_id`!

`include "tensor_defs.vh"
`include "pe_interface.vh"

module fluid_smol_fabric #(
    parameter NUM_LAYERS  = `TENSOR_LAYERS,
    parameter VOCAB_SIZE  = `TENSOR_VOCAB,
    parameter ENFORCE_CAP = 1,
    parameter SIG_FILE    = "../../rtl/fluid/tensor/sig_lut.mem",
    parameter EXP_FILE    = "../../rtl/fluid/tensor/exp_lut.mem",

    // Hardware root-of-trust DDR3 beat partitions for pe_capmint (PID 1 & PID 2)
    parameter [31:0]  PID1_BASE   = 32'd0,
    parameter [31:0]  PID1_BOUND  = 32'd4903936,
    parameter [31:0]  PID2_BASE   = 32'd4903936,
    parameter [31:0]  PID2_BOUND  = 32'd8388608,

    // Canonical FLUID Boot PE (0xA000) & SD I/O PE (0xC100) options
    parameter integer AUTO_BOOT       = 0,
    parameter integer ENABLE_HOST_DDR = 1,
    parameter integer TP_ONLY         = 0,
    parameter integer SD_INIT_DIV     = 128,
    parameter integer SD_FAST_DIV     = 2
)(
    input  wire                    clk,
    input  wire                    rst,        // active-high ddr_rst
    input  wire                    calib_done,

    // Canonical 256-bit FLUID token ingress (CapMint -> 0xB000, Prompt -> 0xD000)
    // Hardware-authenticated ingress caller PID is stamped onto every host token!
    input  wire [15:0]             host_caller_pid,
    input  wire [`TOKEN_WIDTH-1:0] host_in_token,
    input  wire                    host_in_valid,
    output wire                    host_in_ready,

    // Canonical 256-bit FLUID token egress (CapResponse, Prediction, or ERROR -> PE_SINK)
    output wire [`TOKEN_WIDTH-1:0] host_out_token,
    output wire                    host_out_valid,
    input  wire                    host_out_ready,
    output wire                    host_cap_resp_v,
    output wire [127:0]            host_cap_resp_tail,

    // Host DDR3 single-beat READ / WRITE interface (capability-sealed upload!)
    input  wire                    host_ddr_valid,
    input  wire                    host_ddr_is_wr,
    input  wire [22:0]             host_ddr_beat,
    input  wire [127:0]            host_ddr_wdata,
    input  wire [`TOKEN_WIDTH-1:0] host_ddr_cap_tok,
    input  wire [31:0]             host_ddr_chk_base,
    input  wire [31:0]             host_ddr_chk_len,
    output wire                    host_ddr_cap_ok,
    output wire [3:0]              host_ddr_cap_err,
    output wire                    host_ddr_ready,
    output wire                    host_ddr_rvalid,
    output wire [127:0]            host_ddr_rdata,

    // Gowin DDR3MI native interface
    input  wire                    cmd_ready,
    output wire [2:0]              cmd,
    output wire                    cmd_en,
    output wire [26:0]             addr,
    input  wire                    wr_data_rdy,
    output wire [127:0]            wr_data,
    output wire                    wr_data_en,
    output wire                    wr_data_end,
    output wire [15:0]             wr_data_mask,
    input  wire [127:0]            rd_data,
    input  wire                    rd_data_valid,

    // Physical MicroSD SPI pins (driven by canonical PE_SD_IO 0xC100)
    output wire                    sd_clk,
    output wire                    sd_mosi,
    input  wire                    sd_miso,
    output wire                    sd_cs_n,

    // Canonical PE_BOOT (0xA000) + PE_SD_IO (0xC100) status & telemetry
    output wire                    boot_active,
    output wire                    boot_done,
    output wire                    boot_graph_valid,
    output wire                    boot_card_sdhc,
    output wire [7:0]              boot_status,
    output wire [7:0]              boot_n_edges,
    output wire [7:0]              boot_lfsr8,
    output wire [22:0]             boot_beats,

    // Canonical Inter-Board Link PE (PE_LINK = 0xC200, PMOD0+PMOD1 6b T9-free + tog + CRC-5 full-duplex 2-board TP!)
    input  wire [1:0]              tp_mode,
    input  wire                    tp_rst,
    input  wire [3:0]              link_tog_p,
    output wire [7:0]              link_tx_out,
    input  wire [7:0]              link_rx_in,

    // Live hardware observability
    output wire                    dbg_busy,
    output wire                    dbg_qkv_parallel,
    output wire                    dbg_gu_parallel,
    output wire                    dbg_cap_err,
    output wire [31:0]             dbg_hop_cnt,
    // Phase-0 profiling pulses: {lm_head, attn_busy, lin_ddr_stall, lin1_mac, lin0_mac, ddr_pe_beat}
    output wire [5:0]              dbg_prof,
    output wire                    dbg_link_tx_f,
    output wire                    dbg_link_rx_f
);

    wire rst_n = !rst;

    // DDR3-safe inference fabric soft-reset on tp_rst (waits for u_ddr_bridge idle -> zero UG290 violation!)
    wire ddr_cmd_idle;
    reg        soft_rst_pend_r;
    reg  [1:0] soft_rst_cnt_r;
    reg        inf_rst_n_r;
    wire       ddr_soft_drain = soft_rst_pend_r || (soft_rst_cnt_r != 2'd0);
    wire       ddr_soft_clear = (soft_rst_cnt_r == 2'd1);
    wire       inf_rst_n      = rst_n && inf_rst_n_r;
    wire       inf_rst        = !inf_rst_n;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            soft_rst_pend_r <= 1'b0;
            soft_rst_cnt_r  <= 2'd0;
            inf_rst_n_r     <= 1'b0;
        end else if (tp_rst) begin
            soft_rst_pend_r <= 1'b1;
            inf_rst_n_r     <= 1'b1;
        end else if (soft_rst_pend_r) begin
            if (ddr_cmd_idle) begin
                soft_rst_pend_r <= 1'b0;
                soft_rst_cnt_r  <= 2'd3;
                inf_rst_n_r     <= 1'b0;
            end
        end else if (soft_rst_cnt_r != 2'd0) begin
            soft_rst_cnt_r <= soft_rst_cnt_r - 2'd1;
            inf_rst_n_r    <= (soft_rst_cnt_r == 2'd1);
        end else begin
            inf_rst_n_r <= 1'b1;
        end
    end

    // =========================================================================
    // 1. Lossless 256-Bit Zero-Storage FLUID Token Router (N_IN=8, N_OUT=11)
    //    + 3 Direct Canonical 256-Bit Point-to-Point FLUID Channels!
    // =========================================================================
    // Outputs (11):
    //   0: PE_ID_EMBED      1: PE_ID_FORK_RES   2: PE_ID_RMSNORM   3: PE_ID_FORK_QKV (Q||KV & GATE||UP)
    //   4: PE_ID_MATMUL_Q   5: PE_ID_MATMUL_K   6: PE_ID_ROPE      7: PE_ID_ATTN_KV
    //   8: PE_ID_SWIGLU     9: PE_ID_VEC_ADD   10: PE_SINK
    //
    // Router Inputs (exact power-of-2 N_IN=8 -> Gowin MUX2_LUT6 optimum!):
    //   0: host_in          1: fork_res         2: pe_rmsnorm      3: fork_qkv
    //   4: pe_lin0          5: pe_lin1          6: pe_attn_gqa     7: pe_vec_add
    //
    // Direct Canonical 256-Bit Point-to-Point FLUID Channels (single-consumer edges,
    // with TTYPE_ERROR bypass to PE_SINK + err_flush_valid):
    //   - pe_embed  -> pe_fork_res  (2:1 local merge at u_fork_res)
    //   - pe_rope   -> pe_attn_gqa  (2:1 local merge at u_attn)
    //   - pe_swiglu -> pe_lin0      (2:1 local merge at u_lin0)
    //   - pe_capmint (0xB000) on direct canonical 256-bit host boundary
    localparam N_IN  = 8;
    localparam N_OUT = 12;
    localparam [N_OUT*16-1:0] DEST_IDS = {
        `PE_ID_LINK,       // 11 (256-bit transparent inter-board FLUID router tunnel!)
        `PE_SINK,          // 10
        `PE_ID_VEC_ADD,    // 9
        `PE_ID_SWIGLU,     // 8
        `PE_ID_ATTN_KV,    // 7
        `PE_ID_ROPE,       // 6
        `PE_ID_MATMUL_K,   // 5
        `PE_ID_MATMUL_Q,   // 4
        `PE_ID_FORK_QKV,   // 3
        `PE_ID_RMSNORM,    // 2
        `PE_ID_FORK_RES,   // 1
        `PE_ID_EMBED       // 0
    };

    wire [N_IN*`TOKEN_WIDTH-1:0] r_in_tokens;
    wire [N_IN-1:0]              r_in_valids;
    wire [N_IN-1:0]              r_in_readys;
    wire [N_IN-1:0]              r_in_sealed;

    (* syn_keep = 1 *) wire [`TOKEN_WIDTH-1:0] r_out_tok;
    wire                         r_out_sealed;
    wire [N_OUT-1:0]             r_out_valids;
    wire [N_OUT-1:0]             r_out_readys;

    wire                         rtr_err_flush_v;
    wire [7:0]                   rtr_err_flush_req;
    wire                         rtr_busy;

    // Direct canonical 256-bit point-to-point channel wires (declared before use!)
    wire [`TOKEN_WIDTH-1:0]      emb_out_tok, rope_out_tok, sw_out_tok, fres_p0_tok;
    wire                         emb_out_v,   rope_out_v,   sw_out_v,   fres_p0_v;
    wire                         emb_dir_lo,  emb_dir_hi,  sw_dir_lo,   sw_dir_hi, sw_dir_cap;
    wire                         emb_out_rdy, rope_out_rdy, sw_out_rdy, fres_p0_rdy;
    wire                         emb_out_sealed, rope_out_sealed, sw_out_sealed, fres_p0_sealed;

    wire [`TOKEN_WIDTH-1:0]      fres_in_tok, attn_in_tok, fqkv_in_tok;
    wire                         fres_in_v,   attn_in_v,   fqkv_in_v;
    wire                         fres_in_rdy, attn_in_rdy, fqkv_in_rdy;
    wire                         fres_in_sealed, attn_in_sealed, fqkv_in_sealed;

    // Straggler filter for flushed req_id (active from err_flush_valid until next host prompt!)
    reg       killed_req_v;
    reg [7:0] killed_req_id;
    reg       rope_killed_r, emb_killed_r, sw_killed_r, fres_p0_killed_r;
    wire      err_flush_valid;
    wire [7:0] err_flush_req_id;
    // Router kill path uses pure FF killed_req_v (latched 1 cycle earlier on dir_err_fire / link_tun_rx_r1_err)
    // + local rtr_err_flush_v -> cuts 6.5 ns dir_err_flush_v -> err_flush_valid -> kill_id -> u_router path!
    wire      kill_active = killed_req_v || rtr_err_flush_v;
    wire [7:0] kill_id    = rtr_err_flush_v ? rtr_err_flush_req : killed_req_id;

    wire emb_is_err  = (`GET_TYPE(emb_out_tok)  == `TTYPE_ERROR);
    wire rope_is_err = (`GET_TYPE(rope_out_tok) == `TTYPE_ERROR);
    wire sw_is_err   = (`GET_TYPE(sw_out_tok)   == `TTYPE_ERROR);

    // Registered 1-FF straggler checks on all direct channels (breaks dir_err_flush_v -> u_vec_add/h_cap_tail!)
    wire rope_killed    = rope_killed_r;
    wire emb_killed     = emb_killed_r;
    wire sw_killed      = sw_killed_r;
    wire fres_p0_killed = fres_p0_killed_r;

    wire emb_dir_v   = emb_dir_lo && !emb_killed;
    wire rope_dir_v  = rope_out_v && !rope_is_err && !rope_killed;
    wire sw_dir_v    = sw_out_v   && !sw_is_err   && !sw_killed;

    wire emb_err_v   = emb_out_v  &&  emb_is_err  && !emb_killed;
    wire rope_err_v  = rope_out_v &&  rope_is_err && !rope_killed;
    wire sw_err_v    = sw_out_v   &&  sw_is_err   && !sw_killed;

    wire emb_dir_fire  = emb_dir_v  && fres_in_rdy;
    wire rope_dir_fire = rope_dir_v && attn_in_rdy;
    wire sw_dir_fire   = sw_dir_v   && fqkv_in_rdy;
    wire fres_p0_fire  = fres_p0_v  && fres_p0_rdy;
    wire boot_hop_fire, link_hop_fire;
    reg  boot_hop_fire_r, link_hop_fire_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            boot_hop_fire_r <= 1'b0;
            link_hop_fire_r <= 1'b0;
        end else begin
            boot_hop_fire_r <= boot_hop_fire;
            link_hop_fire_r <= link_hop_fire;
        end
    end
    wire [1:0] ext_hop_inc = (boot_hop_fire_r || link_hop_fire_r) ? 2'd1 :
                             ({1'b0, emb_dir_fire} + {1'b0, rope_dir_fire} + {1'b0, sw_dir_fire} + {1'b0, fres_p0_fire});

    router_fluid_256 #(
        .N_IN    (N_IN),
        .N_OUT   (N_OUT),
        .DEST_IDS(DEST_IDS)
    ) u_router (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_tokens       (r_in_tokens),
        .in_valids       (r_in_valids),
        .in_readys       (r_in_readys),
        .in_cap_sealed   (r_in_sealed),
        .out_token       (r_out_tok),
        .out_cap_sealed  (r_out_sealed),
        .out_valids      (r_out_valids),
        .out_readys      (r_out_readys),
        .err_flush_valid (rtr_err_flush_v),
        .err_flush_req_id(rtr_err_flush_req),
        .kill_req_valid  (kill_active),
        .kill_req_id     (kill_id),
        .ext_hop_inc     (ext_hop_inc),
        .dbg_busy        (rtr_busy),
        .dbg_hop_cnt     (dbg_hop_cnt)
    );

    `define R_IN_TOK(idx) r_in_tokens[(idx)*`TOKEN_WIDTH +: `TOKEN_WIDTH]

    // Local 2:1 canonical 256-bit merges at the 3 direct-channel consumers (split emb_dir_lo/hi breaks 221-fanout out_is_err_r!)
    assign fres_in_tok[127:  0] = emb_dir_lo ? emb_out_tok[127:  0] : r_out_tok[127:  0];
    assign fres_in_tok[255:128] = emb_dir_hi ? emb_out_tok[255:128] : r_out_tok[255:128];
    assign fres_in_v            = emb_dir_v || r_out_valids[1];
    assign fres_in_sealed       = emb_dir_lo ? emb_out_sealed : r_out_sealed;
    assign r_out_readys[1]      = fres_in_rdy && !(emb_out_v && !emb_killed);

    wire rope_dir_raw      = rope_out_v && !rope_is_err;
    assign attn_in_tok     = rope_dir_raw ? rope_out_tok    : r_out_tok;
    assign attn_in_v       = rope_dir_v   || r_out_valids[7];
    assign attn_in_sealed  = rope_dir_raw ? rope_out_sealed : r_out_sealed;
    assign r_out_readys[7] = attn_in_rdy  && !(rope_out_v && !rope_killed);

    // Split sw_dir_lo/hi/cap keeps cap-header fanout=18 (cuts out_dir_lo_r -> u_fork_qkv/u_cap/CE by -4.5 ns!)
    assign fqkv_in_tok[111:  0] = sw_dir_lo  ? sw_out_tok[111:  0] : r_out_tok[111:  0];
    assign fqkv_in_tok[127:112] = sw_dir_cap ? sw_out_tok[127:112] : r_out_tok[127:112];
    assign fqkv_in_tok[255:128] = sw_dir_hi  ? sw_out_tok[255:128] : r_out_tok[255:128];
    assign fqkv_in_v            = (sw_dir_cap && !sw_killed) || (r_out_valids[3] && !(sw_out_v && !sw_killed));
    assign fqkv_in_sealed       = sw_dir_cap ? sw_out_sealed : r_out_sealed;
    assign r_out_readys[3]      = fqkv_in_rdy && !(sw_out_v && !sw_killed);

    wire [`TOKEN_WIDTH-1:0] lin0_in_tok = r_out_tok;
    wire                    lin0_in_v   = r_out_valids[4];
    wire                    lin0_in_rdy = r_out_readys[4];

    // Hardware ingress authentication: stamp hardware `host_caller_pid` onto token[31:16]
    // and verify against pe_capmint's internal hardware Capability Table!
    wire [`TOKEN_WIDTH-1:0] host_in_tok_auth  = {host_in_token[255:32],    host_caller_pid, host_in_token[15:0]};
    wire [`TOKEN_WIDTH-1:0] host_ddr_cap_auth = {host_ddr_cap_tok[255:32], host_caller_pid, host_ddr_cap_tok[15:0]};

    wire                    host_cap_sealed;
    wire                    host_ddr_sealed;
    wire [63:0]             host_ddr_err_full;

    wire                    host_to_boot    = (`GET_DEST(host_in_tok_auth) == `PE_ID_BOOT);
    wire                    host_to_capmint = (`GET_DEST(host_in_tok_auth) == `PE_ID_CAPMINT);
    wire                    host_to_sdio    = (`GET_DEST(host_in_tok_auth) == `PE_ID_SD_IO);
    wire                    host_to_ctrl    = host_to_boot || host_to_capmint || host_to_sdio;

    wire                    capmint_in_ready;
    wire [`TOKEN_WIDTH-1:0] capmint_out_tok;
    wire                    capmint_out_valid;
    wire                    capmint_out_sealed;
    wire                    capmint_out_ready;

    // Canonical PE_BOOT (0xA000) & PE_SD_IO (0xC100) shared 256-bit control-plane bus
    // (1 single 4:1 canonical 256-bit token bus shared by PE_CAPMINT, PE_SD_IO, PE_BOOT, HOST_CTRL!)
    wire [`TOKEN_WIDTH-1:0] boot_out_tok, sdio_out_tok;
    wire                    boot_out_v, boot_out_rdy, boot_out_sealed, boot_in_rdy;
    wire                    sdio_out_v, sdio_out_rdy, sdio_in_rdy;
    wire                    boot_expect_cap, boot_skip_mint, boot_host_sink_r;

    wire                    boot_out_to_capmint = (`GET_DEST(boot_out_tok) == `PE_ID_CAPMINT);
    wire                    boot_out_to_sdio    = (`GET_DEST(boot_out_tok) == `PE_ID_SD_IO);
    wire                    boot_out_to_sink    = (`GET_DEST(boot_out_tok) == `PE_SINK);
    wire                    boot_is_auto_sink   = boot_out_to_sink && boot_out_tok[`TOKEN_FLAGS_LO + 1];
    wire                    sdio_out_to_boot    = (`GET_DEST(sdio_out_tok) == `PE_ID_BOOT);

    // Fixed-priority zero-storage control-plane arbiter (purely from registered *_out_v -> zero comb loop!)
    wire                    ctrl_gnt_cap  = capmint_out_valid;
    wire                    ctrl_gnt_sdio = !capmint_out_valid && sdio_out_v;
    wire                    ctrl_gnt_boot = !capmint_out_valid && !sdio_out_v && boot_out_v;
    wire                    link_cap_chk_r;
    wire                    ctrl_gnt_host = !link_cap_chk_r && !capmint_out_valid && !sdio_out_v && !boot_out_v && host_in_valid && host_to_ctrl;

    // Zero-4:1-star canonical 256-bit control-plane channels (each consumer gets only its actual 2:1 inputs!)
    wire [127:0]            cap_sd_hdr    = ctrl_gnt_boot ? boot_out_tok[255:128] : host_in_tok_auth[255:128];
    wire [127:0]            boot_in_hdr   = {
        16'd0,                                                                  // [255:240] dest (already decoded)
        host_in_tok_auth[239:232],                                              // [239:232] port (only from host)
        ctrl_gnt_cap ? capmint_out_tok[231:224] : sdio_out_tok[231:224],        // [231:224] type (capmint or sdio)
        host_in_tok_auth[223:216],                                              // [223:216] req_id (only from host)
        sdio_out_tok[215:128]                                                   // [215:128] flags/seq/value (direct from sdio!)
    };
    // When ENABLE_HOST_DDR==0 (top_tang20k_smol), top latches fab_cap_resp_tail into act_cap_rsv on the
    // exact cycle PE_BOOT completes S_WAIT_MINT -> host_in_tok_auth[127:0] IS the minted cap (-128 LUTs + -128 cross-die wires!)
    wire [127:0]            sdio_in_cap   = ((ENABLE_HOST_DDR != 0) && ctrl_gnt_boot && !boot_skip_mint)
                                            ? capmint_out_tok[127:0] : host_in_tok_auth[127:0];
    wire [`TOKEN_WIDTH-1:0] ctrl_out_tok  = ctrl_gnt_cap  ? capmint_out_tok :
                                            ctrl_gnt_sdio ? sdio_out_tok    : boot_out_tok;
    wire                    boot_in_to_sdio = ctrl_gnt_boot && !boot_skip_mint;
    wire                    sdio_cap_seal   = (ENABLE_HOST_DDR == 0) ? host_cap_sealed :
                                              (ctrl_gnt_boot ? (boot_skip_mint ? host_cap_sealed : boot_out_sealed) : host_cap_sealed);

    wire                    ctrl_to_capmint = (ctrl_gnt_boot && boot_out_to_capmint) || (ctrl_gnt_host && host_to_capmint);
    wire                    ctrl_to_boot    = (ctrl_gnt_cap  && boot_expect_cap)     ||
                                              (ctrl_gnt_sdio && sdio_out_to_boot)    ||
                                              (!capmint_out_valid && !sdio_out_v && host_in_valid && host_to_boot);
    wire                    ctrl_to_sdio    = (ctrl_gnt_boot && boot_out_to_sdio)    || (ctrl_gnt_host && host_to_sdio);
    wire                    ctrl_out_v      = (capmint_out_valid && !boot_expect_cap)    ||
                                              (sdio_out_v        && !sdio_out_to_boot)   ||
                                              boot_host_sink_r;

    // 3-FF one-hot registered dir_err arbiter completely cuts u_router/u_swiglu/u_rope cross-chip error paths!
    // Reconstructing constant error header/payload bits preserves exact 256-bit canonical tokens while keeping -320 LUTs constant-folded!
    reg  [2:0]              dir_err_gnt_r; // [0]=emb, [1]=rope, [2]=sw
    (* syn_preserve = 1 *) reg dir_err_any_rtr_r; // isolated 1-FF replica for r_out_readys[10] (-6.5 ns!)
    wire                    dir_err_any_r = |dir_err_gnt_r;
    wire                    dir_err_v     = emb_err_v || rope_err_v || sw_err_v;
    wire [7:0]              dir_err_req   = dir_err_gnt_r[0] ? `GET_REQ_ID(emb_out_tok)  :
                                            dir_err_gnt_r[1] ? `GET_REQ_ID(rope_out_tok) : `GET_REQ_ID(sw_out_tok);
    wire [7:0]              dir_err_flags = dir_err_gnt_r[0] ? `GET_FLAGS(emb_out_tok)   :
                                            dir_err_gnt_r[1] ? `GET_FLAGS(rope_out_tok)  : `GET_FLAGS(sw_out_tok);
    wire [3:0]              dir_err_code  = dir_err_gnt_r[0] ? emb_out_tok [`TOKEN_VALUE_LO + 3 : `TOKEN_VALUE_LO] :
                                            dir_err_gnt_r[1] ? rope_out_tok[`TOKEN_VALUE_LO + 3 : `TOKEN_VALUE_LO] :
                                                               sw_out_tok  [`TOKEN_VALUE_LO + 3 : `TOKEN_VALUE_LO];
    // TTYPE_ERROR must always zero lower [127:0] capability/nonce bits (zero nonce leakage + -256 LUTs!)
    wire [`TOKEN_WIDTH-1:0] dir_err_tok   = {
        `PE_SINK, 8'd0, `TTYPE_ERROR, dir_err_req, dir_err_flags, 16'd0, {60'd0, dir_err_code}, 128'd0
    };
    wire                    dir_err_rdy_ok = (tp_mode == 2'd2) || host_out_ready;
    wire                    dir_err_fire  = dir_err_any_r && dir_err_rdy_ok && !ctrl_out_v;
    wire                    emb_err_rdy   = dir_err_gnt_r[0] && dir_err_rdy_ok && !ctrl_out_v;
    wire                    rope_err_rdy  = dir_err_gnt_r[1] && dir_err_rdy_ok && !ctrl_out_v;
    wire                    sw_err_rdy    = dir_err_gnt_r[2] && dir_err_rdy_ok && !ctrl_out_v;

    assign emb_out_rdy       = emb_killed  ? 1'b1 : fres_in_rdy;
    assign rope_out_rdy      = rope_killed ? 1'b1 : (rope_is_err ? rope_err_rdy : attn_in_rdy);
    assign sw_out_rdy        = sw_killed   ? 1'b1 : (sw_is_err   ? sw_err_rdy   : fqkv_in_rdy);

    // Canonical PE_LINK (0xC200) inter-board Full FLUID Fidelity signals
    wire        tp_en   = (TP_ONLY != 0) ? 1'b1 : (tp_mode != 2'd0);
    wire        tp_rank = tp_mode[1];
    wire        b_link, e_link, link_err_sticky;

    wire        lin0_qexp_valid;
    wire [7:0]  lin0_qexp_tag;
    wire [31:0] lin0_qexp_data_lo;
    wire        lin0_qloc_sx_we, lin0_qloc_xq_we, lin0_qloc_done;
    wire [5:0]  lin0_qloc_grp;
    wire [2:0]  lin0_qloc_widx;
    wire [31:0] lin0_qloc_data;
    wire        lin0_qimp_rdy, lin1_qimp_rdy;
    wire        link_qimp_v, link_qimp_is_sx, tp_qgrp_done;
    wire [5:0]  link_qimp_grp;
    wire [2:0]  link_qimp_widx;
    wire [31:0] link_qimp_wdata;
    wire        link_qimp_rdy  = (TP_ONLY != 0) ? lin0_qimp_rdy : (lin0_qimp_rdy && lin1_qimp_rdy);
    wire        link_qimp_fire = link_qimp_v && link_qimp_rdy;

    wire                    link_tun_tx_v, link_tun_tx_rdy, link_tun_tx_sealed, link_tun_err_rdy;
    wire                    link_tun_commit_ok;
    wire [`TOKEN_WIDTH-1:0] link_tun_tx_tok;
    wire                    link_tun_rx_v, link_tun_rx_rdy, link_tun_rx_is_err;
    wire [7:0]              link_tun_rx_req;
    wire [`TOKEN_WIDTH-1:0] link_tun_rx_tok;
    wire                    link_tx_full;

    wire        link_rx_vec_v, link_rx_vec_rdy;
    wire [8:0]  link_rx_vec_seq;
    wire [63:0] link_rx_vec_val;

    wire        vec_tp_p0_done, vec_tp_p0_sub, vec_tp_has_p0, vec_tp_wdown_done;
    wire        vec_in_rdy;
    wire        link_crc_err_pulse;

    // -------------------------------------------------------------------------
    // Full 256-Bit Transparent FLUID Token Tunnel RX -> u_router Input 0
    // Atomic 2-FF Input-0 lock prevents host_in / link_tun_rx mid-settle race!
    // -------------------------------------------------------------------------
    wire link_tun_rx_dup    = link_tun_rx_v && link_tun_rx_is_err && killed_req_v &&
                              (link_tun_rx_req == killed_req_id);
    wire link_tun_rx_r1_err = (tp_mode == 2'd2) && link_tun_rx_v && link_tun_rx_is_err && !link_tun_rx_dup;
    wire link_tun_rx_use    = link_tun_rx_v && !link_tun_rx_dup && !link_tun_rx_r1_err;

    reg  [1:0] in0_lock_r; // 2'b00=idle, 2'b01=host_in, 2'b10=link_tun_rx, 2'b11=link_cap_chk settle
    assign link_cap_chk_r = (in0_lock_r == 2'b11);
    (* syn_preserve = 1 *) reg in0_valid_r;    // dedicated 1-FF r_in_valids[0] (cuts fanout 260->2, -2.5 ns!)
    (* syn_preserve = 1 *) reg in0_sel_dst_r;  // dedicated 1-FF dest-mux sel (16 loads!)
    (* syn_preserve = 1 *) reg in0_sel_port_r; // dedicated 1-FF port-mux sel (8 loads!)
    reg        in0_sealed_r;   // dedicated 1-FF authenticated provenance bit (host vs link independently validated!)
    reg        suppress_err_echo_r;
    reg        r1_sink_drop_r;
    reg        link_err_flush_v;
    reg  [7:0] link_err_flush_req;
    reg        link_err_tx_pend;
    reg  [7:0] link_err_tx_req;
    reg  [3:0] link_err_tx_code;
    reg  [3:0] rtr_err_code_r, dir_err_code_r;

    // Hardware-pin link ingress caller_pid (never trust peer wire caller_pid[31:16]!)
    wire [`TOKEN_WIDTH-1:0] link_tun_rx_tok_auth = {
        link_tun_rx_tok[255:32],
        host_caller_pid,
        link_tun_rx_tok[15:0]
    };
    wire b_sdio;
    wire host_busy_cap    = (host_in_valid && host_to_ctrl) || b_sdio || ((ENABLE_HOST_DDR != 0) && host_ddr_valid);
    wire link_enter_cap   = link_tun_rx_use && !host_busy_cap;
    wire host_enter_rtr   = (in0_lock_r == 2'b00) && !link_enter_cap &&
                            host_in_valid && !host_to_ctrl;

    assign `R_IN_TOK(0)    = {
        in0_sel_dst_r  ? link_tun_rx_tok_auth[255:240] : host_in_tok_auth[255:240],
        in0_sel_port_r ? link_tun_rx_tok_auth[239:232] : host_in_tok_auth[239:232],
        (in0_lock_r == 2'b10) ? link_tun_rx_tok_auth[231:0] : host_in_tok_auth[231:0]
    };
    assign r_in_valids[0]  = in0_valid_r;
    assign r_in_sealed[0]  = in0_sealed_r;
    assign link_tun_rx_rdy = link_tun_rx_dup || link_tun_rx_r1_err || ((in0_lock_r == 2'b10) && r_in_readys[0]);

    wire host_ctrl_ready   = ctrl_gnt_host && (host_to_capmint ? capmint_in_ready :
                                               host_to_sdio    ? sdio_in_rdy      : boot_in_rdy);
    assign host_in_ready   = host_to_ctrl ? host_ctrl_ready :
                                            ((in0_lock_r == 2'b01) && r_in_readys[0]);

    // On Rank 1 (tp_mode==2), hide inference sink tokens (LM / skip_lm / TTYPE_ERROR) from local UART;
    // both LM winner and local TTYPE_ERROR tunnel back to Rank 0 over PE_LINK!
    wire tp_r1_sink_hide   = (tp_mode == 2'd2) && !ctrl_out_v;
    wire [`TOKEN_WIDTH-1:0] host_out_raw = ctrl_out_v    ? ctrl_out_tok :
                                           dir_err_any_r ? dir_err_tok  : r_out_tok;
    wire host_out_is_err   = (`GET_TYPE(host_out_raw) == `TTYPE_ERROR);
    // Zero lower [127:0] capability/nonce bits on ALL TTYPE_ERROR egresses ONCE at fabric boundary!
    assign host_out_token  = {host_out_raw[255:128], host_out_is_err ? 128'd0 : host_out_raw[127:0]};
    assign host_out_valid   = (ctrl_out_v || dir_err_any_r || r_out_valids[10]) && !tp_r1_sink_hide;
    assign host_cap_resp_v    = capmint_out_valid && (`GET_TYPE(capmint_out_tok) == `TTYPE_CAP_RESP);
    assign host_cap_resp_tail = capmint_out_tok[127:0];
    assign capmint_out_ready  = boot_expect_cap ? boot_in_rdy : host_out_ready;
    assign sdio_out_rdy       = ctrl_gnt_sdio && (sdio_out_to_boot ? boot_in_rdy : host_out_ready);
    assign boot_out_rdy       = ctrl_gnt_boot && (boot_out_to_capmint ? capmint_in_ready :
                                                  boot_out_to_sdio    ? sdio_in_rdy      :
                                                  boot_is_auto_sink   ? 1'b1             : host_out_ready);

    // -------------------------------------------------------------------------
    // Full 256-Bit Transparent FLUID Token Tunnel TX (Directly from u_router!)
    //   - Zero-buffer hold-until-word-3: u_router holds r_out_tok[255:0] static
    //     until link_tun_tx_rdy pulses on word 3 (saves -229 FFs, -1 LW clock!).
    //   - PE_ID_LINK (0xC200) is u_router Output Port 11 (any PE can route to it!)
    //   - Rank 0 INFER (Port 0, sealed) & Rank 1 LM winner (Port 10) share r_out_tok.
    // -------------------------------------------------------------------------
    wire emb_in_rdy;
    wire link_tx_inf_raw = (tp_mode == 2'd1) && r_out_valids[0] && r_out_sealed;
    wire link_tx_gen_raw = r_out_valids[11];
    wire link_tx_lm_raw  = (tp_mode == 2'd2) && r_out_valids[10] &&
                           (`GET_TYPE(r_out_tok) == `TTYPE_UINT64) && !r_out_tok[`TOKEN_FLAGS_LO + `SFLAG_SKIPLM_BIT];
    wire link_tun_rtr_v  = r_out_valids[11] || ((tp_mode == 2'd1) && r_out_valids[0]) ||
                           ((tp_mode == 2'd2) && r_out_valids[10]);

    wire emb_tp_ok          = !link_tx_inf_raw || link_tun_tx_rdy;
    wire emb_in_v           = r_out_valids[0] && emb_tp_ok;
    assign r_out_readys[0]  = emb_in_rdy && emb_tp_ok;
    assign r_out_readys[11] = tp_en && (!r_out_valids[11] || link_tun_tx_rdy);
    assign r_out_readys[10] = (tp_mode == 2'd2)
                              ? (!r_out_valids[10] || r1_sink_drop_r || link_tun_tx_rdy)
                              : (host_out_ready && !ctrl_out_v && !dir_err_any_rtr_r);
    assign r_out_readys[9]  = vec_in_rdy && !(tp_en && link_tx_full);

    assign link_tun_tx_v      = !link_err_tx_pend && (link_tx_inf_raw || link_tx_gen_raw || link_tx_lm_raw);
    assign link_tun_commit_ok = !link_tx_inf_raw || emb_in_rdy;
    assign link_tun_tx_tok    = {
        link_tx_lm_raw ? {`PE_ID_VEC_ADD, 8'd2} : r_out_tok[255:232],
        r_out_tok[231:0]
    };
    assign link_tun_tx_sealed = r_out_sealed;

    // Capability-bound header-compressed bulk TX (WO/WDOWN 0x00..0x8F, SwiGLU 0x90..0xFB)
    wire       link_tx_vec_fire = tp_en && r_out_valids[9] && r_out_readys[9] && (`GET_PORT(r_out_tok) == 8'd1);
    wire [8:0] link_vec_seq_raw = r_out_tok[`TOKEN_SEQ_ID_LO + 8 : `TOKEN_SEQ_ID_LO];
    wire [7:0] link_vec_seq_rel = tp_rank ? (link_vec_seq_raw - 9'd144) : link_vec_seq_raw[7:0];

    wire        link_tx_push = lin0_qexp_valid || link_tx_vec_fire;
    wire [7:0]  link_tx_tag  = lin0_qexp_valid ? lin0_qexp_tag : link_vec_seq_rel;
    wire [63:0] link_tx_data = {
        lin0_qexp_valid ? lin0_qloc_data    : r_out_tok[`TOKEN_VALUE_LO + 32 +: 32],
        lin0_qexp_valid ? lin0_qexp_data_lo : r_out_tok[`TOKEN_VALUE_LO +: 32]
    };

    assign boot_hop_fire      = (boot_out_v && boot_out_rdy) ||
                                (ctrl_gnt_cap && boot_expect_cap && boot_in_rdy) ||
                                (sdio_out_v && sdio_out_rdy) ||
                                (ctrl_gnt_host && (host_to_boot || host_to_sdio) && host_ctrl_ready);

    // Combined poison-free mid-graph error eviction (router errors + direct-channel PE errors + PE_LINK remote errors)
    reg       dir_err_flush_v;
    reg [7:0] dir_err_flush_req;
    wire      local_err_fire  = (rtr_err_flush_v && !suppress_err_echo_r) || dir_err_flush_v;
    wire [7:0] local_err_req  = rtr_err_flush_v ? rtr_err_flush_req : dir_err_flush_req;
    wire [3:0] local_err_code = rtr_err_flush_v ? rtr_err_code_r    : dir_err_code_r;

    wire       kill_fire_w  = rtr_err_flush_v || dir_err_fire || link_tun_rx_r1_err;
    wire [7:0] kill_fire_id = rtr_err_flush_v ? rtr_err_flush_req :
                              dir_err_fire    ? dir_err_req       : link_tun_rx_req;

    always @(posedge clk or negedge inf_rst_n) begin
        if (!inf_rst_n) begin
            dir_err_gnt_r       <= 3'b000;
            dir_err_any_rtr_r   <= 1'b0;
            dir_err_flush_v     <= 1'b0;
            dir_err_flush_req   <= 8'd0;
            dir_err_code_r      <= 4'd0;
            rtr_err_code_r      <= 4'd0;
            link_err_flush_v    <= 1'b0;
            link_err_flush_req  <= 8'd0;
            link_err_tx_pend    <= 1'b0;
            link_err_tx_req     <= 8'd0;
            link_err_tx_code    <= 4'd0;
            suppress_err_echo_r <= 1'b0;
            r1_sink_drop_r      <= 1'b0;
            in0_lock_r          <= 2'b00;
            in0_valid_r         <= 1'b0;
            in0_sel_dst_r       <= 1'b0;
            in0_sel_port_r      <= 1'b0;
            in0_sealed_r        <= 1'b0;
            killed_req_v        <= 1'b0;
            killed_req_id       <= 8'd0;
            rope_killed_r       <= 1'b0;
            emb_killed_r        <= 1'b0;
            sw_killed_r         <= 1'b0;
            fres_p0_killed_r    <= 1'b0;
        end else begin
            // Atomic Input-0 lock (host_in vs link_tun_rx, with 1-cycle registered link cap check via shared u_capmint!)
            if (in0_lock_r == 2'b00) begin
                if (link_enter_cap) begin
                    in0_lock_r <= 2'b11;
                end else if (host_enter_rtr) begin
                    in0_lock_r          <= 2'b01;
                    in0_valid_r         <= 1'b1;
                    in0_sel_dst_r       <= 1'b0;
                    in0_sel_port_r      <= 1'b0;
                    in0_sealed_r        <= host_cap_sealed;
                    suppress_err_echo_r <= 1'b0;
                end
            end else if (in0_lock_r == 2'b11) begin
                in0_lock_r     <= 2'b10;
                in0_valid_r    <= 1'b1;
                in0_sel_dst_r  <= 1'b1;
                in0_sel_port_r <= 1'b1;
                in0_sealed_r   <= link_tun_rx_is_err ? 1'b0 : cap_lookup_hit;
                if (link_tun_rx_is_err)
                    suppress_err_echo_r <= 1'b1;
            end else if (r_in_readys[0]) begin
                in0_lock_r     <= 2'b00;
                in0_valid_r    <= 1'b0;
                in0_sel_dst_r  <= 1'b0;
                in0_sel_port_r <= 1'b0;
                in0_sealed_r   <= 1'b0;
            end

            // Capture router TTYPE_ERROR code as it delivers to PE_SINK
            if (r_out_valids[10] && r_out_readys[10] && (`GET_TYPE(r_out_tok) == `TTYPE_ERROR))
                rtr_err_code_r <= r_out_tok[`TOKEN_VALUE_LO + 3 : `TOKEN_VALUE_LO];
            if (rtr_err_flush_v)
                suppress_err_echo_r <= 1'b0;
            // 1-FF registered Rank-1 sink drop (severs r_out_tok -> r_out_readys[10] -> u_router!)
            if ((tp_mode != 2'd2) || (r_out_valids[10] && r_out_readys[10]))
                r1_sink_drop_r <= 1'b0;
            else if (r_out_valids[10] && !link_tx_lm_raw)
                r1_sink_drop_r <= 1'b1;

            // Rank 1 remote TTYPE_ERROR direct flush (no UART reply needed on Rank 1!)
            link_err_flush_v <= link_tun_rx_r1_err;
            if (link_tun_rx_r1_err)
                link_err_flush_req <= link_tun_rx_req;

            // Queue bidirectional 256-bit TTYPE_ERROR tunnel on any local error in TP mode
            if (tp_en && local_err_fire) begin
                link_err_tx_pend <= 1'b1;
                link_err_tx_req  <= local_err_req;
                link_err_tx_code <= local_err_code;
            end else if (link_err_tx_pend && link_tun_err_rdy) begin
                link_err_tx_pend <= 1'b0;
            end

            if (!dir_err_any_r && dir_err_v && dir_err_rdy_ok && !ctrl_out_v && !r_out_valids[10]) begin
                dir_err_any_rtr_r <= 1'b1;
                if (emb_err_v)       dir_err_gnt_r <= 3'b001;
                else if (rope_err_v) dir_err_gnt_r <= 3'b010;
                else                 dir_err_gnt_r <= 3'b100;
            end else if (dir_err_fire) begin
                dir_err_gnt_r     <= 3'b000;
                dir_err_any_rtr_r <= 1'b0;
            end
            dir_err_flush_v <= dir_err_fire;
            if (dir_err_fire) begin
                dir_err_flush_req <= `GET_REQ_ID(dir_err_tok);
                dir_err_code_r    <= dir_err_code;
            end

            if (kill_fire_w) begin
                killed_req_v     <= 1'b1;
                killed_req_id    <= kill_fire_id;
            end else if ((host_in_valid && !host_to_ctrl && host_in_ready) ||
                         ((in0_lock_r == 2'b10) && r_in_readys[0] && !link_tun_rx_is_err)) begin
                killed_req_v     <= 1'b0;
            end

            // Direct-channel straggler filter driven purely from registered rtr_err_flush_v / killed_req_v
            // (severs u_boot/expect_cap_resp -> dir_err_fire -> sw_killed_r/rope_killed_r -5.5 ns Setup path!)
            if (rtr_err_flush_v) begin
                rope_killed_r    <= (`GET_REQ_ID(rope_out_tok) == rtr_err_flush_req);
                emb_killed_r     <= (`GET_REQ_ID(emb_out_tok)  == rtr_err_flush_req);
                sw_killed_r      <= (`GET_REQ_ID(sw_out_tok)   == rtr_err_flush_req);
                fres_p0_killed_r <= (`GET_REQ_ID(fres_p0_tok)  == rtr_err_flush_req);
            end else if (!killed_req_v ||
                         (host_in_valid && !host_to_ctrl && host_in_ready) ||
                         ((in0_lock_r == 2'b10) && r_in_readys[0] && !link_tun_rx_is_err)) begin
                rope_killed_r    <= 1'b0;
                emb_killed_r     <= 1'b0;
                sw_killed_r      <= 1'b0;
                fres_p0_killed_r <= 1'b0;
            end else begin
                rope_killed_r    <= (`GET_REQ_ID(rope_out_tok) == killed_req_id);
                emb_killed_r     <= (`GET_REQ_ID(emb_out_tok)  == killed_req_id);
                sw_killed_r      <= (`GET_REQ_ID(sw_out_tok)   == killed_req_id);
                fres_p0_killed_r <= (`GET_REQ_ID(fres_p0_tok)  == killed_req_id);
            end
        end
    end
    assign err_flush_valid  = rtr_err_flush_v || dir_err_flush_v || link_err_flush_v;
    assign err_flush_req_id = rtr_err_flush_v ? rtr_err_flush_req :
                              dir_err_flush_v ? dir_err_flush_req : link_err_flush_req;

    // Host DDR3 upload capability check shares u_sd_io's fluid_cap_check while PE_SD_IO is idle (-161 Logic!)
    wire [23:0] host_chk_base_sat = (|host_ddr_chk_base[31:24]) ? 24'hFFFFFF : host_ddr_chk_base[23:0];
    wire [23:0] host_chk_len_sat  = (|host_ddr_chk_len[31:24])  ? 24'hFFFFFF : host_ddr_chk_len[23:0];
    reg host_ddr_cap_ok_reg;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) host_ddr_cap_ok_reg <= 1'b0;
        else        host_ddr_cap_ok_reg <= host_ddr_cap_ok;
    end

    // =========================================================================
    // 2. Round-Robin Arbitrated 4-Port Multiply Service & 3-Port QDiv Service
    //    (u_lin0 & u_lin1 reuse their own local MULT36X36 for 1-elem/cyc quant!)
    // =========================================================================
    wire [3:0]         mul_req_valid, mul_req_ready, mul_resp_valid;
    wire signed [47:0] mul_a [0:3];
    wire signed [36:0] mul_b [0:3];
    wire signed [63:0] mul_resp_res;

    tensor_mul_service #(.N_PORTS(4)) u_mul_service (
        .clk        (clk),
        .rst        (inf_rst),
        .req_valid  (mul_req_valid),
        .req_ready  (mul_req_ready),
        .req_a_flat ({mul_a[3], mul_a[2], mul_a[1], mul_a[0]}),
        .req_b_flat ({mul_b[3], mul_b[2], mul_b[1], mul_b[0]}),
        .resp_valid (mul_resp_valid),
        .resp_res   (mul_resp_res)
    );

    wire [3:0]  qdiv_req_valid, qdiv_resp_valid;
    wire        attn_qdiv_inv20;
    wire [31:0] qdiv_amax [0:3];
    wire [35:0] qdiv_inv_step;
    wire [31:0] qdiv_sx;

    tensor_qdiv_service #(.N_PORTS(4)) u_qdiv_service (
        .clk          (clk),
        .rst_n        (inf_rst_n),
        .req_valid    (qdiv_req_valid),
        .req_inv20    ({1'b0, attn_qdiv_inv20, 2'b00}),
        .req_inv30    (4'b1000),
        .req_amax_flat({qdiv_amax[3], qdiv_amax[2], qdiv_amax[1], qdiv_amax[0]}),
        .resp_valid   (qdiv_resp_valid),
        .resp_inv_step(qdiv_inv_step),
        .resp_sx      (qdiv_sx)
    );

    // =========================================================================
    // 3. 6-Port Capability-Enforced UG290 DDR3 Service (ddr3_bridge)
    // =========================================================================
    wire [5:0]   ddr_rd_start, ddr_rd_grant, ddr_rd_valid, ddr_rd_ready;
    wire [22:0]  ddr_addr   [0:5];
    wire [11:0]  ddr_cnt    [0:5];
    wire [22:0]  ddr_cbase  [0:5];
    wire [23:0]  ddr_cbound [0:5];
    wire [127:0] ddr_rd_data;
    wire         lin0_b0_stall;
    wire         lin1_will_pop;

    wire         attn_wr_v, attn_wr_rdy;
    wire [22:0]  attn_wr_beat, attn_wr_cbase;
    wire [23:0]  attn_wr_cbound;
    wire [127:0] attn_wr_data;

    wire         ddr_pe_beat;
    wire         ddr_cap_err;

    // Shared single-beat host/SD write port on u_ddr_bridge (ZERO extra DDR3 ports!)
    wire         sd_ddr_wr_valid, sd_ddr_wr_ready, sd_ddr_wr_cap_ok;
    wire [22:0]  sd_ddr_wr_beat;
    wire [127:0] sd_ddr_wr_data;
    wire         br_host_ready;

    wire         br_host_valid  = (ENABLE_HOST_DDR == 0) ? sd_ddr_wr_valid  : (sd_ddr_wr_valid ? 1'b1             : host_ddr_valid);
    wire         br_host_is_wr  = (ENABLE_HOST_DDR == 0) ? 1'b1             : (sd_ddr_wr_valid ? 1'b1             : host_ddr_is_wr);
    wire [22:0]  br_host_beat   = (ENABLE_HOST_DDR == 0) ? sd_ddr_wr_beat   : (sd_ddr_wr_valid ? sd_ddr_wr_beat   : host_ddr_beat);
    wire [127:0] br_host_wdata  = (ENABLE_HOST_DDR == 0) ? sd_ddr_wr_data   : (sd_ddr_wr_valid ? sd_ddr_wr_data   : host_ddr_wdata);
    wire         br_host_cap_ok = (ENABLE_HOST_DDR == 0) ? sd_ddr_wr_cap_ok : (sd_ddr_wr_valid ? sd_ddr_wr_cap_ok : host_ddr_cap_ok_reg);
    assign       sd_ddr_wr_ready = br_host_ready;
    assign       host_ddr_ready  = br_host_ready && !sd_ddr_wr_valid;

    ddr3_bridge #(.N_RD_PORTS(6)) u_ddr_bridge (
        .clk               (clk),
        .rst               (rst),
        .calib_done        (calib_done),
        .host_req_valid    (br_host_valid),
        .host_req_is_wr    (br_host_is_wr),
        .host_req_beat     (br_host_beat),
        .host_wr_data      (br_host_wdata),
        .host_cap_ok       (br_host_cap_ok),
        .host_req_ready    (br_host_ready),
        .host_rd_valid     (host_ddr_rvalid),
        .host_rd_data      (host_ddr_rdata),
        .pe_rd_start       (ddr_rd_start),
        .pe_rd_grant       (ddr_rd_grant),
        .pe_rd_addr_flat   ({ddr_addr[5],   ddr_addr[4],   ddr_addr[3],   ddr_addr[2],   ddr_addr[1],   ddr_addr[0]}),
        .pe_rd_cnt_flat    ({ddr_cnt[5],    ddr_cnt[4],    ddr_cnt[3],    ddr_cnt[2],    ddr_cnt[1],    ddr_cnt[0]}),
        .pe_rd_cbase_flat  ({ddr_cbase[5],  ddr_cbase[4],  ddr_cbase[3],  ddr_cbase[2],  ddr_cbase[1],  ddr_cbase[0]}),
        .pe_rd_cbound_flat ({ddr_cbound[5], ddr_cbound[4], ddr_cbound[3], ddr_cbound[2], ddr_cbound[1], ddr_cbound[0]}),
        .pe_rd_valid       (ddr_rd_valid),
        .pe_rd_data        (ddr_rd_data),
        .pe_rd_ready       (ddr_rd_ready),
        .pe_rd_b0_stall    (lin0_b0_stall),
        .pe_rd_b1_will_pop (lin1_will_pop),
        .pe_wr_valid       (attn_wr_v),
        .pe_wr_beat        (attn_wr_beat),
        .pe_wr_data        (attn_wr_data),
        .pe_wr_cbase       (attn_wr_cbase),
        .pe_wr_cbound      (attn_wr_cbound),
        .pe_wr_ready       (attn_wr_rdy),
        .cmd_ready         (cmd_ready),
        .cmd               (cmd),
        .cmd_en            (cmd_en),
        .addr              (addr),
        .wr_data_rdy       (wr_data_rdy),
        .wr_data           (wr_data),
        .wr_data_en        (wr_data_en),
        .wr_data_end       (wr_data_end),
        .wr_data_mask      (wr_data_mask),
        .rd_data           (rd_data),
        .rd_data_valid     (rd_data_valid),
        .soft_drain        (ddr_soft_drain),
        .soft_clear        (ddr_soft_clear),
        .dbg_cmd_idle      (ddr_cmd_idle),
        .dbg_pe_beat       (ddr_pe_beat),
        .ddr_cap_err       (ddr_cap_err)
    );

    // =========================================================================
    // 4. Instantiate ALL 13 Canonical 256-Bit Autonomous FLUID PEs!
    // =========================================================================
    wire b_mint, b_emb, b_fres, b_norm, b_fqkv, b_lin0, b_lin1, b_rope, b_attn, b_sw, b_add;
    wire m_lin0, m_lin1, lin0_sub, s_lin0, s_lin1, lm_lin0, lm_lin1;
    wire e_mint, e_sdio, e_emb, e_fres, e_norm, e_fqkv, e_lin0, e_lin1, e_rope, e_attn, e_sw, e_add;

    wire [`TOKEN_WIDTH-1:0] host_lookup_tok = (ENABLE_HOST_DDR == 0 || !host_ddr_valid) ? host_in_tok_auth : host_ddr_cap_auth;
    wire [`TOKEN_WIDTH-1:0] cap_lookup_tok  = link_cap_chk_r ? link_tun_rx_tok_auth : host_lookup_tok;
    wire                    cap_lookup_hit;
    assign host_cap_sealed = !link_cap_chk_r && cap_lookup_hit;
    assign host_ddr_sealed = !link_cap_chk_r && cap_lookup_hit;

    // 0a. pe_capmint (0xB000, canonical 256-bit Hardware Root-of-Trust — on shared ctrl_bus_tok!)
    wire [15:0] capmint_in_pid = ctrl_gnt_boot ? 16'd1 : host_caller_pid;

    // Isolate u_capmint value[63:32] from u_boot's S_SEND_DMA 58-bit o_val (fixes STA Path #1 by ~4 ns, -25 LUTs!)
    wire [127:0] capmint_in_hdr = {
        cap_sd_hdr[127:64],
        (ctrl_gnt_boot ? 32'd0 : host_in_tok_auth[191:160]),
        cap_sd_hdr[31:0]
    };

    pe_capmint #(
        .PE_ID     (`PE_ID_CAPMINT),
        .OUT_DEST  (`PE_SINK),
        .OUT_PORT  (8'd0),
        .CAP_SLOTS (2),
        .PID1_BASE (PID1_BASE),
        .PID1_BOUND(PID1_BOUND),
        .PID2_BASE (PID2_BASE),
        .PID2_BOUND(PID2_BOUND)
    ) u_capmint (
        .clk               (clk),
        .rst_n             (rst_n),
        .in_token          ({capmint_in_hdr, 128'd0}),
        .in_valid          (ctrl_to_capmint),
        .in_ready          (capmint_in_ready),
        .out_token         (capmint_out_tok),
        .out_valid         (capmint_out_valid),
        .out_ready         (capmint_out_ready),
        .out_cap_sealed    (capmint_out_sealed),
        .ingress_caller_pid(capmint_in_pid),
        .lookup_tok        (cap_lookup_tok),
        .lookup_is_link    (link_cap_chk_r),
        .link_caller_pid   (host_caller_pid),
        .lookup_sealed     (cap_lookup_hit),
        .dbg_busy          (b_mint),
        .dbg_cap_err       (e_mint)
    );

    // 0b. pe_boot (0xA000, Canonical 256-Bit Autonomous Self-Boot PE)
    pe_boot #(
        .PE_ID    (`PE_ID_BOOT),
        .AUTO_BOOT(AUTO_BOOT)
    ) u_boot (
        .clk            (clk),
        .rst_n          (rst_n),
        .calib_done     (calib_done),
        .in_token       ({boot_in_hdr, 128'd0}),
        .in_valid       (ctrl_to_boot),
        .in_ready       (boot_in_rdy),
        .in_cap_sealed  (ctrl_gnt_cap ? capmint_out_sealed : host_cap_sealed),
        .out_token      (boot_out_tok),
        .out_valid      (boot_out_v),
        .out_ready      (boot_out_rdy),
        .out_cap_sealed (boot_out_sealed),
        .boot_active    (boot_active),
        .expect_cap_resp(boot_expect_cap),
        .skip_mint_out  (boot_skip_mint),
        .out_host_sink_r(boot_host_sink_r),
        .boot_done      (boot_done),
        .graph_valid    (boot_graph_valid),
        .boot_status    (boot_status),
        .boot_n_edges   (boot_n_edges),
        .boot_lfsr8     (boot_lfsr8),
        .boot_beats     (boot_beats)
    );

    // 0c. pe_sd_io (0xC100, Canonical 256-Bit Capability-Enforced MicroSD Storage I/O PE)
    pe_sd_io #(
        .PE_ID        (`PE_ID_SD_IO),
        .ENFORCE_CAP  (ENFORCE_CAP),
        .EXT_CAP      (ENABLE_HOST_DDR),
        .INIT_HALF_DIV(SD_INIT_DIV),
        .FAST_HALF_DIV(SD_FAST_DIV)
    ) u_sd_io (
        .clk           (clk),
        .rst_n         (rst_n),
        .in_token      ({cap_sd_hdr, sdio_in_cap}),
        .in_valid      (ctrl_to_sdio),
        .in_ready      (sdio_in_rdy),
        .in_cap_sealed (sdio_cap_seal),
        .out_token     (sdio_out_tok),
        .out_valid     (sdio_out_v),
        .out_ready     (sdio_out_rdy),
        .ext_cap_tail  (host_ddr_cap_auth[127:0]),
        .ext_cap_sealed(host_ddr_sealed),
        .ext_chk_base  (host_chk_base_sat),
        .ext_chk_len   (host_chk_len_sat),
        .ext_cap_ok    (host_ddr_cap_ok),
        .ext_cap_err   (host_ddr_cap_err),
        .ddr_wr_valid  (sd_ddr_wr_valid),
        .ddr_wr_beat   (sd_ddr_wr_beat),
        .ddr_wr_data   (sd_ddr_wr_data),
        .ddr_wr_cap_ok (sd_ddr_wr_cap_ok),
        .ddr_wr_ready  (sd_ddr_wr_ready),
        .sd_clk        (sd_clk),
        .sd_mosi       (sd_mosi),
        .sd_miso       (sd_miso),
        .sd_cs_n       (sd_cs_n),
        .dbg_busy      (b_sdio),
        .dbg_cap_err   (e_sdio),
        .dbg_card_sdhc (boot_card_sdhc)
    );

    // 0d. pe_link (0xC200, Hardened Full-FLUID PMOD0+PMOD1 7-bit + 14-sym CRC-16 + Go-Back-N Link PE)
    pe_link #(
        .PE_ID      (`PE_ID_LINK),
        .TOG_PERIOD (12),
        .HALF_TICK  (5),
        .ENFORCE_CAP(ENFORCE_CAP)
    ) u_link (
        .clk              (clk),
        .rst_n            (rst_n),
        .tp_mode          (tp_mode),
        .tp_rst           (tp_rst),
        .link_tog_p       (link_tog_p),
        .err_flush_valid  (err_flush_valid),
        .killed_req_v     (killed_req_v),
        .link_tx_out      (link_tx_out),
        .link_rx_in       (link_rx_in),
        .tun_tx_valid     (link_tun_tx_v),
        .tun_tx_rtr_v     (link_tun_rtr_v),
        .tun_tx_commit_ok (link_tun_commit_ok),
        .tun_tx_ready     (link_tun_tx_rdy),
        .tun_tx_token     (link_tun_tx_tok),
        .tun_tx_cap_sealed(link_tun_tx_sealed),
        .tun_err_valid    (link_err_tx_pend),
        .tun_err_ready    (link_tun_err_rdy),
        .tun_err_req      (link_err_tx_req),
        .tun_err_code     (link_err_tx_code),
        .tun_rx_valid     (link_tun_rx_v),
        .tun_rx_ready     (link_tun_rx_rdy),
        .tun_rx_token     (link_tun_rx_tok),
        .tun_rx_is_err    (link_tun_rx_is_err),
        .tun_rx_req_id    (link_tun_rx_req),
        .tx_push          (link_tx_push),
        .tx_tag           (link_tx_tag),
        .tx_data          (link_tx_data),
        .tx_full          (link_tx_full),
        .qimp_valid       (link_qimp_v),
        .qimp_ready       (link_qimp_rdy),
        .qimp_is_sx       (link_qimp_is_sx),
        .qimp_grp         (link_qimp_grp),
        .qimp_widx        (link_qimp_widx),
        .qimp_wdata       (link_qimp_wdata),
        .tp_qgrp_done     (tp_qgrp_done),
        .tp_qgrp_clr      (vec_tp_wdown_done),
        .vec_p0_sub       (vec_tp_p0_sub),
        .rx_vec_valid     (link_rx_vec_v),
        .rx_vec_ready     (link_rx_vec_rdy),
        .rx_vec_seq       (link_rx_vec_seq),
        .rx_vec_val       (link_rx_vec_val),
        .vec_p0_done      (vec_tp_p0_done),
        .dbg_busy         (b_link),
        .dbg_cap_err      (e_link),
        .dbg_link_err     (link_err_sticky),
        .link_crc_err_pulse(link_crc_err_pulse),
        .link_tx_frame_fire(dbg_link_tx_f),
        .link_rx_frame_fire(dbg_link_rx_f),
        .link_hop_fire    (link_hop_fire)
    );

    // 1. pe_embed (0xD000, out0 -> direct channel to u_fork_res, DDR3 port 0)
    pe_embed #(
        .PE_ID      (`PE_ID_EMBED),
        .OUT_DEST   (`PE_ID_FORK_RES),
        .OUT_PORT   (8'd0),
        .ENFORCE_CAP(ENFORCE_CAP)
    ) u_embed (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (r_out_tok),
        .in_valid        (emb_in_v),
        .in_ready        (emb_in_rdy),
        .in_cap_sealed   (r_out_sealed),
        .out_token       (emb_out_tok),
        .out_valid       (emb_out_v),
        .out_ready       (fres_in_rdy),
        .err_ready       (emb_err_rdy),
        .out_cap_sealed  (emb_out_sealed),
        .out_dir_lo_r    (emb_dir_lo),
        .out_dir_hi_r    (emb_dir_hi),
        .ddr_rd_start    (ddr_rd_start[0]),
        .ddr_rd_grant    (ddr_rd_grant[0]),
        .ddr_rd_beat_addr(ddr_addr[0]),
        .ddr_rd_beat_cnt (ddr_cnt[0]),
        .ddr_rd_cap_base (ddr_cbase[0]),
        .ddr_rd_cap_bound(ddr_cbound[0]),
        .ddr_rd_valid    (ddr_rd_valid[0]),
        .ddr_rd_data     (ddr_rd_data),
        .ddr_rd_ready    (ddr_rd_ready[0]),
        .dbg_busy        (b_emb),
        .dbg_cap_err     (e_emb)
    );

    // 2. pe_fork_res (0x6000, unmodified fpga/rtl/fluid/pe_fork.v! out0 -> u_router(RMSNORM), out1 -> direct Port 0 to u_vec_add!)
    pe_fork_cap #(
        .PE_ID      (`PE_ID_FORK_RES),
        .NUM_OUTPUTS(2),
        .OUT0_DEST  (`PE_ID_RMSNORM),
        .OUT0_PORT  (8'd0),
        .OUT1_DEST  (`PE_ID_VEC_ADD),
        .OUT1_PORT  (8'd0),
        .ENFORCE_CAP(ENFORCE_CAP),
        .MERGE_OUT  (0)
    ) u_fork_res (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (fres_in_tok),
        .in_valid        (fres_in_v),
        .in_ready        (fres_in_rdy),
        .in_cap_sealed   (fres_in_sealed),
        .out_token_0     (`R_IN_TOK(1)),
        .out_valid_0     (r_in_valids[1]),
        .out_ready_0     (r_in_readys[1]),
        .out_cap_sealed_0(r_in_sealed[1]),
        .out_token_1     (fres_p0_tok),
        .out_valid_1     (fres_p0_v),
        .out_ready_1     (fres_p0_rdy),
        .out_cap_sealed_1(fres_p0_sealed),
        .out_token_2     (),
        .out_valid_2     (),
        .out_ready_2     (1'b1),
        .out_cap_sealed_2(),
        .out_token_3     (),
        .out_valid_3     (),
        .out_ready_3     (1'b1),
        .out_cap_sealed_3(),
        .dbg_busy        (b_fres),
        .dbg_cap_err     (e_fres)
    );

    // 3. pe_rmsnorm (0xD100, out2 -> in2, DDR3 port 1, Mul port 0)
    pe_rmsnorm #(
        .PE_ID      (`PE_ID_RMSNORM),
        .DEST_ATTN  (`PE_ID_FORK_QKV),
        .DEST_FFN   (`PE_ID_FORK_QKV),
        .DEST_FINAL (`PE_ID_FORK_QKV),
        .PORT_FINAL (`LIN0_PORT_LM),
        .NUM_LAYERS (NUM_LAYERS),
        .ENFORCE_CAP(ENFORCE_CAP)
    ) u_rmsnorm (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (r_out_tok),
        .in_valid        (r_out_valids[2]),
        .in_ready        (r_out_readys[2]),
        .in_cap_sealed   (r_out_sealed),
        .out_token       (`R_IN_TOK(2)),
        .out_valid       (r_in_valids[2]),
        .out_ready       (r_in_readys[2]),
        .out_cap_sealed  (r_in_sealed[2]),
        .err_flush_valid (err_flush_valid),
        .err_flush_req_id(err_flush_req_id),
        .ddr_rd_start    (ddr_rd_start[1]),
        .ddr_rd_grant    (ddr_rd_grant[1]),
        .ddr_rd_beat_addr(ddr_addr[1]),
        .ddr_rd_beat_cnt (ddr_cnt[1]),
        .ddr_rd_cap_base (ddr_cbase[1]),
        .ddr_rd_cap_bound(ddr_cbound[1]),
        .ddr_rd_valid    (ddr_rd_valid[1]),
        .ddr_rd_data     (ddr_rd_data),
        .ddr_rd_ready    (ddr_rd_ready[1]),
        .mul_req_valid   (mul_req_valid[0]),
        .mul_req_ready   (mul_req_ready[0]),
        .mul_req_a       (mul_a[0]),
        .mul_req_b       (mul_b[0]),
        .mul_resp_valid  (mul_resp_valid[0]),
        .mul_resp_res    (mul_resp_res),
        .qdiv_req_valid  (qdiv_req_valid[3]),
        .qdiv_req_amax   (qdiv_amax[3]),
        .qdiv_resp_valid (qdiv_resp_valid[3]),
        .qdiv_resp_inv_step(qdiv_inv_step),
        .dbg_busy        (b_norm),
        .dbg_cap_err     (e_norm)
    );

    // 4. pe_fork_qkv (0x6001, unmodified pe_fork! 2-way parallel Q||KV, WO, GATE||UP & WDOWN fan-out: direct+out3 -> in3)
    pe_fork_cap #(
        .PE_ID      (`PE_ID_FORK_QKV),
        .NUM_OUTPUTS(2),
        .OUT0_DEST  (`PE_ID_MATMUL_Q),
        .OUT0_PORT  (`LIN0_PORT_WQ),
        .OUT1_DEST  (`PE_ID_MATMUL_K),
        .OUT1_PORT  (`LIN1_PORT_WK),
        .ENFORCE_CAP(ENFORCE_CAP),
        .MERGE_OUT  (1),
        .PASS_PORT  (1)
    ) u_fork_qkv (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (fqkv_in_tok),
        .in_valid        (fqkv_in_v),
        .in_ready        (fqkv_in_rdy),
        .in_cap_sealed   (fqkv_in_sealed),
        .out_token_0     (`R_IN_TOK(3)),
        .out_valid_0     (r_in_valids[3]),
        .out_ready_0     (r_in_readys[3]),
        .out_cap_sealed_0(r_in_sealed[3]),
        .out_token_1     (),
        .out_valid_1     (),
        .out_ready_1     (1'b1),
        .out_cap_sealed_1(),
        .out_token_2     (),
        .out_valid_2     (),
        .out_ready_2     (1'b1),
        .out_cap_sealed_2(),
        .out_token_3     (),
        .out_valid_3     (),
        .out_ready_3     (1'b1),
        .out_cap_sealed_3(),
        .dbg_busy        (b_fqkv),
        .dbg_cap_err     (e_fqkv)
    );

    // 5a. pe_smol_linear_0 (0xD200, 16 MAC/cyc; 2:1 balanced with u_lin1 8-MAC = 24 MAC/board = 101% DDR3 roof!)
    pe_linear_nf4 #(
        .PE_ID         (`PE_ID_MATMUL_Q),
        .MAC_LANES     (16),
        .ROLE          (0),
        .NUM_LAYERS    (NUM_LAYERS),
        .VOCAB_SIZE    (VOCAB_SIZE),
        .ENFORCE_CAP   (ENFORCE_CAP),
        .TP_ONLY       (TP_ONLY),
        .TP_BAL_21     (1),
        .NO_LOCAL_QUANT(0)
    ) u_lin0 (
        .clk               (clk),
        .rst_n             (inf_rst_n),
        .in_token          (r_out_tok),
        .in_valid          (r_out_valids[4]),
        .in_ready          (r_out_readys[4]),
        .in_cap_sealed     (r_out_sealed),
        .out_token         (`R_IN_TOK(4)),
        .out_valid         (r_in_valids[4]),
        .out_ready         (r_in_readys[4]),
        .out_cap_sealed    (r_in_sealed[4]),
        .err_flush_valid   (err_flush_valid),
        .err_flush_req_id  (err_flush_req_id),
        .tp_mode           (tp_mode),
        .qloc_sx_we        (lin0_qloc_sx_we),
        .qloc_xq_we        (lin0_qloc_xq_we),
        .qloc_grp          (lin0_qloc_grp),
        .qloc_widx         (lin0_qloc_widx),
        .qloc_data         (lin0_qloc_data),
        .qloc_done         (lin0_qloc_done),
        .qloc_in_sx_we     (1'b0),
        .qloc_in_xq_we     (1'b0),
        .qloc_in_grp       (6'd0),
        .qloc_in_widx      (3'd0),
        .qloc_in_data      (32'd0),
        .qloc_in_done      (1'b0),
        .qexp_valid        (lin0_qexp_valid),
        .qexp_tag          (lin0_qexp_tag),
        .qexp_data_lo      (lin0_qexp_data_lo),
        .qimp_fire         (link_qimp_fire),
        .qimp_is_sx        (link_qimp_is_sx),
        .qimp_grp          (link_qimp_grp),
        .qimp_widx         (link_qimp_widx),
        .qimp_wdata        (link_qimp_wdata),
        .qimp_ready        (lin0_qimp_rdy),
        .tp_qgrp_done      (tp_qgrp_done),
        .ddr_rd_start      (ddr_rd_start[2]),
        .ddr_rd_grant      (ddr_rd_grant[2]),
        .ddr_rd_beat_addr  (ddr_addr[2]),
        .ddr_rd_beat_cnt   (ddr_cnt[2]),
        .ddr_rd_cap_base   (ddr_cbase[2]),
        .ddr_rd_cap_bound  (ddr_cbound[2]),
        .ddr_rd_valid      (ddr_rd_valid[2]),
        .ddr_rd_data       (ddr_rd_data),
        .ddr_rd_ready      (ddr_rd_ready[2]),
        .ddr_rd_will_pop   (),
        .ddr_rd_b0_stall   (lin0_b0_stall),
        .qdiv_req_valid    (qdiv_req_valid[0]),
        .qdiv_req_amax     (qdiv_amax[0]),
        .qdiv_resp_valid   (qdiv_resp_valid[0]),
        .qdiv_resp_inv_step(qdiv_inv_step),
        .qdiv_resp_sx      (qdiv_sx),
        .dbg_busy          (b_lin0),
        .dbg_mac_active    (m_lin0),
        .dbg_sub_phase     (lin0_sub),
        .dbg_ddr_stall     (s_lin0),
        .dbg_lm_active     (lm_lin0),
        .dbg_cap_err       (e_lin0)
    );

    // 5b. pe_smol_linear_1 (0xD201, 8 MAC/cyc; 2:1 balanced with u_lin0 = 24 MAC/board = 48 Cluster MACs!)
    pe_linear_nf4 #(
        .PE_ID         (`PE_ID_MATMUL_K),
        .MAC_LANES     (8),
        .ROLE          (1),
        .NUM_LAYERS    (NUM_LAYERS),
        .VOCAB_SIZE    (VOCAB_SIZE),
        .ENFORCE_CAP   (ENFORCE_CAP),
        .TP_ONLY       (TP_ONLY),
        .TP_BAL_21     (1),
        .NO_LOCAL_QUANT(TP_ONLY)
    ) u_lin1 (
        .clk               (clk),
        .rst_n             (inf_rst_n),
        .in_token          (r_out_tok),
        .in_valid          (r_out_valids[5]),
        .in_ready          (r_out_readys[5]),
        .in_cap_sealed     (r_out_sealed),
        .out_token         (`R_IN_TOK(5)),
        .out_valid         (r_in_valids[5]),
        .out_ready         (r_in_readys[5]),
        .out_cap_sealed    (r_in_sealed[5]),
        .err_flush_valid   (err_flush_valid),
        .err_flush_req_id  (err_flush_req_id),
        .tp_mode           (tp_mode),
        .qloc_sx_we        (),
        .qloc_xq_we        (),
        .qloc_grp          (),
        .qloc_widx         (),
        .qloc_data         (),
        .qloc_done         (),
        .qloc_in_sx_we     (lin0_qloc_sx_we),
        .qloc_in_xq_we     (lin0_qloc_xq_we),
        .qloc_in_grp       (lin0_qloc_grp),
        .qloc_in_widx      (lin0_qloc_widx),
        .qloc_in_data      (lin0_qloc_data),
        .qloc_in_done      (lin0_qloc_done),
        .qexp_valid        (),
        .qexp_tag          (),
        .qexp_data_lo      (),
        .qimp_fire         ((TP_ONLY != 0) ? 1'b0  : link_qimp_fire),
        .qimp_is_sx        ((TP_ONLY != 0) ? 1'b0  : link_qimp_is_sx),
        .qimp_grp          ((TP_ONLY != 0) ? 6'd0  : link_qimp_grp),
        .qimp_widx         ((TP_ONLY != 0) ? 3'd0  : link_qimp_widx),
        .qimp_wdata        ((TP_ONLY != 0) ? 32'd0 : link_qimp_wdata),
        .qimp_ready        (lin1_qimp_rdy),
        .tp_qgrp_done      (tp_qgrp_done),
        .ddr_rd_start      (ddr_rd_start[3]),
        .ddr_rd_grant      (ddr_rd_grant[3]),
        .ddr_rd_beat_addr  (ddr_addr[3]),
        .ddr_rd_beat_cnt   (ddr_cnt[3]),
        .ddr_rd_cap_base   (ddr_cbase[3]),
        .ddr_rd_cap_bound  (ddr_cbound[3]),
        .ddr_rd_valid      (ddr_rd_valid[3]),
        .ddr_rd_data       (ddr_rd_data),
        .ddr_rd_ready      (ddr_rd_ready[3]),
        .ddr_rd_will_pop   (lin1_will_pop),
        .ddr_rd_b0_stall   (),
        .qdiv_req_valid    (qdiv_req_valid[1]),
        .qdiv_req_amax     (qdiv_amax[1]),
        .qdiv_resp_valid   (qdiv_resp_valid[1]),
        .qdiv_resp_inv_step(qdiv_inv_step),
        .qdiv_resp_sx      (qdiv_sx),
        .dbg_busy          (b_lin1),
        .dbg_mac_active    (m_lin1),
        .dbg_sub_phase     (),
        .dbg_ddr_stall     (s_lin1),
        .dbg_lm_active     (lm_lin1),
        .dbg_cap_err       (e_lin1)
    );

    // 6. pe_rope (0xD600, out6 -> direct channel to u_attn, DDR3 port 4, Mul port 3)
    pe_rope #(
        .PE_ID      (`PE_ID_ROPE),
        .OUT_DEST   (`PE_ID_ATTN_KV),
        .NUM_LAYERS (NUM_LAYERS),
        .ENFORCE_CAP(ENFORCE_CAP)
    ) u_rope (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (r_out_tok),
        .in_valid        (r_out_valids[6]),
        .in_ready        (r_out_readys[6]),
        .in_cap_sealed   (r_out_sealed),
        .out_token       (rope_out_tok),
        .out_valid       (rope_out_v),
        .out_ready       (rope_out_rdy),
        .out_cap_sealed  (rope_out_sealed),
        .err_flush_valid (err_flush_valid),
        .err_flush_req_id(err_flush_req_id),
        .tp_mode         (tp_mode),
        .ddr_rd_start    (ddr_rd_start[4]),
        .ddr_rd_grant    (ddr_rd_grant[4]),
        .ddr_rd_beat_addr(ddr_addr[4]),
        .ddr_rd_beat_cnt (ddr_cnt[4]),
        .ddr_rd_cap_base (ddr_cbase[4]),
        .ddr_rd_cap_bound(ddr_cbound[4]),
        .ddr_rd_valid    (ddr_rd_valid[4]),
        .ddr_rd_data     (ddr_rd_data),
        .ddr_rd_ready    (ddr_rd_ready[4]),
        .mul_req_valid   (mul_req_valid[1]),
        .mul_req_ready   (mul_req_ready[1]),
        .mul_req_a       (mul_a[1]),
        .mul_req_b       (mul_b[1]),
        .mul_resp_valid  (mul_resp_valid[1]),
        .mul_resp_res    (mul_resp_res),
        .dbg_busy        (b_rope),
        .dbg_cap_err     (e_rope)
    );

    // 7. pe_attn_gqa (0xD300, 3x GQA KV-Tile Reuse + 2:1 Head-Split, K_WIDE=2 -> 21.25/24 DSP, 2x faster K-dot!)
    pe_attn_gqa #(
        .PE_ID      (`PE_ID_ATTN_KV),
        .OUT_DEST   (`PE_ID_FORK_QKV),
        .OUT_PORT   (`LIN0_PORT_WO),
        .ENFORCE_CAP(ENFORCE_CAP),
        .EXP_FILE   (EXP_FILE),
        .K_WIDE     (2)
    ) u_attn (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (attn_in_tok),
        .in_valid        (attn_in_v),
        .in_ready        (attn_in_rdy),
        .in_cap_sealed   (attn_in_sealed),
        .out_token       (`R_IN_TOK(6)),
        .out_valid       (r_in_valids[6]),
        .out_ready       (r_in_readys[6]),
        .out_cap_sealed  (r_in_sealed[6]),
        .err_flush_valid (err_flush_valid),
        .err_flush_req_id(err_flush_req_id),
        .tp_mode         (tp_mode),
        .ddr_wr_valid    (attn_wr_v),
        .ddr_wr_beat     (attn_wr_beat),
        .ddr_wr_data     (attn_wr_data),
        .ddr_wr_cap_base (attn_wr_cbase),
        .ddr_wr_cap_bound(attn_wr_cbound),
        .ddr_wr_ready    (attn_wr_rdy),
        .ddr_rd_start    (ddr_rd_start[5]),
        .ddr_rd_grant    (ddr_rd_grant[5]),
        .ddr_rd_beat_addr(ddr_addr[5]),
        .ddr_rd_beat_cnt (ddr_cnt[5]),
        .ddr_rd_cap_base (ddr_cbase[5]),
        .ddr_rd_cap_bound(ddr_cbound[5]),
        .ddr_rd_valid    (ddr_rd_valid[5]),
        .ddr_rd_data     (ddr_rd_data),
        .ddr_rd_ready    (ddr_rd_ready[5]),
        .mul_req_valid   (mul_req_valid[2]),
        .mul_req_ready   (mul_req_ready[2]),
        .mul_req_a         (mul_a[2]),
        .mul_req_b         (mul_b[2]),
        .mul_resp_valid    (mul_resp_valid[2]),
        .mul_resp_res      (mul_resp_res),
        .qdiv_req_valid    (qdiv_req_valid[2]),
        .qdiv_req_inv20    (attn_qdiv_inv20),
        .qdiv_req_amax     (qdiv_amax[2]),
        .qdiv_resp_valid   (qdiv_resp_valid[2]),
        .qdiv_resp_inv_step(qdiv_inv_step),
        .qdiv_resp_sx      (qdiv_sx),
        .dbg_busy          (b_attn),
        .dbg_cap_err       (e_attn)
    );

    // 8. pe_swiglu (0xD700, 2-port join Gate/Up, out8 -> direct channel to u_fork_qkv for 2:1 WDOWN!, Mul port 5)
    pe_swiglu #(
        .PE_ID      (`PE_ID_SWIGLU),
        .OUT_DEST   (`PE_ID_FORK_QKV),
        .OUT_PORT   (`LIN0_PORT_WDOWN),
        .ENFORCE_CAP(ENFORCE_CAP),
        .TP_ONLY    (TP_ONLY),
        .SIG_FILE   (SIG_FILE)
    ) u_swiglu (
        .clk             (clk),
        .rst_n           (inf_rst_n),
        .in_token        (r_out_tok),
        .in_valid        (r_out_valids[8]),
        .in_ready        (r_out_readys[8]),
        .in_cap_sealed   (r_out_sealed),
        .out_token       (sw_out_tok),
        .out_valid       (sw_out_v),
        .out_ready       (sw_out_rdy),
        .out_cap_sealed  (sw_out_sealed),
        .out_dir_lo_r    (sw_dir_lo),
        .out_dir_hi_r    (sw_dir_hi),
        .out_dir_cap_r   (sw_dir_cap),
        .err_flush_valid (err_flush_valid),
        .err_flush_req_id(err_flush_req_id),
        .tp_en           (tp_en),
        .mul_req_valid   (mul_req_valid[3]),
        .mul_req_ready   (mul_req_ready[3]),
        .mul_req_a       (mul_a[3]),
        .mul_req_b       (mul_b[3]),
        .mul_resp_valid  (mul_resp_valid[3]),
        .mul_resp_res    (mul_resp_res),
        .dbg_busy        (b_sw),
        .dbg_cap_err     (e_sw)
    );

    wire vec_p0_in_rdy;
    assign fres_p0_rdy = fres_p0_killed ? 1'b1 : vec_p0_in_rdy;

    // 9. pe_vec_add (0xD400, 2-port streaming residual add + tag advance, out9 -> in7)
    pe_vec_add #(
        .PE_ID      (`PE_ID_VEC_ADD),
        .DEST_LOOP  (`PE_ID_FORK_RES),
        .DEST_FINAL (`PE_ID_RMSNORM),
        .NUM_LAYERS (NUM_LAYERS),
        .ENFORCE_CAP(ENFORCE_CAP)
    ) u_vec_add (
        .clk               (clk),
        .rst_n             (inf_rst_n),
        .in_token          (r_out_tok),
        .in_valid          (r_out_valids[9]),
        .in_ready          (vec_in_rdy),
        .in_cap_sealed     (r_out_sealed),
        .p0_in_token       (fres_p0_tok),
        .p0_in_valid       (fres_p0_v && !fres_p0_killed),
        .p0_in_ready       (vec_p0_in_rdy),
        .p0_in_cap_sealed  (fres_p0_sealed),
        .out_token         (`R_IN_TOK(7)),
        .out_valid         (r_in_valids[7]),
        .out_ready         (r_in_readys[7]),
        .out_cap_sealed    (r_in_sealed[7]),
        .err_flush_valid   (err_flush_valid),
        .err_flush_req_id  (err_flush_req_id),
        .tp_mode           (tp_mode),
        .link_in_valid     (link_rx_vec_v),
        .link_in_ready     (link_rx_vec_rdy),
        .link_in_seq       (link_rx_vec_seq),
        .link_in_val       (link_rx_vec_val),
        .tp_p0_done        (vec_tp_p0_done),
        .tp_p0_sub         (vec_tp_p0_sub),
        .tp_has_p0         (vec_tp_has_p0),
        .tp_wdown_done     (vec_tp_wdown_done),
        .dbg_busy          (b_add),
        .dbg_cap_err       (e_add)
    );

    // Live hardware parallel execution counters:
    //   dbg_qkv_parallel: u_lin0 (WQ) & u_lin1 (WK+WV) active simultaneously (sub_phase == 0)
    //   dbg_gu_parallel:  u_lin0 (WGATE) & u_lin1 (WUP) active simultaneously (sub_phase == 1)
    assign dbg_busy         = rtr_busy | b_mint | b_sdio | boot_active | b_link | b_emb | b_fres | b_norm | b_fqkv |
                              b_lin0 | b_lin1 | b_rope | b_attn | b_sw | b_add;
    assign dbg_qkv_parallel = m_lin0 & m_lin1 & !lin0_sub;
    assign dbg_gu_parallel  = m_lin0 & m_lin1 &  lin0_sub;
    assign dbg_cap_err      = e_mint | e_sdio | e_link | link_err_sticky | e_emb | e_fres | e_norm | e_fqkv |
                              e_lin0 | e_lin1 | e_rope | e_attn | e_sw | e_add | ddr_cap_err;
    assign dbg_prof         = {(lm_lin0 | lm_lin1), b_attn, (s_lin0 | s_lin1), m_lin1, m_lin0, ddr_pe_beat};

    `undef R_IN_TOK

endmodule
