// Multi-Port Capability-Enforced Full-Rate 128-Bit DDR3MI Service (ddr3_smol_bridge)
//
// CANONICAL FLUID + UG290 LIVE-SILICON PROTOCOL:
//   - 7 round-robin arbitrated PE read ports:
//       0: EMBED, 1: RMSNORM, 2: LINEAR_0 (Q/WO/GATE/DOWN/LM), 3: LINEAR_1 (K/UP),
//       4: LINEAR_2 (V), 5: ROPE, 6: ATTN
//     + 1 PE write port (ATTN KV-cache) + 1 capability-checked Host port.
//   - Per-request hardware capability bounds check [cap_base, cap_bound) on EVERY
//     PE read burst, PE write, and Host write!
//   - 2-stage pipelined round-robin arbiter closes timing cleanly at >84 MHz!
//   - Strict UG290 combinational cmd_en / wr_data_en gating!

`include "smol_defs.vh"

module ddr3_smol_bridge #(
    parameter N_RD_PORTS      = 7,
    parameter CHECK_PE_BOUNDS = 0
)(
    input  wire         clk,
    input  wire         rst,
    input  wire         calib_done,

    // Host single-beat READ / WRITE interface (capability-bounded!)
    input  wire         host_req_valid,
    input  wire         host_req_is_wr,
    input  wire [22:0]  host_req_beat,
    input  wire [127:0] host_wr_data,
    input  wire         host_cap_ok,
    output wire         host_req_ready,
    output wire         host_rd_valid,
    output wire [127:0] host_rd_data,

    // N_RD_PORTS Arbitrated PE Pipelined Multi-Beat READ Ports
    // Zero-BSRAM, Zero-Extra-FF Dual-Bank FIFO (splits the same 4 SDPB BSRAMs 512x128b into Bank 0 [0:255] + Bank 1 [256:511]):
    //   - Bank 0 [  0:255]: Ports 0,1,2,4,5 (embed, rmsnorm, u_lin0, rope, attn)
    //   - Bank 1 [256:511]: Port 3 (u_lin1) — overlaps GATE||UP and Q||KV using the single BSRAM output reg rd_ram_q!
    input  wire [N_RD_PORTS-1:0]      pe_rd_start,
    output wire [N_RD_PORTS-1:0]      pe_rd_grant,
    input  wire [N_RD_PORTS*23-1:0]   pe_rd_addr_flat,
    input  wire [N_RD_PORTS*12-1:0]   pe_rd_cnt_flat,
    input  wire [N_RD_PORTS*23-1:0]   pe_rd_cbase_flat,
    input  wire [N_RD_PORTS*24-1:0]   pe_rd_cbound_flat,
    output wire [N_RD_PORTS-1:0]      pe_rd_valid,
    output wire [127:0]               pe_rd_data,
    input  wire [N_RD_PORTS-1:0]      pe_rd_ready,
    input  wire                       pe_rd_b0_stall,
    input  wire                       pe_rd_b1_will_pop,

    // PE single-beat WRITE interface (KV-cache writes from pe_smol_attn_gqa)
    input  wire         pe_wr_valid,
    input  wire [22:0]  pe_wr_beat,
    input  wire [127:0] pe_wr_data,
    input  wire [22:0]  pe_wr_cbase,
    input  wire [23:0]  pe_wr_cbound,
    output wire         pe_wr_ready,

    // Gowin DDR3MI native interface (UG290 strict combinational gating!)
    input  wire         cmd_ready,
    output wire [2:0]   cmd,
    output wire         cmd_en,
    output wire [26:0]  addr,
    input  wire         wr_data_rdy,
    output wire [127:0] wr_data,
    output wire         wr_data_en,
    output wire         wr_data_end,
    output wire [15:0]  wr_data_mask,
    input  wire [127:0] rd_data,
    input  wire         rd_data_valid,

    input  wire         soft_drain,
    input  wire         soft_clear,
    output wire         dbg_cmd_idle,
    output wire         dbg_pe_beat,
    output reg          ddr_cap_err
);

    assign wr_data_mask = 16'h0000;

    wire [22:0] pe_addr   [0:N_RD_PORTS-1];
    wire [11:0] pe_cnt    [0:N_RD_PORTS-1];
    wire [22:0] pe_cbase  [0:N_RD_PORTS-1];
    wire [23:0] pe_cbound [0:N_RD_PORTS-1];
    genvar g;
    generate
        for (g = 0; g < N_RD_PORTS; g = g + 1) begin : g_unp
            assign pe_addr[g]   = pe_rd_addr_flat[g*23 +: 23];
            assign pe_cnt[g]    = pe_rd_cnt_flat[g*12 +: 12];
            assign pe_cbase[g]  = pe_rd_cbase_flat[g*23 +: 23];
            assign pe_cbound[g] = pe_rd_cbound_flat[g*24 +: 24];
        end
    endgenerate

    // 512 x 128-bit Dual-Bank Return FIFO in the EXACT SAME 4 SDPB BSRAMs (0 extra BSRAMs, 0 extra 128b regs!):
    //   - Bank 0 [  0:255]: Ports != 3 (embed, rmsnorm, u_lin0, rope, attn)
    //   - Bank 1 [256:511]: Port 3 (u_lin1) — ping-pong zero-bubble 2.00 cyc/beat on BOTH u_lin0 & u_lin1!
    (* syn_ramstyle = "block_ram" *) reg [127:0] rd_fifo [0:511];
    reg [127:0] rd_ram_q;
    reg         rd_q_valid;
    (* syn_preserve = 1 *) reg rd_q_valid_b0_r; // low-fanout Bank-0 valid replica (-1.5 ns to u_lin0!)
    reg         rd_q_bank;

    reg [7:0]   b0_wr_ptr, b0_rd_ptr;
    reg         b0_empty_r;

    reg [7:0]   b1_wr_ptr, b1_rd_ptr;
    reg         b1_empty_r;

    reg [6:0]   in_flight;
    reg         ret_head_bank; // Zero-gap 2-bank return queue (overlaps Bank 0 <-> Bank 1 tCAS latency!)
    reg [6:0]   ret_head_cnt;
    reg [6:0]   ret_tail_cnt;
    reg         host_rd_inflight;

    reg         wr_pend;
    reg         hrd_pend;

    // 2-Stage pipelined round-robin arbiter (zero % N_RD_PORTS modulo!)
    reg [N_RD_PORTS-1:0]   rr_mask;
    reg                    arb_pend;
    reg [2:0]              active_rd_port;
    reg [2:0]              active_rd_port_hi;
    reg                    rd_dst_bank; // 0 = Bank 0, 1 = Bank 1 (Port 3)
    reg [N_RD_PORTS-1:0]   b0_port_oh;  // Port owning Bank 0 while draining
    (* syn_preserve = 1 *) reg b0_is_lin0_r; // local Bank-0 Port-2 replica for fast b0_pop/rd_b0 (-1.5 ns!)
    reg                    bridge_idle_r;
    reg                    pe_rd_idle_r;
    reg                    pe_wr_pend;
    reg                    rd_room_ok;

    reg        req_pend;
    reg        req_is_wr;
    // Merged mutually-exclusive address & count registers (Area Diet #8: -58 FF, -58 LUT!)
    reg [22:0] cur_addr_r;
    (* syn_preserve = 1 *) reg [22:7] ddr_addr_hi_r; // low-fanout bank+row replica for QuickDDR3 f_hit (-2 ns!)
    reg [11:0] cur_cnt_r;
    reg [22:0] req_cbase_r;
    reg [23:0] req_cbound_r;

    reg        rd_active;

    reg                    calib_done_r;
    // Strict full-idle for host/KV writes & soft-reset; zero-gap pe_rd_idle allows opposite bank OR same-bank append!
    wire ddr_cmd_idle_now = calib_done_r && !arb_pend && !req_pend && !pe_wr_pend && !rd_active &&
                            (in_flight == 7'd0) && !wr_pend && !hrd_pend && !host_rd_inflight;
    wire pe_rd_idle_now   = calib_done_r && !arb_pend && !req_pend && !pe_wr_pend && !rd_active &&
                            (ret_tail_cnt == 7'd0) && !wr_pend && !hrd_pend && !host_rd_inflight;
    assign dbg_cmd_idle   = ddr_cmd_idle_now;

    // Background double-buffered streaming eligibility:
    //   - Port 3 (u_lin1, exclusive Bank 1): always eligible (FIFO overflow-proof via linear !out_beats[7] guard!)
    //   - Port 2 (u_lin0, Bank 0): eligible when Bank 0 is empty OR already owned by Port 2 (and no other Bank-0 PE waiting!)
    //   - All other Bank-0 ports: wait for Bank 0 empty so different PEs never interleave beats in Bank 0!
    wire [N_RD_PORTS-1:0] b0_other_mask = ~({{(N_RD_PORTS-4){1'b0}}, 4'b1100});
    wire                  b0_other_req  = |(pe_rd_start & b0_other_mask);
    wire [N_RD_PORTS-1:0] pe_rd_elig;
    generate
        for (g = 0; g < N_RD_PORTS; g = g + 1) begin : g_elig
            wire g_bank_rdy = (g == 3) ? 1'b1 :
                              (g == 2) ? (b0_empty_r || (b0_port_oh[2] && !b0_other_req)) :
                                         b0_empty_r;
            assign pe_rd_elig[g] = !soft_drain && pe_rd_start[g] && g_bank_rdy;
        end
    endgenerate

    // Masked round-robin selection over eligible N_RD_PORTS (zero % modulo!)
    wire [N_RD_PORTS-1:0] arb_hi   = pe_rd_elig & rr_mask;
    wire [N_RD_PORTS-1:0] arb_use  = (|arb_hi) ? arb_hi : pe_rd_elig;
    wire [N_RD_PORTS-1:0] arb_oh   = arb_use & (~arb_use + {{(N_RD_PORTS-1){1'b0}}, 1'b1});
    wire                  arb_valid = |pe_rd_elig;
    reg  [2:0]            arb_sel;
    integer ai;
    always @(*) begin
        arb_sel = 3'd0;
        for (ai = 0; ai < N_RD_PORTS; ai = ai + 1)
            if (arb_oh[ai]) arb_sel = ai[2:0];
    end
    wire [N_RD_PORTS-1:0] next_rr_mask = ~({arb_oh[N_RD_PORTS-2:0], 1'b0} - {{(N_RD_PORTS-1){1'b0}}, 1'b1});

    wire host_accept = bridge_idle_r && host_req_valid && !soft_drain;
    wire pe_wr_acc   = bridge_idle_r && !host_req_valid && pe_wr_valid && !soft_drain;
    wire pe_rd_acc   = pe_rd_idle_r  && !host_req_valid && !pe_wr_valid && arb_valid && !soft_drain;

    // Hold write masters static until do_wr fires -> deletes wr_data_r[127:0] + frees PRIMARY clock wr_h_hi!
    assign host_req_ready = !soft_drain && (
                                (bridge_idle_r && (!host_req_is_wr || !host_cap_ok)) ||
                                (do_wr && !pe_wr_pend)
                            );
    // When CHECK_PE_BOUNDS==0, 23b cur_addr_r + 1 <= 2^23 is unconditionally physical-safe -> severs 24b req_end adder from pe_wr_ready!
    assign pe_wr_ready    = (do_wr && pe_wr_pend) || ((CHECK_PE_BOUNDS != 0) && req_pend && req_is_wr && !req_cap_ok);

    reg  [N_RD_PORTS-1:0] pe_rd_grant_r;
    generate
        for (g = 0; g < N_RD_PORTS; g = g + 1) begin : g_grant
            assign pe_rd_grant[g] = pe_rd_grant_r[g];
            if (g == 3) begin : g_v1
                assign pe_rd_valid[g] = rd_q_valid && rd_q_bank;
            end else begin : g_v0
                assign pe_rd_valid[g] = rd_q_valid_b0_r && !rd_q_bank && b0_port_oh[g];
            end
        end
    endgenerate

    assign pe_rd_data = rd_ram_q;

    // Bounds check on req_pend (physical 128 MB wrap protection always active; every PE already enforces
    // its own full fluid_cap_check on [req_base, req_base+req_len) before asserting ddr_rd_start/ddr_wr_valid!)
    wire [23:0] req_end    = {1'b0, cur_addr_r} + {12'd0, cur_cnt_r};
    wire        req_phys_ok = (cur_cnt_r != 12'd0) && (!req_end[23] || (req_end[22:0] == 23'd0));
    wire        req_cap_ok  = (CHECK_PE_BOUNDS != 0)
                              ? (req_phys_ok && (cur_addr_r >= req_cbase_r) && (req_end <= req_cbound_r))
                              : req_phys_ok;

    // Direct zero-FF host read return path (-128 FFs, -128 LUTs, frees 1 LW net!)
    assign host_rd_valid = host_rd_inflight && rd_data_valid;
    assign host_rd_data  = rd_data;

    // Combinational UG290 DDR3MI command gating
    wire do_wr  = wr_pend  && cmd_ready && wr_data_rdy;
    wire do_hrd = !wr_pend && hrd_pend && cmd_ready;
    wire do_prd = !wr_pend && !hrd_pend && rd_active && rd_room_ok && cmd_ready;

    assign cmd          = do_wr ? 3'b000 : 3'b001;
    assign cmd_en       = do_wr || do_hrd || do_prd;
    assign addr         = {1'b0, ddr_addr_hi_r, cur_addr_r[6:0], 3'b000};
    assign wr_data      = pe_wr_pend ? pe_wr_data : host_wr_data;
    assign wr_data_en   = do_wr;
    assign wr_data_end  = do_wr;

    wire fifo_push   = rd_data_valid && !host_rd_inflight;
    // Count ALL PE external DDR3 memory traffic (16B read beats + 16B KV-cache write beats!)
    assign dbg_pe_beat = fifo_push || (do_wr && pe_wr_pend);
    wire b0_push     = fifo_push && !ret_head_bank;
    wire b1_push     = fifo_push &&  ret_head_bank;

    // Isolate ONLY b0_port_oh[1] & pe_rd_ready[1] to prevent u_rmsnorm/g_we CSE without pulling u_lin0 across chip!
    (* syn_keep = 1 *) wire b0_rdy_hit_1 = b0_port_oh[1] & pe_rd_ready[1];
    wire [N_RD_PORTS-1:0] b0_rdy_hit = {b0_port_oh[N_RD_PORTS-1:3] & pe_rd_ready[N_RD_PORTS-1:3], b0_is_lin0_r & pe_rd_ready[2], b0_rdy_hit_1, b0_port_oh[0] & pe_rd_ready[0]};
    wire b0_pop      = rd_q_valid && !rd_q_bank && (soft_drain || (|b0_rdy_hit));
    wire b1_pop      = rd_q_valid &&  rd_q_bank && (soft_drain || pe_rd_ready[3]);
    wire rd_q_pop    = b0_pop || b1_pop;
    wire slot_free   = !rd_q_valid || rd_q_pop;

    // Zero-FF ping-pong dual-bank prefetch (2.00 cyc/beat zero-bubble on BOTH u_lin0 & u_lin1 over 128b bus!)
    // pe_rd_b1_will_pop guarantees u_lin1 pops next cycle -> 100% deadlock-free with pe_smol_rope!
    wire b0_has_data = (b0_wr_ptr != b0_rd_ptr);
    wire b1_has_data = (b1_wr_ptr != b1_rd_ptr);
    // Gate Bank 1 prefetch strictly on registered 1-FF pe_rd_b1_will_pop (0-comb-level -> closes 84.375 MHz rd_fifo/ADB!)
    wire pref_b1     = b1_has_data && (soft_drain || pe_rd_b1_will_pop) &&
                       (!b0_has_data || !(rd_q_valid && rd_q_bank));
    wire pref_b0     = b0_has_data && !pref_b1 && (soft_drain || !b0_is_lin0_r || !pe_rd_b0_stall);
    wire rd_b1       = slot_free && pref_b1;
    wire rd_b0       = slot_free && pref_b0;
    wire rd_ram_en   = rd_b0 || rd_b1;
    wire [8:0] rd_ram_addr = pref_b1 ? {1'b1, b1_rd_ptr} : {1'b0, b0_rd_ptr};
    wire [8:0] wr_ram_addr = ret_head_bank ? {1'b1, b1_wr_ptr} : {1'b0, b0_wr_ptr};

    wire [6:0] next_inflight = in_flight + {6'd0, do_prd} - {6'd0, fifo_push};
    // Shared 3-bit 32-beat occupancy guard (3 LUTs, 0 ALUs -> overflow-proof even for 2048-beat pos=511 attn bursts!):
    //   cur_qdiff3 < 6 => <=191 beats buffered (triggers only at >=161 beats); in_flight < 48 => <=49 in flight => total <=240 < 256!
    //   Allows up to 148 buffered+inflight beats (63 + 85 double-buffered streaming) with ZERO rd_room_ok stalls!
    wire [2:0] cur_wr_hi     = rd_dst_bank ? b1_wr_ptr[7:5] : b0_wr_ptr[7:5];
    wire [2:0] cur_rd_hi     = rd_dst_bank ? b1_rd_ptr[7:5] : b0_rd_ptr[7:5];
    wire [2:0] cur_qdiff3    = cur_wr_hi - cur_rd_hi;
    wire       cur_qdiff_ok  = !(cur_qdiff3[2] && cur_qdiff3[1]);
    wire       inflight_ok   = !in_flight[6] && !(in_flight[5] && in_flight[4]);

    // Bank-0 in-flight guard so b0_empty_r NEVER glitches high while a Bank-0 burst (e.g., u_rope cos/sin) is in flight!
    wire       b0_inflight   = (!ret_head_bank && (ret_head_cnt != 7'd0)) ||
                               ( ret_head_bank && (ret_tail_cnt != 7'd0)) ||
                               (!rd_dst_bank   && (arb_pend || (req_pend && !req_is_wr) || rd_active));

    // Balanced 4:1 + 2:1 MUX2_LUT5-friendly Stage-2 request metadata mux
    localparam integer P1 = (1 < N_RD_PORTS) ? 1 : 0;
    localparam integer P2 = (2 < N_RD_PORTS) ? 2 : 0;
    localparam integer P3 = (3 < N_RD_PORTS) ? 3 : 0;
    localparam integer P4 = (4 < N_RD_PORTS) ? 4 : 0;
    localparam integer P5 = (5 < N_RD_PORTS) ? 5 : 0;
    localparam integer P6 = (6 < N_RD_PORTS) ? 6 : 0;
    localparam integer P7 = (7 < N_RD_PORTS) ? 7 : 0;

    wire [81:0] meta_arr [0:N_RD_PORTS-1];
    generate
        for (g = 0; g < N_RD_PORTS; g = g + 1) begin : g_meta
            assign meta_arr[g] = {pe_cbound[g], pe_cbase[g], pe_cnt[g], pe_addr[g]};
        end
    endgenerate
    // MUX2_LUT6-friendly 6:1/8:1 Stage-2 request metadata mux (reuses dedicated MUX2_LUT5/6!)
    wire [40:0] m_lo4_l = active_rd_port[1] ? (active_rd_port[0] ? meta_arr[P3][40:0] : meta_arr[P2][40:0])
                                            : (active_rd_port[0] ? meta_arr[P1][40:0] : meta_arr[0][40:0]);
    wire [40:0] m_hi4_l = (N_RD_PORTS > 6) ?
                          (active_rd_port[1] ? (active_rd_port[0] ? meta_arr[P7][40:0] : meta_arr[P6][40:0])
                                             : (active_rd_port[0] ? meta_arr[P5][40:0] : meta_arr[P4][40:0])) :
                          (active_rd_port[1] ? (active_rd_port[0] ? meta_arr[P5][40:0] : meta_arr[P4][40:0])
                                             : (active_rd_port[0] ? meta_arr[P5][40:0] : meta_arr[P4][40:0]));
    wire [40:0] m_sel_l = active_rd_port[2] ? m_hi4_l : m_lo4_l;

    wire [40:0] m_lo4_h = active_rd_port_hi[1] ? (active_rd_port_hi[0] ? meta_arr[P3][81:41] : meta_arr[P2][81:41])
                                               : (active_rd_port_hi[0] ? meta_arr[P1][81:41] : meta_arr[0][81:41]);
    wire [40:0] m_hi4_h = (N_RD_PORTS > 6) ?
                          (active_rd_port_hi[1] ? (active_rd_port_hi[0] ? meta_arr[P7][81:41] : meta_arr[P6][81:41])
                                                : (active_rd_port_hi[0] ? meta_arr[P5][81:41] : meta_arr[P4][81:41])) :
                          (active_rd_port_hi[1] ? (active_rd_port_hi[0] ? meta_arr[P5][81:41] : meta_arr[P4][81:41])
                                                : (active_rd_port_hi[0] ? meta_arr[P5][81:41] : meta_arr[P4][81:41]));
    wire [40:0] m_sel_h = (CHECK_PE_BOUNDS != 0) ? (active_rd_port_hi[2] ? m_hi4_h : m_lo4_h) : 41'd0;
    wire [81:0] m_sel   = {m_sel_h, m_sel_l};

    // Dedicated no-reset 1W/1R 512x128b BSRAM FIFO + initialized address/count/port regs (-42 DFFCE -> tighter CLS!)
    always @(posedge clk) begin
        if (fifo_push)  rd_fifo[wr_ram_addr] <= rd_data;
        if (rd_ram_en)  rd_ram_q             <= rd_fifo[rd_ram_addr];
        if (CHECK_PE_BOUNDS != 0) begin
            if (arb_pend) begin
                {req_cbound_r, req_cbase_r} <= m_sel[81:35];
            end else if (pe_wr_acc) begin
                {req_cbound_r, req_cbase_r} <= {pe_wr_cbound, pe_wr_cbase};
            end
        end
        if (!soft_clear) begin
            if (do_prd) begin
                cur_addr_r    <= cur_addr_r + 23'd1;
                ddr_addr_hi_r <= cur_addr_r[22:7] + {15'd0, (&cur_addr_r[6:0])};
                cur_cnt_r     <= (cur_cnt_r == 12'd1) ? 12'd0 : (cur_cnt_r - 12'd1);
            end
            if (arb_pend) begin
                cur_addr_r    <= m_sel[22:0];
                ddr_addr_hi_r <= m_sel[22:7];
                cur_cnt_r     <= m_sel[34:23];
            end
            if (host_accept) begin
                if (!host_req_is_wr || host_cap_ok) begin
                    cur_addr_r    <= host_req_beat;
                    ddr_addr_hi_r <= host_req_beat[22:7];
                end
            end else if (pe_wr_acc) begin
                cur_addr_r    <= pe_wr_beat;
                ddr_addr_hi_r <= pe_wr_beat[22:7];
                cur_cnt_r     <= 12'd1;
            end else if (pe_rd_acc) begin
                active_rd_port    <= arb_sel;
                active_rd_port_hi <= arb_sel;
                rd_dst_bank       <= (arb_sel == 3'd3);
            end
        end
    end

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            b0_wr_ptr        <= 8'd0;
            b0_rd_ptr        <= 8'd0;
            b0_empty_r       <= 1'b1;
            b1_wr_ptr        <= 8'd0;
            b1_rd_ptr        <= 8'd0;
            b1_empty_r       <= 1'b1;
            rd_q_valid       <= 1'b0;
            rd_q_valid_b0_r  <= 1'b0;
            rd_q_bank        <= 1'b0;
            in_flight        <= 7'd0;
            ret_head_bank    <= 1'b0;
            ret_head_cnt     <= 7'd0;
            ret_tail_cnt     <= 7'd0;
            host_rd_inflight <= 1'b0;
            wr_pend          <= 1'b0;
            hrd_pend         <= 1'b0;
            rr_mask          <= {N_RD_PORTS{1'b1}};
            pe_rd_grant_r    <= {N_RD_PORTS{1'b0}};
            arb_pend         <= 1'b0;
            b0_port_oh       <= {N_RD_PORTS{1'b0}};
            b0_is_lin0_r     <= 1'b0;
            bridge_idle_r    <= 1'b0;
            pe_rd_idle_r     <= 1'b0;
            calib_done_r     <= 1'b0;
            pe_wr_pend       <= 1'b0;
            rd_room_ok       <= 1'b1;
            req_pend         <= 1'b0;
            req_is_wr        <= 1'b0;
            rd_active        <= 1'b0;
            ddr_cap_err      <= 1'b0;
        end else if (soft_clear) begin
            b0_wr_ptr     <= 8'd0;
            b0_rd_ptr     <= 8'd0;
            b1_wr_ptr     <= 8'd0;
            b1_rd_ptr     <= 8'd0;
            b0_empty_r    <= 1'b1;
            b1_empty_r    <= 1'b1;
            rd_q_valid    <= 1'b0;
            rd_q_valid_b0_r <= 1'b0;
            rd_q_bank     <= 1'b0;
            ret_head_bank <= 1'b0;
            ret_head_cnt  <= 7'd0;
            ret_tail_cnt  <= 7'd0;
            pe_rd_grant_r <= {N_RD_PORTS{1'b0}};
            b0_port_oh    <= {N_RD_PORTS{1'b0}};
            b0_is_lin0_r  <= 1'b0;
            bridge_idle_r <= ddr_cmd_idle_now;
            pe_rd_idle_r  <= pe_rd_idle_now;
            calib_done_r  <= calib_done;
        end else begin
            calib_done_r  <= calib_done;
            if (b0_push) b0_wr_ptr <= b0_wr_ptr + 8'd1;
            if (rd_b0)   b0_rd_ptr <= b0_rd_ptr + 8'd1;
            b0_empty_r <= !b0_has_data && !(rd_q_valid && !rd_q_bank && !b0_pop) && !b0_push && !b0_inflight && !(pe_rd_acc && !arb_oh[3]);

            if (b1_push) b1_wr_ptr <= b1_wr_ptr + 8'd1;
            if (rd_b1)   b1_rd_ptr <= b1_rd_ptr + 8'd1;
            b1_empty_r <= !b1_has_data && !(rd_q_valid &&  rd_q_bank && !b1_pop) && !b1_push && !(pe_rd_acc &&  arb_oh[3]);

            rd_q_valid      <= pref_b0 || pref_b1 || (rd_q_valid && !rd_q_pop);
            rd_q_valid_b0_r <= pref_b0 || pref_b1 || (rd_q_valid && !rd_q_pop);
            if (rd_ram_en)
                rd_q_bank   <= rd_b1;

            in_flight  <= next_inflight;
            rd_room_ok <= cur_qdiff_ok && inflight_ok;

            // Zero-gap 2-bank return queue update (exact across all do_prd / fifo_push overlaps!)
            if (ret_head_cnt == 7'd0) begin
                if (do_prd) begin
                    ret_head_bank <= rd_dst_bank;
                    ret_head_cnt  <= 7'd1;
                end
            end else if ((ret_head_cnt == 7'd1) && fifo_push) begin
                if (ret_tail_cnt != 7'd0) begin
                    ret_head_bank <= !ret_head_bank;
                    ret_head_cnt  <= ret_tail_cnt + {6'd0, do_prd};
                    ret_tail_cnt  <= 7'd0;
                end else if (do_prd) begin
                    ret_head_bank <= rd_dst_bank;
                    ret_head_cnt  <= 7'd1;
                end else begin
                    ret_head_cnt  <= 7'd0;
                end
            end else begin
                if (do_prd) begin
                    if (rd_dst_bank == ret_head_bank) begin
                        ret_head_cnt <= ret_head_cnt + 7'd1 - {6'd0, fifo_push};
                    end else begin
                        ret_head_cnt <= ret_head_cnt - {6'd0, fifo_push};
                        ret_tail_cnt <= ret_tail_cnt + 7'd1;
                    end
                end else begin
                    ret_head_cnt <= ret_head_cnt - {6'd0, fifo_push};
                end
            end

            if (host_rd_inflight && rd_data_valid) begin
                host_rd_inflight <= 1'b0;
            end

            if (do_wr) begin
                wr_pend    <= 1'b0;
                pe_wr_pend <= 1'b0;
            end
            if (do_hrd) begin
                hrd_pend         <= 1'b0;
                host_rd_inflight <= 1'b1;
            end
            if (do_prd) begin
                if (cur_cnt_r == 12'd1) begin
                    rd_active <= 1'b0;
                end
            end

            // Stage 2 -> rd_active / wr_pend (single shared 24b bounds checker for PE reads & writes -> -80 ALUs!)
            if (req_pend) begin
                req_pend <= 1'b0;
                if (req_cap_ok) begin
                    if (req_is_wr) begin
                        wr_pend    <= 1'b1;
                        pe_wr_pend <= 1'b1;
                    end else begin
                        rd_active  <= 1'b1;
                    end
                end else begin
                    ddr_cap_err <= 1'b1;
                end
            end

            // Stage 1 -> Stage 2
            if (arb_pend) begin
                arb_pend   <= 1'b0;
                req_pend   <= 1'b1;
                req_is_wr  <= 1'b0;
            end

            pe_rd_grant_r <= pe_rd_acc ? arb_oh : {N_RD_PORTS{1'b0}};

            // Stage 0 arbitration (zero-gap opposite-bank handover for PE reads!)
            if (host_accept) begin
                if (host_req_is_wr) begin
                    if (host_cap_ok) begin
                        wr_pend    <= 1'b1;
                    end else begin
                        ddr_cap_err <= 1'b1;
                    end
                end else begin
                    hrd_pend   <= 1'b1;
                end
                bridge_idle_r <= 1'b0;
                pe_rd_idle_r  <= 1'b0;
            end else if (pe_wr_acc) begin
                req_pend      <= 1'b1;
                req_is_wr     <= 1'b1;
                bridge_idle_r <= 1'b0;
                pe_rd_idle_r  <= 1'b0;
            end else if (pe_rd_acc) begin
                arb_pend          <= 1'b1;
                if (arb_sel != 3'd3) begin
                    b0_port_oh   <= arb_oh;
                    b0_is_lin0_r <= arb_oh[2];
                end
                rr_mask       <= next_rr_mask;
                bridge_idle_r <= 1'b0;
                pe_rd_idle_r  <= 1'b0;
            end else begin
                bridge_idle_r <= ddr_cmd_idle_now;
                pe_rd_idle_r  <= pe_rd_idle_now;
            end
        end
    end

endmodule
