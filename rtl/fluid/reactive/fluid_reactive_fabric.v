// Canonical 256-Bit Reactive FLUID Fabric (fluid_reactive_fabric)
//
// Connects 6 canonical 256-bit FLUID endpoints over lossless `router_fluid_256`:
//   - Host ingress (hardware-stamped `host_caller_pid`, authenticated via `pe_capmint` lookup)
//   - `pe_capmint`         (16'hB000) — Hardware Root-of-Trust Capability Mint + 16-bit LFSR nonce
//   - `pe_wait_all`        (16'h7100) — 2-input atomic subgraph barrier -> `pe_reactive_alu`
//   - `pe_reactive_alu`    (16'h1000) — 8-cycle epoch-versioned Reactive ALU -> `PE_SINK`
//   - `pe_reactive_branch` (16'h2000) — Reactive Branch with untaken-path REACTIVE_DROP retraction
//   - `pe_reactive_mem_sb` (16'h3000) — Reactive Memory with 1-entry Speculative Store Buffer
//   - `PE_SINK`            (16'hFFFF) — Host output egress
//
// Zero CPUs, zero soft cores, zero forbidden Gowin DSPs, mandatory `fluid_cap_check` on EVERY PE!

`include "reactive_defs.vh"
`include "pe_interface.vh"

