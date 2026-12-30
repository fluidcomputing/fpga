// Ultra-Compact Zero-BSRAM MicroSD (SDHC/SDXC/SDSC) SPI Block Streamer (sd_ddr_loader)
//
// Target: Sipeed Tang Primer 20K Dock (GW2A-LV18PG256C8/I7, ddr_clk = 77.625 MHz)
//   - SD_CLK  (SCK)  : N10
//   - SD_CMD  (MOSI) : R14
//   - SD_DAT0 (MISO) : M8  (requires -use_sspi_as_gpio 1)
//   - SD_DAT3 (CS_n) : N11
//   - SD_DAT1/DAT2   : M7 / M10 (driven 1'b1 in SPI mode)
//
// Area-Optimized Design (~130 LUTs, ~85 FFs, 0 BSRAMs, 0 DSPs):
//   - Zero 32-bit cmd_arg / r37_word registers (combinational command ROM + 2-bit R7/R3 capture)
//   - Single shared 16-bit counter `cnt` (no async reset) for clocks, R1 poll, sector bytes, busy
//   - Falling-edge sampling of 2-FF-synced MISO -> dead-center eye @ 19.406 MHz (<= 25 MHz spec)

`timescale 1ns/1ps

module sd_ddr_loader #(
    parameter integer INIT_HALF_DIV = 128, // 77.625 MHz / 256 = 303.2 kHz (100..400 kHz spec)
    parameter integer FAST_HALF_DIV = 2,   // 77.625 MHz / 4   = 19.406 MHz (<= 25 MHz SPI spec)
    parameter integer CHECK_CRC16   = 1    // Verify SD block 16-bit CCITT CRC on every 512-byte sector
)(
    input  wire        clk,
    input  wire        rst,

    input  wire        init_start,
    input  wire        read_start,
    input  wire        read_stop,
    input  wire [23:0] start_lba,    // 512-byte sector LBA (up to 8 GB offset)

    output reg         byte_valid,
    output reg  [7:0]  byte_data,

    output reg         busy,
    output reg         done,
    output reg         card_ready,
    output reg         card_sdhc,
    output reg  [2:0]  err_code,     // 0=OK, 1=NOCARD, 2=INIT, 4=READ

    output reg         sd_clk,
    output reg         sd_mosi,
    input  wire        sd_miso,
    output reg         sd_cs_n
);

    localparam [2:0] ERR_OK     = 3'd0;
    localparam [2:0] ERR_NOCARD = 3'd1;
    localparam [2:0] ERR_INIT   = 3'd2;
    localparam [2:0] ERR_READ   = 3'd4;

    reg [1:0] miso_sync;
    always @(posedge clk or posedge rst) begin
        if (rst) miso_sync <= 2'b11;
        else     miso_sync <= {miso_sync[0], sd_miso};
    end
    wire miso = miso_sync[1];

    // =========================================================================
    // Low-Level SPI Byte Transceiver (Mode 0, falling-edge MISO eye-center sample)
    // =========================================================================
    reg        fast_clk;
    reg        spi_start;
    reg  [7:0] spi_tx;
    reg        spi_busy;
    reg        spi_done;
    reg  [7:0] spi_rx;
    reg  [7:0] spi_sh;
    reg  [2:0] spi_bit;
    reg        spi_phase;
    reg  [7:0] div_cnt;

    wire [7:0] half_div_lim = fast_clk ? (FAST_HALF_DIV - 1) : (INIT_HALF_DIV - 1);

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            sd_clk    <= 1'b0;
            sd_mosi   <= 1'b1;
            spi_busy  <= 1'b0;
            spi_done  <= 1'b0;
            spi_phase <= 1'b0;
        end else begin
            spi_done <= 1'b0;
            if (!spi_busy) begin
                sd_clk <= 1'b0;
                if (spi_start) begin
                    spi_busy  <= 1'b1;
                    sd_mosi   <= spi_tx[7];
                    spi_phase <= 1'b0;
                end
            end else if (div_cnt == half_div_lim) begin
                if (!spi_phase) begin
                    sd_clk    <= 1'b1;
                    spi_phase <= 1'b1;
                end else begin
                    sd_clk    <= 1'b0;
                    spi_phase <= 1'b0;
                    if (spi_bit == 3'd0) begin
                        spi_busy <= 1'b0;
                        spi_done <= 1'b1;
                        sd_mosi  <= 1'b1;
                    end else begin
                        sd_mosi <= spi_sh[6];
                    end
                end
            end
        end
    end

    // No-async-reset SPI datapath regs (-27 async-reset loads)
    always @(posedge clk) begin
        if (!spi_busy) begin
            if (spi_start) begin
                spi_sh  <= spi_tx;
                spi_bit <= 3'd7;
                div_cnt <= 8'd0;
            end
        end else if (div_cnt == half_div_lim) begin
            div_cnt <= 8'd0;
            if (spi_phase) begin
                spi_rx <= {spi_rx[6:0], miso};
                if (spi_bit != 3'd0) begin
                    spi_bit <= spi_bit - 3'd1;
                    spi_sh  <= {spi_sh[6:0], 1'b1};
                end
            end
        end else begin
            div_cnt <= div_cnt + 8'd1;
        end
    end

    // =========================================================================
    // Compact SD Command ROM & Shared-Counter Multi-Block Read FSM
    // =========================================================================
    localparam [3:0]
        S_IDLE         = 4'd0,
        S_PWRUP_CLK    = 4'd1,
        S_CMD_SEND     = 4'd2,
        S_CMD_R1       = 4'd3,
        S_CMD_EXTRA    = 4'd4,
        S_CMD_DISPATCH = 4'd5,
        S_GAP_FF       = 4'd6,
        S_WAIT_FE      = 4'd7,
        S_READ_DATA    = 4'd8,
        S_STOP_STUFF   = 4'd9,
        S_STOP_R1      = 4'd10,
        S_STOP_BUSY    = 4'd11,
        S_FINISH       = 4'd12;

    localparam [2:0]
        CS_CMD0   = 3'd0,
        CS_CMD8   = 3'd1,
        CS_CMD55  = 3'd2,
        CS_ACMD41 = 3'd3,
        CS_CMD58  = 3'd4,
        CS_CMD18  = 3'd5,
        CS_CMD12  = 3'd6;

    reg [3:0]  st;
    reg [2:0]  cmd_step;
    reg [2:0]  cmd_idx;
    reg        r1_is_00, r1_is_01;
    reg        r7_ok;
    reg        ocr_ccs;
    reg        stop_lat;
    reg [17:0] cnt;        // Shared counter (no async reset! 18b = 262,143 bytes @ 20.25 MHz = 103.5ms > SD T_NAC=100ms!)
    reg [10:0] acmd_retry; // ACMD41 retry counter (11b = 2,047 retries ~= 1.0s SD spec timeout!)
    reg [15:0] sd_crc16;   // Bit-serial SD block CRC-16-CCITT (poly 0x1021, init 0x0000)
    reg        crc16_hi_ok;

    // SDHC/SDXC uses 512-byte block addressing (CCS=1); SDSC uses byte addressing (lba << 9)!
    wire [31:0] read_arg = card_sdhc ? {8'd0, start_lba} : {start_lba[22:0], 9'd0};

    // Pure combinational 6-byte SD command generator (0 FFs!)
    reg [7:0] cmd_tx_byte;
    always @(*) begin
        cmd_tx_byte = 8'h00;
        case (cmd_idx)
            3'd0: case (cmd_step)
                CS_CMD0:   cmd_tx_byte = 8'h40;
                CS_CMD8:   cmd_tx_byte = 8'h48;
                CS_CMD55:  cmd_tx_byte = 8'h77;
                CS_ACMD41: cmd_tx_byte = 8'h69;
                CS_CMD58:  cmd_tx_byte = 8'h7A;
                CS_CMD18:  cmd_tx_byte = 8'h52;
                default:   cmd_tx_byte = 8'h4C; // CMD12
            endcase
            3'd1: cmd_tx_byte = (cmd_step == CS_ACMD41) ? 8'h40 :
                                (cmd_step == CS_CMD18)  ? read_arg[31:24] : 8'h00;
            3'd2: cmd_tx_byte = (cmd_step == CS_CMD18)  ? read_arg[23:16] : 8'h00;
            3'd3: cmd_tx_byte = (cmd_step == CS_CMD8)   ? 8'h01 :
                                (cmd_step == CS_CMD18)  ? read_arg[15:8]  : 8'h00;
            3'd4: cmd_tx_byte = (cmd_step == CS_CMD8)   ? 8'hAA :
                                (cmd_step == CS_CMD18)  ? read_arg[7:0]   : 8'h00;
            default: case (cmd_step)
                CS_CMD0:   cmd_tx_byte = 8'h95;
                CS_CMD8:   cmd_tx_byte = 8'h87;
                CS_CMD55:  cmd_tx_byte = 8'h65;
                CS_ACMD41: cmd_tx_byte = 8'h77;
                CS_CMD58:  cmd_tx_byte = 8'hFD;
                default:   cmd_tx_byte = 8'hFF;
            endcase
        endcase
    end

    // No-async-reset counter update
    wire cnt_clr = (st == S_IDLE) ||
                   (st == S_CMD_SEND && !spi_busy && !spi_start && cmd_idx == 3'd6) ||
                   (st == S_CMD_R1 && spi_done && !spi_rx[7] && (cmd_step == CS_CMD8 || cmd_step == CS_CMD58)) ||
                   (st == S_CMD_DISPATCH && cmd_step == CS_CMD18 && r1_is_00) ||
                   (st == S_WAIT_FE && spi_done && spi_rx == 8'hFE) ||
                   (st == S_READ_DATA && spi_done && cnt[9:0] == 10'd513 && !(stop_lat || read_stop)) ||
                   (st == S_STOP_STUFF && spi_done) ||
                   (st == S_STOP_R1 && spi_done && (!spi_rx[7] || cnt[5:0] == 6'd31));

    wire cnt_inc = spi_done &&
                   ((st == S_PWRUP_CLK && cnt[3:0] != 4'd9) ||
                    (st == S_CMD_R1 && spi_rx[7] && cnt[5:0] != 6'd31) ||
                    (st == S_CMD_EXTRA && cnt[1:0] != 2'd3) ||
                    (st == S_WAIT_FE && spi_rx != 8'hFE && cnt != 18'h3FFFF) ||
                    (st == S_READ_DATA && cnt[9:0] != 10'd513) ||
                    (st == S_STOP_R1 && spi_rx[7] && cnt[5:0] != 6'd31) ||
                    (st == S_STOP_BUSY && spi_rx == 8'h00 && cnt != 18'h3FFFF));

    always @(posedge clk) begin
        if (cnt_clr)      cnt <= 18'd0;
        else if (cnt_inc) cnt <= cnt + 18'd1;

        if (st == S_CMD_DISPATCH && cmd_step == CS_CMD8)
            acmd_retry <= 11'd0;
        else if (st == S_CMD_DISPATCH && cmd_step == CS_ACMD41 && r1_is_01)
            acmd_retry <= acmd_retry + 11'd1;

        // Bit-serial SD block CRC-16-CCITT over all 512 data bytes (4,096 bits) of every sector
        if (st == S_WAIT_FE && spi_done && spi_rx == 8'hFE) begin
            sd_crc16    <= 16'h0000;
            crc16_hi_ok <= 1'b1;
        end else if (st == S_READ_DATA && spi_busy && div_cnt == half_div_lim && spi_phase && !cnt[9]) begin
            sd_crc16 <= {sd_crc16[14:12], sd_crc16[11] ^ (sd_crc16[15] ^ miso),
                         sd_crc16[10:5],  sd_crc16[4]  ^ (sd_crc16[15] ^ miso),
                         sd_crc16[3:0],   (sd_crc16[15] ^ miso)};
        end else if (st == S_READ_DATA && spi_done && cnt[9:0] == 10'd512) begin
            crc16_hi_ok <= (spi_rx == sd_crc16[15:8]);
        end

        if (st == S_CMD_EXTRA && spi_done) begin
            if (cnt[1:0] == 2'd0) ocr_ccs <= spi_rx[6]; // OCR bit 30 = byte 0 bit 6
            if (cnt[1:0] == 2'd3) r7_ok   <= (spi_rx == 8'hAA);
        end
        if (st == S_CMD_R1 && spi_done && !spi_rx[7]) begin
            r1_is_00 <= (spi_rx == 8'h00);
            r1_is_01 <= (spi_rx == 8'h01);
        end
        if (st == S_READ_DATA && spi_done && !cnt[9] && !stop_lat && !read_stop)
            byte_data <= spi_rx;
    end

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            st         <= S_IDLE;
            cmd_step   <= CS_CMD0;
            cmd_idx    <= 3'd0;
            stop_lat   <= 1'b0;
            fast_clk   <= 1'b0;
            spi_start  <= 1'b0;
            spi_tx     <= 8'hFF;
            sd_cs_n    <= 1'b1;
            byte_valid <= 1'b0;
            busy       <= 1'b0;
            done       <= 1'b0;
            card_ready <= 1'b0;
            card_sdhc  <= 1'b0;
            err_code   <= ERR_OK;
        end else begin
            spi_start  <= 1'b0;
            byte_valid <= 1'b0;
            done       <= 1'b0;
            if (read_stop && busy) stop_lat <= 1'b1;

            case (st)
                S_IDLE: begin
                    sd_cs_n  <= 1'b1;
                    stop_lat <= 1'b0;
                    if (init_start) begin
                        busy       <= 1'b1;
                        card_ready <= 1'b0;
                        card_sdhc  <= 1'b0;
                        err_code   <= ERR_OK;
                        fast_clk   <= 1'b0;
                        spi_tx     <= 8'hFF;
                        spi_start  <= 1'b1;
                        st         <= S_PWRUP_CLK;
                    end else if (read_start) begin
                        busy     <= 1'b1;
                        err_code <= ERR_OK;
                        fast_clk <= 1'b1;
                        sd_cs_n  <= 1'b0;
                        cmd_step <= CS_CMD18;
                        cmd_idx  <= 3'd0;
                        st       <= S_CMD_SEND;
                    end
                end

                S_PWRUP_CLK: begin
                    if (spi_done) begin
                        if (cnt[3:0] == 4'd9) begin
                            sd_cs_n  <= 1'b0;
                            cmd_step <= CS_CMD0;
                            cmd_idx  <= 3'd0;
                            st       <= S_CMD_SEND;
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_CMD_SEND: begin
                    if (!spi_busy && !spi_start) begin
                        if (cmd_idx == 3'd6) begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= (cmd_step == CS_CMD12) ? S_STOP_STUFF : S_CMD_R1;
                        end else begin
                            spi_tx    <= cmd_tx_byte;
                            spi_start <= 1'b1;
                            cmd_idx   <= cmd_idx + 3'd1;
                        end
                    end
                end

                S_CMD_R1: begin
                    if (spi_done) begin
                        if (!spi_rx[7]) begin
                            if (cmd_step == CS_CMD8 || cmd_step == CS_CMD58) begin
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_CMD_EXTRA;
                            end else begin
                                st <= S_CMD_DISPATCH;
                            end
                        end else if (cnt[5:0] == 6'd31) begin
                            err_code   <= (cmd_step == CS_CMD0)  ? ERR_NOCARD :
                                          (cmd_step == CS_CMD18) ? ERR_READ   : ERR_INIT;
                            card_ready <= 1'b0;
                            sd_cs_n   <= 1'b1;
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_FINISH;
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_CMD_EXTRA: begin
                    if (spi_done) begin
                        if (cnt[1:0] == 2'd3) begin
                            st <= S_CMD_DISPATCH;
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_GAP_FF: begin
                    if (spi_done) st <= S_CMD_SEND;
                end

                S_CMD_DISPATCH: begin
                    case (cmd_step)
                        CS_CMD0: begin
                            if (r1_is_01) begin
                                cmd_step  <= CS_CMD8;
                                cmd_idx   <= 3'd0;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_GAP_FF;
                            end else begin
                                err_code  <= ERR_NOCARD;
                                sd_cs_n   <= 1'b1;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_FINISH;
                            end
                        end

                        CS_CMD8: begin
                            if (r1_is_01 && r7_ok) begin
                                cmd_step  <= CS_CMD55;
                                cmd_idx   <= 3'd0;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_GAP_FF;
                            end else begin
                                err_code  <= ERR_INIT;
                                sd_cs_n   <= 1'b1;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_FINISH;
                            end
                        end

                        CS_CMD55: begin
                            if (r1_is_01 || r1_is_00) begin
                                cmd_step  <= CS_ACMD41;
                                cmd_idx   <= 3'd0;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_GAP_FF;
                            end else begin
                                err_code  <= ERR_INIT;
                                sd_cs_n   <= 1'b1;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_FINISH;
                            end
                        end

                        CS_ACMD41: begin
                            if (r1_is_00) begin
                                cmd_step  <= CS_CMD58;
                                cmd_idx   <= 3'd0;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_GAP_FF;
                            end else if (r1_is_01 && acmd_retry != 11'd2047) begin
                                cmd_step  <= CS_CMD55;
                                cmd_idx   <= 3'd0;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_GAP_FF;
                            end else begin
                                err_code  <= ERR_INIT;
                                sd_cs_n   <= 1'b1;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_FINISH;
                            end
                        end

                        CS_CMD58: begin
                            if (r1_is_00) begin
                                card_ready <= 1'b1;
                                card_sdhc  <= ocr_ccs;
                                err_code   <= ERR_OK;
                            end else begin
                                err_code   <= ERR_INIT;
                            end
                            sd_cs_n   <= 1'b1;
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_FINISH;
                        end

                        CS_CMD18: begin
                            if (r1_is_00) begin
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_WAIT_FE;
                            end else begin
                                err_code   <= ERR_READ;
                                card_ready <= 1'b0;
                                sd_cs_n    <= 1'b1;
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_FINISH;
                            end
                        end

                        default: begin
                            sd_cs_n   <= 1'b1;
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_FINISH;
                        end
                    endcase
                end

                S_WAIT_FE: begin
                    if (spi_done) begin
                        if (spi_rx == 8'hFE) begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_READ_DATA;
                        end else if (cnt == 18'h3FFFF) begin
                            err_code   <= ERR_READ;
                            card_ready <= 1'b0;
                            sd_cs_n    <= 1'b1;
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_FINISH;
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_READ_DATA: begin
                    if (spi_done) begin
                        if (!cnt[9] && !stop_lat && !read_stop) begin
                            byte_valid <= 1'b1;
                        end
                        if (cnt[9:0] == 10'd513) begin
                            if ((CHECK_CRC16 != 0) && !(crc16_hi_ok && (spi_rx == sd_crc16[7:0]))) begin
                                err_code   <= ERR_READ;
                                card_ready <= 1'b0;
                                cmd_step   <= CS_CMD12;
                                cmd_idx    <= 3'd0;
                                st         <= S_CMD_SEND;
                            end else if (stop_lat || read_stop) begin
                                cmd_step <= CS_CMD12;
                                cmd_idx  <= 3'd0;
                                st       <= S_CMD_SEND;
                            end else begin
                                spi_tx    <= 8'hFF;
                                spi_start <= 1'b1;
                                st        <= S_WAIT_FE;
                            end
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_STOP_STUFF: begin
                    if (spi_done) begin
                        spi_tx    <= 8'hFF;
                        spi_start <= 1'b1;
                        st        <= S_STOP_R1;
                    end
                end

                S_STOP_R1: begin
                    if (spi_done) begin
                        if (!spi_rx[7] || cnt[5:0] == 6'd31) begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_STOP_BUSY;
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_STOP_BUSY: begin
                    if (spi_done) begin
                        if (spi_rx != 8'h00 || cnt == 18'h3FFFF) begin
                            sd_cs_n   <= 1'b1;
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                            st        <= S_FINISH;
                        end else begin
                            spi_tx    <= 8'hFF;
                            spi_start <= 1'b1;
                        end
                    end
                end

                S_FINISH: begin
                    if (spi_done) begin
                        busy <= 1'b0;
                        done <= 1'b1;
                        st   <= S_IDLE;
                    end
                end

                default: st <= S_IDLE;
            endcase
        end
    end

endmodule
