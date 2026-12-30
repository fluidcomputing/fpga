// Standalone Testbench for Zero-BSRAM MicroSD SPI Block Streamer (sd_ddr_loader.v)
`timescale 1ns/1ps

module tb_sd_loader;
    reg         clk = 1'b0;
    always #6.44 clk = ~clk; // ~77.625 MHz

    reg         rst = 1'b1;
    reg         init_start = 1'b0;
    reg         read_start = 1'b0;
    reg         read_stop  = 1'b0;
    reg  [31:0] start_lba  = 32'd0;

    wire        byte_valid;
    wire [7:0]  byte_data;
    wire        busy, done, card_ready, card_sdhc;
    wire [2:0]  err_code;
    wire        sd_clk, sd_mosi, sd_cs_n;
    reg         sd_miso = 1'b1;

    // Fast sim divider parameters (same FSM, faster sim wall time)
    sd_ddr_loader #(
        .INIT_HALF_DIV(4),
        .FAST_HALF_DIV(2)
    ) dut (
        .clk        (clk),
        .rst        (rst),
        .init_start (init_start),
        .read_start (read_start),
        .read_stop  (read_stop),
        .start_lba  (start_lba),
        .byte_valid (byte_valid),
        .byte_data  (byte_data),
        .busy       (busy),
        .done       (done),
        .card_ready (card_ready),
        .card_sdhc  (card_sdhc),
        .err_code   (err_code),
        .sd_clk     (sd_clk),
        .sd_mosi    (sd_mosi),
        .sd_miso    (sd_miso),
        .sd_cs_n    (sd_cs_n)
    );

    // =========================================================================
    // Behavioral SDHC SPI Card Model
    // =========================================================================
    reg        card_present = 1'b0;
    reg [7:0]  card_mem_lba0    [0:511];
    reg [7:0]  card_mem_lba2048 [0:1535]; // 3 sectors

    // SPI slave receiver/transmitter (Mode 0)
    reg [7:0]  rx_sh;
    reg [2:0]  rx_bit;
    reg [7:0]  tx_sh;
    reg [7:0]  tx_q [0:1600];
    integer    tx_head, tx_tail;
    reg [47:0] cmd_buf;
    integer    cmd_cnt;
    integer    acmd41_tries;
    reg        in_read_multi;
    reg [31:0] cur_lba;
    integer    sec_byte;
    reg        in_cmd;
    reg        card_is_sdhc   = 1'b1;
    reg        corrupt_crc16  = 1'b0;

    function [15:0] sd_crc16_byte;
        input [15:0] c;
        input [7:0]  b;
        integer bi;
        reg fb;
        reg [15:0] t;
        begin
            t = c;
            for (bi = 7; bi >= 0; bi = bi - 1) begin
                fb = t[15] ^ b[bi];
                t  = {t[14:12], t[11] ^ fb, t[10:5], t[4] ^ fb, t[3:0], fb};
            end
            sd_crc16_byte = t;
        end
    endfunction

    task push_tx;
        input [7:0] b;
        begin
            tx_q[tx_tail] = b;
            tx_tail = tx_tail + 1;
        end
    endtask

    task enqueue_sector;
        input [31:0] lba;
        integer k;
        reg [7:0]  b;
        reg [15:0] c16;
        begin
            push_tx(8'hFF); // 1 busy/gap byte before 0xFE
            push_tx(8'hFE); // data start token
            c16 = 16'h0000;
            for (k = 0; k < 512; k = k + 1) begin
                if (lba == 32'd0)
                    b = card_mem_lba0[k];
                else if (lba >= 32'd2048 && lba < 32'd2051)
                    b = card_mem_lba2048[(lba - 32'd2048) * 512 + k];
                else
                    b = 8'hA5;
                push_tx(b);
                c16 = sd_crc16_byte(c16, b);
            end
            if (corrupt_crc16) c16 = c16 ^ 16'h0001;
            push_tx(c16[15:8]); // real SD CRC16 hi
            push_tx(c16[7:0]);  // real SD CRC16 lo
        end
    endtask

    always @(posedge sd_cs_n) begin
        rx_bit        = 3'd0;
        cmd_cnt       = 0;
        in_cmd        = 1'b0;
        tx_head       = 0;
        tx_tail       = 0;
        tx_sh         = 8'hFF;
        sd_miso       = 1'b1;
        in_read_multi = 1'b0;
    end

    always @(negedge sd_cs_n) begin
        rx_bit  = 3'd0;
        cmd_cnt = 0;
        in_cmd  = 1'b0;
        tx_sh   = 8'hFF;
        sd_miso = card_present ? tx_sh[7] : 1'b1;
    end

    // Sample MOSI on rising edge of sd_clk
    always @(posedge sd_clk) begin
        if (card_present && !sd_cs_n) begin
            rx_sh = {rx_sh[6:0], sd_mosi};
            if (rx_bit == 3'd7) begin
                rx_bit = 3'd0;
                // Complete byte received in rx_sh
                if (!in_cmd) begin
                    if (rx_sh[7:6] == 2'b01) begin
                        // Command start byte
                        in_cmd  = 1'b1;
                        cmd_buf = {40'd0, rx_sh};
                        cmd_cnt = 1;
                    end
                end else begin
                    cmd_buf = {cmd_buf[39:0], rx_sh};
                    cmd_cnt = cmd_cnt + 1;
                    if (cmd_cnt == 6) begin
                        in_cmd  = 1'b0;
                        cmd_cnt = 0;
                        case (cmd_buf[45:40])
                            6'd0: begin // CMD0
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF);
                                push_tx(8'h01);
                            end
                            6'd8: begin // CMD8
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF);
                                push_tx(8'h01);
                                push_tx(8'h00);
                                push_tx(8'h00);
                                push_tx(8'h01);
                                push_tx(8'hAA);
                            end
                            6'd55: begin // CMD55
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF);
                                push_tx(8'h01);
                            end
                            6'd41: begin // ACMD41
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF);
                                if (acmd41_tries < 3) begin
                                    acmd41_tries = acmd41_tries + 1;
                                    push_tx(8'h01);
                                end else begin
                                    push_tx(8'h00);
                                end
                            end
                            6'd58: begin // CMD58
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF);
                                push_tx(8'h00);
                                push_tx(card_is_sdhc ? 8'hC0 : 8'h80); // CCS=1 (SDHC) or CCS=0 (SDSC)
                                push_tx(8'hFF);
                                push_tx(8'h80);
                                push_tx(8'h00);
                            end
                            6'd18: begin // CMD18 READ_MULTIPLE_BLOCK
                                tx_head       = 0; tx_tail = 0;
                                cur_lba       = card_is_sdhc ? cmd_buf[39:8] : (cmd_buf[39:8] >> 9);
                                in_read_multi = 1'b1;
                                push_tx(8'hFF);
                                push_tx(8'h00); // R1=OK
                                enqueue_sector(cur_lba);
                            end
                            6'd12: begin // CMD12 STOP_TRANSMISSION
                                tx_head       = 0; tx_tail = 0;
                                in_read_multi = 1'b0;
                                push_tx(8'hFF); // stuff byte
                                push_tx(8'h00); // R1=OK
                                push_tx(8'h00); // 2 busy bytes
                                push_tx(8'h00);
                                push_tx(8'hFF); // ready!
                            end
                        endcase
                    end
                end
            end else begin
                rx_bit = rx_bit + 3'd1;
            end
        end
    end

    // Shift MISO on falling edge of sd_clk
    always @(negedge sd_clk) begin
        if (card_present && !sd_cs_n) begin
            if (rx_bit == 3'd0) begin
                if (tx_head == tx_tail && in_read_multi) begin
                    cur_lba = cur_lba + 32'd1;
                    tx_head = 0; tx_tail = 0;
                    enqueue_sector(cur_lba);
                end
                if (tx_head < tx_tail) begin
                    tx_sh   = tx_q[tx_head];
                    tx_head = tx_head + 1;
                end else begin
                    tx_sh = 8'hFF;
                end
                sd_miso = tx_sh[7];
            end else begin
                tx_sh   = {tx_sh[6:0], 1'b1};
                sd_miso = tx_sh[7];
            end
        end else begin
            sd_miso = 1'b1;
        end
    end

    // Capture streamed bytes
    reg [7:0] got_buf [0:2047];
    integer   got_cnt;
    integer   stop_at_bytes;
    always @(posedge clk) begin
        if (byte_valid) begin
            got_buf[got_cnt] <= byte_data;
            got_cnt <= got_cnt + 1;
            if (stop_at_bytes > 0 && got_cnt + 1 >= stop_at_bytes) begin
                read_stop <= 1'b1;
            end
        end
    end

    integer i;
    initial begin
        // Populate LBA 0 with non-magic (MBR-like)
        for (i = 0; i < 512; i = i + 1) card_mem_lba0[i] = 8'h55 ^ i[7:0];
        // Populate LBA 2048..2050 with "FLSMOLN4" + deterministic payload
        for (i = 0; i < 1536; i = i + 1) card_mem_lba2048[i] = (i * 7 + 13) & 8'hFF;
        card_mem_lba2048[0] = "F"; card_mem_lba2048[1] = "L";
        card_mem_lba2048[2] = "S"; card_mem_lba2048[3] = "M";
        card_mem_lba2048[4] = "O"; card_mem_lba2048[5] = "L";
        card_mem_lba2048[6] = "N"; card_mem_lba2048[7] = "4";

        tx_head = 0; tx_tail = 0; acmd41_tries = 0;
        in_read_multi = 1'b0; in_cmd = 1'b0; cmd_cnt = 0; rx_bit = 0;
        got_cnt = 0; stop_at_bytes = 0;

        repeat (10) @(posedge clk);
        rst = 1'b0;
        repeat (5) @(posedge clk);

        // ---- TEST 1: No card present -> ERR_NOCARD ----
        card_present = 1'b0;
        @(posedge clk); init_start = 1'b1;
        @(posedge clk); init_start = 1'b0;
        @(posedge done);
        if (err_code !== 3'd1 || card_ready !== 1'b0) begin
            $display("FAIL T1: expected ERR_NOCARD (1), got err=%0d ready=%0d", err_code, card_ready);
            $finish;
        end
        $display("[PASS] T1: No-card probe returned ERR_NOCARD cleanly!");

        // ---- TEST 2: SDHC Card Init (CMD0 -> CMD8 -> 3x ACMD41 -> CMD58) ----
        card_present = 1'b1;
        acmd41_tries = 0;
        repeat (5) @(posedge clk);
        @(posedge clk); init_start = 1'b1;
        @(posedge clk); init_start = 1'b0;
        @(posedge done);
        if (err_code !== 3'd0 || card_ready !== 1'b1 || card_sdhc !== 1'b1) begin
            $display("FAIL T2: expected SDHC ready, got err=%0d ready=%0d sdhc=%0d", err_code, card_ready, card_sdhc);
            $finish;
        end
        $display("[PASS] T2: SDHC init (CMD0/CMD8/ACMD41/CMD58) OK (CCS=1)!");

        // ---- TEST 3: CMD18 at LBA 0 -> abort after 16 bytes (bad magic) + CMD12 ----
        got_cnt = 0; stop_at_bytes = 16; read_stop = 1'b0; start_lba = 32'd0;
        repeat (5) @(posedge clk);
        @(posedge clk); read_start = 1'b1;
        @(posedge clk); read_start = 1'b0;
        @(posedge done);
        read_stop = 1'b0;
        if (err_code !== 3'd0 || got_cnt !== 16 || got_buf[0] !== 8'h55) begin
            $display("FAIL T3: err=%0d got_cnt=%0d b0=%02x", err_code, got_cnt, got_buf[0]);
            $finish;
        end
        $display("[PASS] T3: LBA 0 bad-magic early stop + CMD12 busy-release OK!");

        // ---- TEST 4: CMD18 at LBA 2048 -> stream 70 beats (1120 bytes = 2.1875 sectors) ----
        got_cnt = 0; stop_at_bytes = 1120; read_stop = 1'b0; start_lba = 32'd2048;
        repeat (5) @(posedge clk);
        @(posedge clk); read_start = 1'b1;
        @(posedge clk); read_start = 1'b0;
        @(posedge done);
        read_stop = 1'b0;
        if (err_code !== 3'd0 || got_cnt !== 1120) begin
            $display("FAIL T4: err=%0d got_cnt=%0d (expected 1120)", err_code, got_cnt);
            $finish;
        end
        for (i = 0; i < 1120; i = i + 1) begin
            if (got_buf[i] !== card_mem_lba2048[i]) begin
                $display("FAIL T4 byte %0d: got %02x exp %02x", i, got_buf[i], card_mem_lba2048[i]);
                $finish;
            end
        end
        $display("[PASS] T4: Multi-sector CMD18 @ LBA 2048 (1120/1120 bytes 100%% bit-exact + half-sector stop)!");

        // ---- TEST 5: Immediate back-to-back CMD18 reload (verifies CMD12 cleanup!) ----
        got_cnt = 0; stop_at_bytes = 512; read_stop = 1'b0; start_lba = 32'd2048;
        repeat (5) @(posedge clk);
        @(posedge clk); read_start = 1'b1;
        @(posedge clk); read_start = 1'b0;
        @(posedge done);
        read_stop = 1'b0;
        if (err_code !== 3'd0 || got_cnt !== 512 || got_buf[0] !== "F" || got_buf[7] !== "4") begin
            $display("FAIL T5: err=%0d got_cnt=%0d magic=%c..%c", err_code, got_cnt, got_buf[0], got_buf[7]);
            $finish;
        end
        $display("[PASS] T5: Back-to-back CMD18 reload after CMD12 OK!");

        // ---- TEST 6: Corrupted SD block CRC-16 -> ERR_READ (4) & card_ready cleared! ----
        corrupt_crc16 = 1'b1;
        got_cnt = 0; stop_at_bytes = 512; read_stop = 1'b0; start_lba = 32'd2048;
        repeat (5) @(posedge clk);
        @(posedge clk); read_start = 1'b1;
        @(posedge clk); read_start = 1'b0;
        @(posedge done);
        read_stop = 1'b0;
        corrupt_crc16 = 1'b0;
        if (err_code !== 3'd4 || card_ready !== 1'b0) begin
            $display("FAIL T6 (SD CRC-16): expected err=4 ready=0, got err=%0d ready=%0d", err_code, card_ready);
            $finish;
        end
        $display("[PASS] T6: Corrupted SD block CRC-16 detected (ERR_READ=4, card_ready=0)!");

        // ---- TEST 7: SDSC (CCS=0) Byte-Addressed Read (start_lba=2048 -> arg=2048<<9) ----
        card_is_sdhc = 1'b0;
        acmd41_tries = 0;
        repeat (5) @(posedge clk);
        @(posedge clk); init_start = 1'b1;
        @(posedge clk); init_start = 1'b0;
        @(posedge done);
        if (err_code !== 3'd0 || card_ready !== 1'b1 || card_sdhc !== 1'b0) begin
            $display("FAIL T7a (SDSC init): err=%0d ready=%0d sdhc=%0d", err_code, card_ready, card_sdhc);
            $finish;
        end
        got_cnt = 0; stop_at_bytes = 512; read_stop = 1'b0; start_lba = 32'd2048;
        repeat (5) @(posedge clk);
        @(posedge clk); read_start = 1'b1;
        @(posedge clk); read_start = 1'b0;
        @(posedge done);
        read_stop = 1'b0;
        if (err_code !== 3'd0 || got_cnt !== 512 || got_buf[0] !== "F" || got_buf[7] !== "4") begin
            $display("FAIL T7b (SDSC byte read): err=%0d got_cnt=%0d b0=%02x", err_code, got_cnt, got_buf[0]);
            $finish;
        end
        $display("[PASS] T7: SDSC (CCS=0) byte-addressed CMD18 @ LBA 2048 OK!");

        $display("ALL 7 SD_DDR_LOADER TESTS PASSED!");
        $finish;
    end
endmodule