module fluid_reactive_fabric #(
    parameter [15:0] HOST_CALLER_PID = 16'd1
)(
    input  wire                    clk,
    input  wire                    rst_n,

    // Host ingress (canonical 256-bit token)
    input  wire [`TOKEN_WIDTH-1:0] host_in_token,
    input  wire                    host_in_valid,
    output wire                    host_in_ready,

    // SINK egress (canonical 256-bit token)
    output wire [`TOKEN_WIDTH-1:0] sink_out_token,
    output wire                    sink_out_valid,
    input  wire                    sink_out_ready,

    // Live hardware telemetry
    output wire                    dbg_busy,
    output wire                    dbg_cap_err,
    output wire [31:0]             dbg_hop_cnt,
    output wire [15:0]             dbg_stale_rej,
    output wire [15:0]             dbg_inv_cnt,
    output wire [15:0]             dbg_cancel_cnt,
    output wire [15:0]             dbg_sb_commits,
    output wire [15:0]             dbg_sb_rollbacks,
    output wire [15:0]             dbg_branch_retracts
);

    // Stamp hardware-authenticated `HOST_CALLER_PID` into host_in_token[31:16]
    // (ignores untrusted host caller_pid bits — prevents cross-PID impersonation!)
    wire [`TOKEN_WIDTH-1:0] host_stamped_tok = {
        host_in_token[255:32],
        HOST_CALLER_PID,
        host_in_token[15:0]
    };

    // Hardware capability table lookup for host ingress provenance seal
    wire host_lookup_sealed;

    // Router I/O ports:
    //   Inputs (N_IN = 6):
    //     0 = host_in
    //     1 = pe_capmint
    //     2 = pe_wait_all
    //     3 = pe_reactive_alu
    //     4 = pe_reactive_branch
    //     5 = pe_reactive_mem_sb
    //   Outputs (N_OUT = 6):
    //     0 = PE_SINK            (16'hFFFF)
    //     1 = pe_capmint         (16'hB000)
    //     2 = pe_wait_all        (16'h7100)
    //     3 = pe_reactive_alu    (16'h1000)
    //     4 = pe_reactive_branch (16'h2000)
    //     5 = pe_reactive_mem_sb (16'h3000)

    localparam N_IN  = 6;
    localparam N_OUT = 6;
    localparam [N_OUT*16-1:0] DEST_IDS = {
        `PE_ID_RMEM0,     // out 5
        `PE_ID_RBRANCH0,  // out 4
        `PE_ID_RALU0,     // out 3
        `PE_ID_RWAIT0,    // out 2
        `PE_ID_CAPMINT,   // out 1
        `PE_SINK          // out 0
    };

    wire [`TOKEN_WIDTH-1:0] cap_out_tok, wait_out_tok, alu_out_tok, br_out_tok, mem_out_tok;
    wire cap_out_val, wait_out_val, alu_out_val, br_out_val, mem_out_val;
    wire cap_out_seal, wait_out_seal, alu_out_seal, br_out_seal, mem_out_seal;
    wire [N_IN-1:0] in_readys;

    wire [`TOKEN_WIDTH-1:0] rtr_out_tok;
    wire                    rtr_out_seal;
    wire [N_OUT-1:0]        rtr_out_valids;
    wire                    cap_in_rdy, wait_in_rdy, alu_in_rdy, br_in_rdy, mem_in_rdy;

    assign host_in_ready = in_readys[0];

    wire [N_IN*`TOKEN_WIDTH-1:0] rtr_in_tokens = {
        mem_out_tok,
        br_out_tok,
        alu_out_tok,
        wait_out_tok,
        cap_out_tok,
        host_stamped_tok
    };
    wire [N_IN-1:0] rtr_in_valids = {
        mem_out_val,
        br_out_val,
        alu_out_val,
        wait_out_val,
        cap_out_val,
        host_in_valid
    };
    wire [N_IN-1:0] rtr_in_sealed = {
        mem_out_seal,
        br_out_seal,
        alu_out_seal,
        wait_out_seal,
        cap_out_seal,
        host_lookup_sealed
    };
    wire [N_OUT-1:0] rtr_out_readys = {
        mem_in_rdy,
        br_in_rdy,
        alu_in_rdy,
        wait_in_rdy,
        cap_in_rdy,
        sink_out_ready
    };

    wire       rtr_err_flush_v;
    wire [7:0] rtr_err_flush_req;
    wire       rtr_busy;

    router_fluid_256 #(
        .N_IN     (N_IN),
        .N_OUT    (N_OUT),
        .DEST_IDS (DEST_IDS)
    ) u_router (
        .clk              (clk),
        .rst_n            (rst_n),
        .in_tokens        (rtr_in_tokens),
        .in_valids        (rtr_in_valids),
        .in_readys        (in_readys),
        .in_cap_sealed    (rtr_in_sealed),
        .out_token        (rtr_out_tok),
        .out_cap_sealed   (rtr_out_seal),
        .out_valids       (rtr_out_valids),
        .out_readys       (rtr_out_readys),
        .err_flush_valid  (rtr_err_flush_v),
        .err_flush_req_id (rtr_err_flush_req),
        .kill_req_valid   (1'b0),
        .kill_req_id      (8'd0),
        .ext_hop_inc      (2'd0),
        .dbg_busy         (rtr_busy),
        .dbg_hop_cnt      (dbg_hop_cnt)
    );

    assign sink_out_token = rtr_out_tok;
    assign sink_out_valid = rtr_out_valids[0];

    // 1. Hardware Root-of-Trust Capability Mint PE (0xB000)
    //    PID 1 partition: [0x0000, 0x0080) = 16 x 64-bit RAM bank
    //    PID 2 partition: [0x0080, 0x0100) (unreachable from hardware-pinned PID 1 UART!)
    wire cap_busy;
    pe_capmint #(
        .PE_ID      (`PE_ID_CAPMINT),
        .OUT_DEST   (`PE_SINK),
        .OUT_PORT   (8'd0),
        .CAP_SLOTS  (4),
        .PID1_BASE  (32'h0000_0000),
        .PID1_BOUND (32'h0000_0080),
        .PID2_BASE  (32'h0000_0080),
        .PID2_BOUND (32'h0000_0100)
    ) u_capmint (
        .clk                (clk),
        .rst_n              (rst_n),
        .in_token           (rtr_out_tok),
        .in_valid           (rtr_out_valids[1]),
        .in_ready           (cap_in_rdy),
        .out_token          (cap_out_tok),
        .out_valid          (cap_out_val),
        .out_ready          (in_readys[1]),
        .out_cap_sealed     (cap_out_seal),
        .ingress_caller_pid (HOST_CALLER_PID),
        .lookup_tok         (host_stamped_tok),
        .lookup_is_link     (1'b0),
        .link_caller_pid    (16'd0),
        .lookup_sealed      (host_lookup_sealed),
        .dbg_busy           (cap_busy),
        .dbg_cap_err        (dbg_cap_err)
    );

    // 2. WaitAll Hierarchical Barrier PE (0x7100) -> feeds ReactiveAlu (0x1000) ports 0 & 1
    wire wait_busy;
    pe_wait_all #(
        .PE_ID       (`PE_ID_RWAIT0),
        .OUT0_DEST   (`PE_ID_RALU0),
        .OUT0_PORT   (8'd0),
        .OUT1_DEST   (`PE_ID_RALU0),
        .OUT1_PORT   (8'd1),
        .ENFORCE_CAP (1)
    ) u_wait_all (
        .clk            (clk),
        .rst_n          (rst_n),
        .in_token       (rtr_out_tok),
        .in_valid       (rtr_out_valids[2]),
        .in_ready       (wait_in_rdy),
        .in_cap_sealed  (rtr_out_seal),
        .out_token      (wait_out_tok),
        .out_valid      (wait_out_val),
        .out_ready      (in_readys[2]),
        .out_cap_sealed (wait_out_seal),
        .dbg_busy       (wait_busy)
    );

    // 3. Reactive ALU PE (0x1000): 8-cycle pipeline, glitch-free epoch match, backward PULL -> WaitAll
    wire        alu_busy;
    wire [15:0] alu_stale_rej;
    pe_reactive_alu #(
        .PE_ID               (`PE_ID_RALU0),
        .OUT_DEST            (`PE_SINK),
        .OUT_PORT            (8'd0),
        .DEFAULT_OP          (`RALU_OP_ADD),
        .LATENCY_CYCLES      (12),
        .HOLD_UNTIL_PULL     (1),
        .PORT0_CONST         (0),
        .PORT1_CONST         (0),
        .REQUIRE_EPOCH_MATCH (1),
        .HAS_UP0_ACK         (1),
        .UP0_DEST            (`PE_ID_RWAIT0),
        .UP0_PORT            (8'd128),
        .HAS_UP1_ACK         (1),
        .UP1_DEST            (`PE_ID_RWAIT0),
        .UP1_PORT            (8'd129),
        .ENFORCE_CAP         (1)
    ) u_ralu (
        .clk            (clk),
        .rst_n          (rst_n),
        .in_token       (rtr_out_tok),
        .in_valid       (rtr_out_valids[3]),
        .in_ready       (alu_in_rdy),
        .in_cap_sealed  (rtr_out_seal),
        .out_token      (alu_out_tok),
        .out_valid      (alu_out_val),
        .out_ready      (in_readys[3]),
        .out_cap_sealed (alu_out_seal),
        .dbg_busy       (alu_busy),
        .dbg_stale_rej  (alu_stale_rej),
        .dbg_inv_cnt    (dbg_inv_cnt),
        .dbg_cancel_cnt (dbg_cancel_cnt)
    );

    // 4. Reactive Branch PE (0x2000): true -> ReactiveMemory(0x3000:1), false -> SINK:2
    wire        br_busy;
    wire [15:0] br_stale_rej;
    pe_reactive_branch #(
        .PE_ID           (`PE_ID_RBRANCH0),
        .TRUE_DEST       (`PE_ID_RMEM0),
        .TRUE_PORT       (8'd1),
        .FALSE_DEST      (`PE_SINK),
        .FALSE_PORT      (8'd2),
        .HOLD_UNTIL_PULL (1),
        .ENFORCE_CAP     (1)
    ) u_rbranch (
        .clk            (clk),
        .rst_n          (rst_n),
        .in_token       (rtr_out_tok),
        .in_valid       (rtr_out_valids[4]),
        .in_ready       (br_in_rdy),
        .in_cap_sealed  (rtr_out_seal),
        .out_token      (br_out_tok),
        .out_valid      (br_out_val),
        .out_ready      (in_readys[4]),
        .out_cap_sealed (br_out_seal),
        .dbg_busy       (br_busy),
        .dbg_retracts   (dbg_branch_retracts),
        .dbg_stale_rej  (br_stale_rej)
    );

    // 5. Reactive Memory PE with 1-Entry Speculative Store Buffer (0x3000)
    wire mem_busy;
    pe_reactive_mem_sb #(
        .PE_ID       (`PE_ID_RMEM0),
        .OUT_DEST    (`PE_SINK),
        .OUT_PORT    (8'd1),
        .HAS_UP1_ACK (1),
        .UP1_DEST    (`PE_ID_RBRANCH0),
        .UP1_PORT    (8'd128),
        .ENFORCE_CAP (1)
    ) u_rmem (
        .clk            (clk),
        .rst_n          (rst_n),
        .in_token       (rtr_out_tok),
        .in_valid       (rtr_out_valids[5]),
        .in_ready       (mem_in_rdy),
        .in_cap_sealed  (rtr_out_seal),
        .out_token      (mem_out_tok),
        .out_valid      (mem_out_val),
        .out_ready      (in_readys[5]),
        .out_cap_sealed (mem_out_seal),
        .dbg_busy       (mem_busy),
        .dbg_commits    (dbg_sb_commits),
        .dbg_rollbacks  (dbg_sb_rollbacks)
    );

    assign dbg_busy      = rtr_busy || cap_busy || wait_busy || alu_busy || br_busy || mem_busy;
    assign dbg_stale_rej = alu_stale_rej + br_stale_rej;

endmodule
