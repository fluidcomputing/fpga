// Canonical 256-Bit FLUID Autonomous Boot PE (pe_boot, PE_ID = 0xA000)
//
// Zero-BSRAM, 100% canonical 256-bit FLUID self-boot PE!
//
// Autonomous Power-On Sequence (when AUTO_BOOT=1 & calib_done asserts):
//   1. Dispatch canonical 256-bit token -> PE_SD_IO (0xC100, port=0, lba=0) to probe "FLUIDGR1"
//   2. Receive parsed graph descriptor token from PE_SD_IO:
//        weights_lba, weights_beats, expected_lfsr8, n_edges, pid1_bound[23:8]
//   3. Dispatch 3 canonical 256-bit tokens -> PE_CAPMINT (0xB000, ports 0/1/2)
//      to mint a hardware-sealed PID 1 [0, pid1_bound) R|W|X capability (with 16b LFSR nonce!)
//   4. Receive hardware-sealed TTYPE_CAP_RESP token from PE_CAPMINT
//   5. Dispatch canonical 256-bit DMA token -> PE_SD_IO (0xC100, port=1) carrying the sealed cap
//      (PE_SD_IO enforces fluid_cap_check, streams weights into DDR3, verifies FLSMOLN4 + LFSR-8!)
//   6. Receive DMA completion token from PE_SD_IO, latch boot telemetry, emit PE_SINK token!
//
// Host-Triggered Mode (incoming 256-bit token destined to PE_ID_BOOT = 0xA000):
//   - port 0: full boot (probe -> mint -> DMA)
//   - port 1: capability-preserving reload (probe -> DMA using caller's EXACT capability token,
//             so PE_SD_IO enforces the caller's rights/bounds/seal without re-minting!)

`include "tensor_defs.vh"
`include "pe_interface.vh"

