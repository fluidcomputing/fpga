// Canonical 256-Bit FLUID Storage I/O PE (pe_sd_io, PE_ID = 0xC100)
//
// Zero-BSRAM, zero-h_cap_tail, hardware-capability-enforced MicroSD (SDHC/SDXC/SDSC) SPI I/O PE.
//
// 2-Cycle Zero-Copy Capability Check (S_IDLE -> S_CAP_CHK):
//   - On incoming token (`in_valid==1` in `S_IDLE`), `in_ready` stays 0 for 1 settle cycle while
//     the upstream sender (PE_BOOT or Host) holds `in_token` and `in_cap_sealed` static.
//   - On `S_CAP_CHK`, `in_ready==1` accepts the token and samples `fluid_cap_check` (u_cap)
//     after 2 full clock cycles — ZERO 128-bit `h_cap_tail` register duplication!

`include "tensor_defs.vh"
`include "pe_interface.vh"

module pe_sd_io #(
    parameter [15:0]  PE_ID         = `PE_ID_SD_IO,
    parameter integer ENFORCE_CAP   = 1,
    parameter integer EXT_CAP       = 0,
    parameter integer INIT_HALF_DIV = 128,
    parameter integer FAST_HALF_DIV = 2
)(
    input  wire                    clk,
    input  wire                    rst_n,

    // Canonical 256-bit FLUID token input
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,
    input  wire                    in_cap_sealed,

    // Canonical 256-bit FLUID token output (to PE_BOOT 0xA000 or PE_SINK 0xFFFF)
    output wire [`TOKEN_WIDTH-1:0] out_token,
    output wire                    out_valid,
    input  wire                    out_ready,

    // Optional external DDR3-write fluid_cap_check access (used only when EXT_CAP != 0)
    input  wire [127:0]            ext_cap_tail,
    input  wire                    ext_cap_sealed,
    input  wire [23:0]             ext_chk_base,
    input  wire [23:0]             ext_chk_len,
    output wire                    ext_cap_ok,
    output wire [3:0]              ext_cap_err,

    // Capability-gated single-beat DDR3 write interface (shared host/SD bridge port)
    output reg                     ddr_wr_valid,
    output reg  [22:0]             ddr_wr_beat,
    output wire [127:0]            ddr_wr_data,
    output wire                    ddr_wr_cap_ok,
    input  wire                    ddr_wr_ready,

    // Physical MicroSD SPI pins
    output wire                    sd_clk,
    output wire                    sd_mosi,
    input  wire                    sd_miso,
    output wire                    sd_cs_n,

    // Observability
    output wire                    dbg_busy,
    output wire                    dbg_cap_err,
    output wire                    dbg_card_sdhc
);

    wire rst = !rst_n;

    localparam [2:0] S_IDLE      = 3'd0;
    localparam [2:0] S_CAP_CHK   = 3'd1; // Cycle 3: accept token & branch on registered cap_ok_r!
    localparam [2:0] S_SD_INIT   = 3'd2;
    localparam [2:0] S_PROBE_RUN = 3'd3;
    localparam [2:0] S_DMA_RUN   = 3'd4;
    localparam [2:0] S_DMA_FLUSH = 3'd5;
    localparam [2:0] S_EMIT      = 3'd6;
    localparam [2:0] S_CAP_WAIT  = 3'd7; // Cycle 2: latch settled fluid_cap_check into cap_ok_r!

    reg [2:0]   state;
    reg         cap_ok_r;
    reg [3:0]   cap_err_r;
    reg         op_is_dma;       // 0 = port 0 (FLUIDGR1 probe), 1 = port 1 (capability-gated DMA)
    reg         reply_to_boot;   // 1 = dest PE_ID_BOOT, 0 = dest PE_SINK
    reg [7:0]   h_req_id;
    reg [15:0]  req_lba;
    reg [7:0]   req_exp_lfsr8;
    reg         req_chk_magic;
    reg         req_chk_lfsr;

    // Separate CE-only FLUIDGR1 probe registers (zero mux LUTs!)
    reg         probe_valid;
    reg [8:0]   probe_idx;
    reg [15:0]  g_w_lba;
    reg [22:0]  g_w_beats;
    reg [7:0]   g_exp_lfsr8;
    reg [15:0]  g_pid1_bound_hi;
    reg [7:0]   g_n_edges;
    reg [31:0]  g_exp_crc32;

    // 1-bit-per-cycle IEEE 802.3 CRC-32 (poly 0xEDB88320, init 0xFFFFFFFF, residue 0xDEBB20E3)
    // Verifies BOTH LBA-0 FLUIDGR1 header (all 512 B -> residue 0xDEBB20E3) AND full weight payload [80..83]!
    reg [31:0]  crc32_r;
    reg [3:0]   crc32_cnt;
    wire [31:0] crc32_fin    = ~crc32_r;
    wire        dma_crc_bad  = req_chk_lfsr && ((lfsr8 != req_exp_lfsr8) || ((g_exp_crc32 != 32'd0) && (crc32_fin != g_exp_crc32)));

    // DMA streaming state (at_beat0 tracks Beat 0 for "FLSMOLN4" magic check; probe_idx[3:0] reused as byte_idx!)
    reg [127:0] beat_sh;
    reg         at_beat0;
    reg [22:0]  rem_beats;
    reg [7:0]   lfsr8;
    reg         dma_magic_bad;
    reg         dma_cap_ok_r;

    // Output token registers (bit 7 = 1 for SD hw err 0x81..0x86, 0 for canonical FLUID cap err 0x01/0x02/0x03/0x0C)
    reg         out_is_err_r;
    reg         out_err_sd_r;
    reg [3:0]   out_err_r;
    reg         out_valid_r;
    reg         cap_err_sticky;

    // Low-level zero-BSRAM MicroSD SPI streamer
    reg         sd_init_start;
    reg         sd_read_start;
    reg         sd_read_stop;
    wire        sd_byte_valid;
    wire [7:0]  sd_byte_data;
    wire        sd_busy;
    wire        sd_done;
    wire        sd_card_ready;
    wire        sd_card_sdhc;
    wire [2:0]  sd_err_code;

    sd_ddr_loader #(
        .INIT_HALF_DIV(INIT_HALF_DIV),
        .FAST_HALF_DIV(FAST_HALF_DIV)
    ) u_sd (
        .clk        (clk),
        .rst        (rst),
        .init_start (sd_init_start),
        .read_start (sd_read_start),
        .read_stop  (sd_read_stop),
        .start_lba  ({8'd0, req_lba}),
        .byte_valid (sd_byte_valid),
        .byte_data  (sd_byte_data),
        .busy       (sd_busy),
        .done       (sd_done),
        .card_ready (sd_card_ready),
        .card_sdhc  (sd_card_sdhc),
        .err_code   (sd_err_code),
        .sd_clk     (sd_clk),
        .sd_mosi    (sd_mosi),
        .sd_miso    (sd_miso),
        .sd_cs_n    (sd_cs_n)
    );

    // Zero-copy 2-cycle settled fluid_cap_check directly on held incoming token!
    // When req_beats==0, checks full SmolLM2-135M image length (4,473,648 beats).
    wire        in_req_auto  = (in_token[`TOKEN_VALUE_LO + 47 : `TOKEN_VALUE_LO + 24] == 24'd0);
    wire [23:0] in_chk_len   = in_req_auto ? 24'd4473648 : in_token[`TOKEN_VALUE_LO + 47 : `TOKEN_VALUE_LO + 24];
    wire [23:0] in_chk_base  = {`GET_SEQ_ID(in_token), 8'd0};
    wire        use_sd_cap   = (EXT_CAP == 0) || (state == S_CAP_WAIT) || (state == S_CAP_CHK);
    wire [127:0] cap_in_tail = use_sd_cap ? in_token[127:0] : ext_cap_tail;
    wire         cap_in_seal = use_sd_cap ? in_cap_sealed   : ext_cap_sealed;
    wire [23:0]  cap_in_base = use_sd_cap ? in_chk_base     : ext_chk_base;
    wire [23:0]  cap_in_len  = use_sd_cap ? in_chk_len      : ext_chk_len;

    wire        cap_ok_w;
    wire [63:0] cap_err_w;
    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .ADDR_W(24), .FAST_CSA(0)) u_cap (
        .tok         ({128'd0, cap_in_tail}),
        .cap_sealed  (cap_in_seal),
        .req_rights  (`CAP_RIGHT_WRITE),
        .check_bounds(1'b1),
        .req_base    ({8'd0, cap_in_base}),
        .req_len     ({8'd0, cap_in_len}),
        .cap_ok      (cap_ok_w),
        .err_code    (cap_err_w)
    );
    assign ext_cap_ok  = cap_ok_w;
    assign ext_cap_err = cap_err_w[3:0];

    // Unified 16-entry magic ROM ("FLUIDGR1" for probe, "FLSMOLN4" for DMA -> 8 LUT4s!)
    reg [7:0] exp_magic_byte;
    always @(*) begin
        case ({op_is_dma, probe_idx[2:0]})
            4'h0: exp_magic_byte = 8'h46; // 'F'
            4'h1: exp_magic_byte = 8'h4C; // 'L'
            4'h2: exp_magic_byte = 8'h55; // 'U'
            4'h3: exp_magic_byte = 8'h49; // 'I'
            4'h4: exp_magic_byte = 8'h44; // 'D'
            4'h5: exp_magic_byte = 8'h47; // 'G'
            4'h6: exp_magic_byte = 8'h52; // 'R'
            4'h7: exp_magic_byte = 8'h31; // '1'
            4'h8: exp_magic_byte = 8'h46; // 'F'
            4'h9: exp_magic_byte = 8'h4C; // 'L'
            4'hA: exp_magic_byte = 8'h53; // 'S'
            4'hB: exp_magic_byte = 8'h4D; // 'M'
            4'hC: exp_magic_byte = 8'h4F; // 'O'
            4'hD: exp_magic_byte = 8'h4C; // 'L'
            4'hE: exp_magic_byte = 8'h4E; // 'N'
            4'hF: exp_magic_byte = 8'h34; // '4'
        endcase
    end

    // Single-LUT4 merged PROBE/DMA/ERR payload (folds op_is_dma & out_is_err_r into 1 LUT level -> -45 LUTs!)
    wire [55:0] dma_val_w = {8'd0, lfsr8, 7'd0, sd_card_sdhc, 8'd0, 1'b0, ddr_wr_beat};
    wire [55:0] prb_val_w = {g_n_edges, g_exp_lfsr8, g_w_lba, 1'b0, g_w_beats};
    wire [55:0] out_lo56  = out_is_err_r ? {48'd0, out_err_sd_r, 3'd0, out_err_r} :
                            op_is_dma    ? dma_val_w : prb_val_w;
    wire [63:0] out_val_w = {8'd0, out_lo56};
    wire [15:0] out_seq_w    = (out_is_err_r || op_is_dma) ? 16'd0 : g_pid1_bound_hi;
    wire [7:0]  out_flags_w  = {reply_to_boot, 6'd0, (!out_is_err_r && !op_is_dma && probe_valid)};

    assign in_ready      = (state == S_CAP_CHK);
    assign out_valid     = out_valid_r;
    assign out_token     = {
        reply_to_boot ? `PE_ID_BOOT : `PE_SINK,            // [255:240]
        8'd0,                                              // [239:232]
        out_is_err_r ? `TTYPE_ERROR : `TTYPE_UINT64,       // [231:224]
        h_req_id,                                          // [223:216]
        out_flags_w,                                       // [215:208]
        out_seq_w,                                         // [207:192]
        out_val_w,                                         // [191:128]
        128'd0                                             // [127:0]
    };
    assign ddr_wr_data   = beat_sh;
    assign ddr_wr_cap_ok = dma_cap_ok_r;
    assign dbg_busy      = (state != S_IDLE);
    assign dbg_cap_err   = cap_err_sticky;
    assign dbg_card_sdhc = sd_card_sdhc;

    // Dedicated no-async-reset datapath & counters (-75 async-reset loads -> tighter CLS packing!)
    always @(posedge clk) begin
        if (ddr_wr_valid && ddr_wr_ready)
            ddr_wr_beat <= ddr_wr_beat + 23'd1;

        if (state == S_CAP_WAIT) begin
            cap_ok_r  <= cap_ok_w;
            cap_err_r <= cap_err_w[3:0];
        end
        if (state == S_CAP_CHK) begin
            h_req_id      <= `GET_REQ_ID(in_token);
            req_lba       <= in_token[`TOKEN_VALUE_LO + 15 : `TOKEN_VALUE_LO +  0];
            req_exp_lfsr8 <= in_token[`TOKEN_VALUE_LO + 55 : `TOKEN_VALUE_LO + 48];
            req_chk_magic <= in_token[`TOKEN_VALUE_LO + 56];
            req_chk_lfsr  <= in_token[`TOKEN_VALUE_LO + 57];
            rem_beats     <= in_chk_len[22:0];
            probe_idx     <= 9'd0;
            crc32_r       <= 32'hFFFF_FFFF;
            crc32_cnt     <= 4'd0;
            if (`GET_PORT(in_token) == 8'd1) begin
                if (!cap_ok_r) begin
                    out_err_r <= cap_err_r;
                end else begin
                    ddr_wr_beat <= {`GET_SEQ_ID(in_token), 8'd0};
                    lfsr8       <= 8'd0;
                end
            end else begin
                g_exp_crc32 <= 32'd0;
            end
        end else if (crc32_cnt != 4'd0) begin
            crc32_r   <= crc32_r[0] ? ({1'b0, crc32_r[31:1]} ^ 32'hEDB8_8320) : {1'b0, crc32_r[31:1]};
            crc32_cnt <= crc32_cnt - 4'd1;
        end else if ((state == S_PROBE_RUN && sd_byte_valid && !sd_read_stop) ||
                     (state == S_DMA_RUN   && sd_byte_valid && !dma_magic_bad && !sd_read_stop)) begin
            crc32_r   <= {crc32_r[31:8], crc32_r[7:0] ^ sd_byte_data};
            crc32_cnt <= 4'd8;
        end

        if (state == S_SD_INIT && sd_done && sd_err_code != 3'd0)
            out_err_r <= {1'b0, sd_err_code};

        // 2x64-bit split shift (<=64 FF loads per CE -> prevents Gowin stealing a PRIMARY clock tree!)
        if (state == S_DMA_RUN && sd_byte_valid && !dma_magic_bad && !sd_read_stop && !probe_idx[3]) begin
            beat_sh[ 63: 0] <= {sd_byte_data, beat_sh[ 63: 8]};
        end
        if (state == S_DMA_RUN && sd_byte_valid && !dma_magic_bad && !sd_read_stop &&  probe_idx[3]) begin
            beat_sh[127:64] <= {sd_byte_data, beat_sh[127:72]};
        end

        if (state == S_PROBE_RUN) begin
            if (sd_byte_valid && !sd_read_stop) begin
                if (probe_idx != 9'd511) probe_idx <= probe_idx + 9'd1;
                if (probe_valid) begin
                    case (probe_idx)
                        9'd40: g_w_lba[7:0]          <= sd_byte_data;
                        9'd41: g_w_lba[15:8]         <= sd_byte_data;
                        9'd44: g_w_beats[7:0]        <= sd_byte_data;
                        9'd45: g_w_beats[15:8]       <= sd_byte_data;
                        9'd46: g_w_beats[22:16]      <= sd_byte_data[6:0];
                        9'd48: g_exp_lfsr8           <= sd_byte_data;
                        9'd57: g_pid1_bound_hi[7:0]  <= sd_byte_data;
                        9'd58: g_pid1_bound_hi[15:8] <= sd_byte_data;
                        9'd72: g_n_edges             <= sd_byte_data;
                        9'd80: g_exp_crc32[7:0]      <= sd_byte_data;
                        9'd81: g_exp_crc32[15:8]     <= sd_byte_data;
                        9'd82: g_exp_crc32[23:16]    <= sd_byte_data;
                        9'd83: g_exp_crc32[31:24]    <= sd_byte_data;
                        default: ;
                    endcase
                end
            end
            if (sd_done) out_err_r <= {1'b0, sd_err_code};
        end

        if (state == S_DMA_RUN && sd_byte_valid && !dma_magic_bad && !sd_read_stop) begin
            lfsr8 <= ({lfsr8[6:0], 1'b0} ^ (lfsr8[7] ? 8'h1D : 8'h00)) ^ sd_byte_data;
            if (probe_idx[3:0] == 4'd15) begin
                probe_idx <= 9'd0;
                rem_beats <= rem_beats - 23'd1;
            end else begin
                probe_idx <= {5'd0, probe_idx[3:0] + 4'd1};
            end
        end

        if (state == S_DMA_FLUSH && !ddr_wr_valid && (crc32_cnt == 4'd0)) begin
            if (dma_magic_bad)
                out_err_r <= `SD_STAT_MAGIC;
            else if (sd_err_code != 3'd0)
                out_err_r <= {1'b0, sd_err_code};
            else if (dma_crc_bad)
                out_err_r <= `SD_STAT_CRC;
            else
                out_err_r <= 4'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= S_IDLE;
            op_is_dma      <= 1'b0;
            reply_to_boot  <= 1'b0;
            probe_valid    <= 1'b0;
            at_beat0       <= 1'b1;
            dma_magic_bad  <= 1'b0;
            dma_cap_ok_r   <= 1'b0;
            ddr_wr_valid   <= 1'b0;
            sd_init_start  <= 1'b0;
            sd_read_start  <= 1'b0;
            sd_read_stop   <= 1'b0;
            out_is_err_r   <= 1'b0;
            out_err_sd_r   <= 1'b0;
            out_valid_r    <= 1'b0;
            cap_err_sticky <= 1'b0;
        end else begin
            sd_init_start <= 1'b0;
            sd_read_start <= 1'b0;
            if (ddr_wr_valid && ddr_wr_ready)
                ddr_wr_valid <= 1'b0;

            case (state)
                S_IDLE: begin
                    out_valid_r  <= 1'b0;
                    sd_read_stop <= 1'b0;
                    dma_cap_ok_r <= 1'b0;
                    if (in_valid)
                        state <= S_CAP_WAIT;
                end

                S_CAP_WAIT: begin
                    state <= S_CAP_CHK;
                end

                S_CAP_CHK: begin
                    op_is_dma     <= (`GET_PORT(in_token) == 8'd1);
                    reply_to_boot <= in_token[`TOKEN_FLAGS_LO + 7];
                    if (`GET_PORT(in_token) == 8'd1) begin
                        if (!cap_ok_r) begin
                            cap_err_sticky <= 1'b1;
                            dma_cap_ok_r   <= 1'b0;
                            out_is_err_r   <= 1'b1;
                            out_err_sd_r   <= 1'b0;
                            state          <= S_EMIT;
                        end else begin
                            dma_cap_ok_r  <= 1'b1;
                            at_beat0      <= 1'b1;
                            dma_magic_bad <= 1'b0;
                            if (!sd_card_ready) begin
                                sd_init_start <= 1'b1;
                                state         <= S_SD_INIT;
                            end else begin
                                sd_read_start <= 1'b1;
                                state         <= S_DMA_RUN;
                            end
                        end
                    end else begin
                        probe_valid <= 1'b1;
                        if (!sd_card_ready) begin
                            sd_init_start <= 1'b1;
                            state         <= S_SD_INIT;
                        end else begin
                            sd_read_start <= 1'b1;
                            state         <= S_PROBE_RUN;
                        end
                    end
                end

                S_SD_INIT: begin
                    if (sd_done) begin
                        if (sd_err_code != 3'd0) begin
                            out_is_err_r <= 1'b1;
                            out_err_sd_r <= 1'b1;
                            out_valid_r  <= 1'b1;
                            state        <= S_EMIT;
                        end else begin
                            sd_read_start <= 1'b1;
                            state         <= op_is_dma ? S_DMA_RUN : S_PROBE_RUN;
                        end
                    end
                end

                S_PROBE_RUN: begin
                    if (sd_byte_valid && !sd_read_stop) begin
                        if (probe_idx < 9'd8) begin
                            if (sd_byte_data != exp_magic_byte)
                                probe_valid <= 1'b0;
                        end else if (probe_idx == 9'd8) begin
                            if (sd_byte_data != 8'd1)
                                probe_valid <= 1'b0;
                        end else if ((probe_idx == 9'd42) || (probe_idx == 9'd43) ||
                                     (probe_idx == 9'd47) || (probe_idx == 9'd59)) begin
                            if (sd_byte_data != 8'd0)
                                probe_valid <= 1'b0;
                        end else if (probe_idx == 9'd511) begin
                            sd_read_stop <= 1'b1;
                        end
                    end
                    if (sd_done) begin
                        sd_read_stop <= 1'b0;
                        if (crc32_r != 32'hDEBB_20E3)
                            probe_valid <= 1'b0;
                        out_is_err_r <= (sd_err_code != 3'd0);
                        out_err_sd_r <= (sd_err_code != 3'd0);
                        out_valid_r  <= 1'b1;
                        state        <= S_EMIT;
                    end
                end

                S_DMA_RUN: begin
                    if (sd_byte_valid && !dma_magic_bad && !sd_read_stop) begin
                        if (req_chk_magic && at_beat0 && !probe_idx[3]) begin
                            if (sd_byte_data != exp_magic_byte) begin
                                dma_magic_bad <= 1'b1;
                                sd_read_stop  <= 1'b1;
                            end
                        end

                        if (probe_idx[3:0] == 4'd15) begin
                            at_beat0 <= 1'b0;
                            if (ddr_wr_valid && !ddr_wr_ready) begin
                                dma_magic_bad <= 1'b1;
                                sd_read_stop  <= 1'b1;
                            end else begin
                                ddr_wr_valid <= 1'b1;
                                if (rem_beats == 23'd1)
                                    sd_read_stop <= 1'b1;
                            end
                        end
                    end

                    if (sd_done) begin
                        sd_read_stop <= 1'b0;
                        state        <= S_DMA_FLUSH;
                    end
                end

                S_DMA_FLUSH: begin
                    if (!ddr_wr_valid && (crc32_cnt == 4'd0)) begin
                        dma_cap_ok_r <= 1'b0;
                        if (dma_magic_bad || (sd_err_code != 3'd0) || dma_crc_bad) begin
                            out_is_err_r <= 1'b1;
                            out_err_sd_r <= 1'b1;
                        end else begin
                            out_is_err_r <= 1'b0;
                            out_err_sd_r <= 1'b0;
                        end
                        out_valid_r <= 1'b1;
                        state       <= S_EMIT;
                    end
                end

                S_EMIT: begin
                    if (!out_valid_r) begin
                        out_valid_r <= 1'b1;
                    end else if (out_ready) begin
                        out_valid_r <= 1'b0;
                        state       <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