module pe_boot #(
    parameter [15:0]  PE_ID     = `PE_ID_BOOT,
    parameter integer AUTO_BOOT = 1
)(
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    calib_done,

    // Canonical 256-bit FLUID token input (from Host, PE_SD_IO, or PE_CAPMINT)
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,
    input  wire                    in_cap_sealed,

    // Canonical 256-bit FLUID token output (to PE_SD_IO 0xC100, PE_CAPMINT 0xB000, or PE_SINK 0xFFFF)
    output wire [`TOKEN_WIDTH-1:0] out_token,
    output wire                    out_valid,
    input  wire                    out_ready,
    output wire                    out_cap_sealed,

    // Live boot observability & status (read by UART 0x07 status query)
    output reg                     boot_active,     // 1 while autonomous or host boot is running
    output reg                     expect_cap_resp, // 1 while waiting for PE_CAPMINT reply
    output reg                     skip_mint_out,   // 1 when host port=1 reload preserves caller's cap
    output reg                     out_host_sink_r, // 1-FF registered (S_EMIT_SINK && !is_auto_boot) for fast ctrl_out_v!
    output reg                     boot_done,
    output reg                     graph_valid,
    output reg  [7:0]              boot_status,     // 0=OK, 1=NOCARD, 2=INIT, 3=MAGIC, 4=READ, 5=CAP, 6=CRC, FF=pending
    output reg  [7:0]              boot_n_edges,
    output reg  [7:0]              boot_lfsr8,
    output reg  [22:0]             boot_beats
);

    localparam [3:0] S_WAIT_CAL   = 4'd0;
    localparam [3:0] S_IDLE       = 4'd1;
    localparam [3:0] S_SEND_PROBE = 4'd2;
    localparam [3:0] S_WAIT_PROBE = 4'd3;
    localparam [3:0] S_MINT_P0    = 4'd4;
    localparam [3:0] S_MINT_P1    = 4'd5;
    localparam [3:0] S_MINT_P2    = 4'd6;
    localparam [3:0] S_WAIT_MINT  = 4'd7;
    localparam [3:0] S_SEND_DMA   = 4'd8;
    localparam [3:0] S_WAIT_DMA   = 4'd9;
    localparam [3:0] S_EMIT_SINK  = 4'd10;

    reg [3:0]   state;
    reg         is_auto_boot;
    reg [7:0]   req_id_r;
    reg         cap_sealed_r;

    // Parsed FLUIDGR1 fields (boot_beats & boot_lfsr8 reused across probe -> DMA -> report!)
    reg [15:0]  w_lba_r;
    reg [15:0]  pid1_bound_hi_r;
    reg         out_is_err_r;

    // Outgoing canonical 256-bit token mux
    reg [15:0]  o_dest;
    reg [7:0]   o_port;
    reg [7:0]   o_type;
    reg [7:0]   o_flags;
    reg [15:0]  o_seq;
    reg [63:0]  o_val;
    reg         o_valid;
    reg         o_sealed;

    always @(*) begin
        o_dest   = `PE_SINK;
        o_port   = 8'd0;
        o_type   = `TTYPE_UINT64;
        o_flags  = 8'd0;
        o_seq    = 16'd0;
        o_val    = 64'd0;
        o_valid  = 1'b0;
        o_sealed = 1'b0;

        case (state)
            S_SEND_PROBE: begin
                o_valid = 1'b1;
                o_dest  = `PE_ID_SD_IO;
                o_port  = 8'd0;          // SD_OP_PROBE_GRAPH
                o_flags = 8'h80;         // bit 7 = reply to PE_ID_BOOT
                o_val   = 64'd0;         // start_lba = 0 (FLUIDGR1 sector)
            end
            S_MINT_P0: begin
                o_valid = 1'b1;
                o_dest  = `PE_ID_CAPMINT;
                o_port  = 8'd0;          // base = 0
                o_val   = 64'd0;
            end
            S_MINT_P1: begin
                o_valid = 1'b1;
                o_dest  = `PE_ID_CAPMINT;
                o_port  = 8'd1;          // bound = pid1_bound (from FLUIDGR1!)
                o_val   = {40'd0, pid1_bound_hi_r, 8'd0};
            end
            S_MINT_P2: begin
                o_valid = 1'b1;
                o_dest  = `PE_ID_CAPMINT;
                o_port  = 8'd2;          // rights = R|W|X (0x07)
                o_val   = 64'd7;
            end
            S_SEND_DMA: begin
                o_valid  = 1'b1;
                o_dest   = `PE_ID_SD_IO;
                o_port   = 8'd1;         // SD_OP_STREAM_DDR (capability-enforced!)
                o_flags  = 8'h80;        // bit 7 = reply to PE_ID_BOOT
                o_seq    = 16'd0;        // ddr_base = 0
                o_val    = {6'd0, 1'b1, 1'b1, boot_lfsr8, 1'b0, boot_beats, 8'd0, w_lba_r};
                o_sealed = cap_sealed_r;
            end
            S_EMIT_SINK: begin
                o_valid  = 1'b1;
                o_dest   = `PE_SINK;
                o_port   = 8'd0;
                o_type   = out_is_err_r ? `TTYPE_ERROR : `TTYPE_UINT64;
                o_flags  = {6'd0, is_auto_boot, graph_valid};
                o_seq    = {8'd0, boot_n_edges};
                o_val    = out_is_err_r ? {56'd0, boot_status} :
                           {16'd0, boot_lfsr8, 16'd0, 1'b0, boot_beats};
                o_sealed = cap_sealed_r;
            end
            default: ;
        endcase
    end

    assign in_ready       = (state == S_IDLE) || (state == S_WAIT_PROBE) ||
                            (state == S_WAIT_MINT) || (state == S_WAIT_DMA);
    assign out_valid      = o_valid;
    assign out_cap_sealed = o_sealed;
    assign out_token      = {
        o_dest,                 // [255:240]
        o_port,                 // [239:232]
        o_type,                 // [231:224]
        req_id_r,               // [223:216]
        o_flags,                // [215:208]
        o_seq,                  // [207:192]
        o_val,                  // [191:128]
        128'd0                  // [127:0] (zero-copy cap tail stitched from PE_CAPMINT/Host at fabric boundary!)
    };

    // Parsed FLUIDGR1 descriptor storage (fallback defaults on !graph_valid -> saves 71 mux LUTs in u_sd_io!)
    always @(posedge clk) begin
        if (state == S_WAIT_PROBE && in_valid && (`GET_TYPE(in_token) != `TTYPE_ERROR)) begin
            w_lba_r         <= in_token[`TOKEN_FLAGS_LO] ? in_token[`TOKEN_VALUE_LO + 39 : `TOKEN_VALUE_LO + 24] : 16'd2048;
            pid1_bound_hi_r <= in_token[`TOKEN_FLAGS_LO] ? `GET_SEQ_ID(in_token) : 16'h4AD4;
        end
    end

    wire in_is_err = (`GET_TYPE(in_token) == `TTYPE_ERROR);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= (AUTO_BOOT != 0) ? S_WAIT_CAL : S_IDLE;
            is_auto_boot    <= 1'b0;
            skip_mint_out   <= 1'b0;
            req_id_r        <= 8'hB0;
            cap_sealed_r    <= 1'b0;
            boot_active     <= 1'b0;
            expect_cap_resp <= 1'b0;
            out_host_sink_r <= 1'b0;
            boot_done       <= 1'b0;
            graph_valid     <= 1'b0;
            boot_status     <= 8'hFF;
            boot_n_edges    <= 8'd0;
            boot_lfsr8      <= 8'd0;
            boot_beats      <= 23'd0;
            out_is_err_r    <= 1'b0;
        end else begin
            case (state)
                S_WAIT_CAL: begin
                    if (calib_done) begin
                        is_auto_boot   <= 1'b1;
                        skip_mint_out  <= 1'b0;
                        req_id_r       <= 8'hB0;
                        boot_active    <= 1'b1;
                        boot_done      <= 1'b0;
                        boot_status    <= 8'hFF;
                        boot_beats     <= 23'd0;
                        boot_lfsr8     <= 8'd0;
                        state          <= S_SEND_PROBE;
                    end
                end

                S_IDLE: begin
                    boot_active     <= 1'b0;
                    expect_cap_resp <= 1'b0;
                    if (in_valid) begin
                        is_auto_boot   <= 1'b0;
                        skip_mint_out  <= (`GET_PORT(in_token) == 8'd1);
                        req_id_r       <= `GET_REQ_ID(in_token);
                        cap_sealed_r   <= in_cap_sealed;
                        boot_active    <= 1'b1;
                        boot_done      <= 1'b0;
                        boot_status    <= 8'hFF;
                        boot_beats     <= 23'd0;
                        boot_lfsr8     <= 8'd0;
                        state          <= S_SEND_PROBE;
                    end
                end

                S_SEND_PROBE: begin
                    if (out_ready)
                        state <= S_WAIT_PROBE;
                end

                S_WAIT_PROBE: begin
                    if (in_valid) begin
                        if (in_is_err) begin
                            graph_valid     <= 1'b0;
                            boot_n_edges    <= 8'd0;
                            boot_status     <= in_token[`TOKEN_VALUE_LO + 7 : `TOKEN_VALUE_LO];
                            out_is_err_r    <= 1'b1;
                            out_host_sink_r <= !is_auto_boot;
                            state           <= S_EMIT_SINK;
                        end else if (!in_token[`TOKEN_FLAGS_LO]) begin
                            // Missing or corrupt FLUIDGR1 header / failed IEEE CRC-32: abort boot (never skip verification!)
                            graph_valid     <= 1'b0;
                            boot_n_edges    <= 8'd0;
                            boot_beats      <= 23'd0;
                            boot_lfsr8      <= 8'd0;
                            boot_status     <= {1'b1, 3'd0, `SD_STAT_CRC};
                            out_is_err_r    <= 1'b1;
                            out_host_sink_r <= !is_auto_boot;
                            state           <= S_EMIT_SINK;
                        end else begin
                            graph_valid  <= 1'b1;
                            boot_beats   <= in_token[`TOKEN_VALUE_LO + 22 : `TOKEN_VALUE_LO +  0];
                            boot_lfsr8   <= in_token[`TOKEN_VALUE_LO + 47 : `TOKEN_VALUE_LO + 40];
                            boot_n_edges <= in_token[`TOKEN_VALUE_LO + 55 : `TOKEN_VALUE_LO + 48];
                            if (skip_mint_out) begin
                                state <= S_SEND_DMA;
                            end else begin
                                expect_cap_resp <= 1'b1;
                                state           <= S_MINT_P0;
                            end
                        end
                    end
                end

                S_MINT_P0: if (out_ready) state <= S_MINT_P1;
                S_MINT_P1: if (out_ready) state <= S_MINT_P2;
                S_MINT_P2: if (out_ready) state <= S_WAIT_MINT;

                S_WAIT_MINT: begin
                    if (in_valid) begin
                        expect_cap_resp <= 1'b0;
                        if (`GET_TYPE(in_token) == `TTYPE_CAP_RESP) begin
                            cap_sealed_r <= in_cap_sealed;
                            state        <= S_SEND_DMA;
                        end else begin
                            boot_status     <= {4'd0, `SD_STAT_CAP};
                            out_is_err_r    <= 1'b1;
                            out_host_sink_r <= !is_auto_boot;
                            state           <= S_EMIT_SINK;
                        end
                    end
                end

                S_SEND_DMA: begin
                    if (out_ready)
                        state <= S_WAIT_DMA;
                end

                S_WAIT_DMA: begin
                    if (in_valid) begin
                        if (in_is_err) begin
                            // Preserve exact 8-bit code: 0x01/0x02/0x03/0x0C (FLUID cap err) or 0x81..0x86 (SD hw err)
                            boot_status  <= in_token[`TOKEN_VALUE_LO + 7 : `TOKEN_VALUE_LO];
                            boot_beats   <= 23'd0;
                            boot_lfsr8   <= 8'd0;
                            out_is_err_r <= 1'b1;
                        end else begin
                            boot_beats   <= in_token[`TOKEN_VALUE_LO + 22 : `TOKEN_VALUE_LO +  0];
                            boot_lfsr8   <= in_token[`TOKEN_VALUE_LO + 47 : `TOKEN_VALUE_LO + 40];
                            boot_status  <= 8'd0;
                            out_is_err_r <= 1'b0;
                        end
                        out_host_sink_r <= !is_auto_boot;
                        state <= S_EMIT_SINK;
                    end
                end

                S_EMIT_SINK: begin
                    // Autonomous power-on boot completes silently (still pulses 1 hop); host boot waits for out_ready!
                    if (is_auto_boot || out_ready) begin
                        boot_active     <= 1'b0;
                        boot_done       <= 1'b1;
                        out_host_sink_r <= 1'b0;
                        state           <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
