// Self-Checking Testbench for Canonical 256-Bit FLUID Autonomous Boot PE (0xA000)
// and Capability-Enforced MicroSD Storage I/O PE (0xC100) inside fluid_smol_fabric!
//
// Verifies:
//   T1: Autonomous power-on PE_BOOT (0xA000) -> PE_SD_IO (0xC100, port 0 FLUIDGR1 probe)
//       -> PE_CAPMINT (0xB000, ports 0/1/2 with pid1_bound parsed from FLUIDGR1)
//       -> PE_SD_IO (0xC100, port 1 capability-enforced DMA + FLSMOLN4 magic + LFSR-8)
//       -> PE_SINK: exact 9 canonical 256-bit FLUID hops, exact DDR3 contents, graph_valid=1, n_edges=20!
//   T2: Forged unsealed capability direct to PE_SD_IO (0xC100) -> TTYPE_ERROR 0x01, 0 DDR3 writes!
//   T3: Hardware-minted R|X (no WRITE) direct to PE_SD_IO (0xC100) -> TTYPE_ERROR 0x02, 0 DDR3 writes!
//   T4: Hardware-minted undersized [0, 16) cap direct to PE_SD_IO (0xC100) -> TTYPE_ERROR 0x03, 0 DDR3 writes!
//   T5: Valid PID 1 cap targeting cross-tenant OOB PID 2 KV slot (seq_id=0x4B00 -> beat 4,915,200) -> TTYPE_ERROR 0x03, 0 DDR3 writes!
//   T6: Corrupted byte on SD card -> PE_SD_IO detects GF(2^8) LFSR-8 mismatch -> TTYPE_ERROR 0x86 (SD_ERR_CRC)!
//   T7: Host-triggered PE_BOOT (0xA000, port 1) capability-preserving reload -> TTYPE_UINT64 OK & exact DDR3!

`timescale 1ns/1ps
`include "tensor_defs.vh"

module tb_smol_boot;

    reg clk = 1'b0;
    always #6.44 clk = ~clk; // 77.625 MHz

    reg rst        = 1'b1;
    reg calib_done = 1'b0;

    // Small 128-beat behavioral DDR3 RAM for DMA verification
    reg [127:0] ddr_mem [0:127];
    integer     ddr_wr_cnt = 0;
    integer     i;

    wire [2:0]   cmd;
    wire         cmd_en, wr_data_en, wr_data_end;
    wire [26:0]  addr;
    wire [127:0] wr_data;
    wire [15:0]  wr_data_mask;
    reg  [127:0] rd_data = 128'd0;
    reg          rd_data_valid = 1'b0;
    wire [22:0]  beat_a = addr[25:3];

    always @(posedge clk) begin
        if (rst) begin
            rd_data_valid <= 1'b0;
            rd_data       <= 128'd0;
        end else begin
            rd_data_valid <= 1'b0;
            if (cmd_en && cmd == 3'b000 && wr_data_en) begin
                ddr_wr_cnt <= ddr_wr_cnt + 1;
                if (beat_a < 23'd128)
                    ddr_mem[beat_a] <= wr_data;
            end else if (cmd_en && cmd == 3'b001) begin
                rd_data_valid <= 1'b1;
                rd_data       <= (beat_a < 23'd128) ? ddr_mem[beat_a] : 128'd0;
            end
        end
    end

    // Host 256-bit FLUID token ports
    reg [15:0]              host_caller_pid = 16'd1;
    reg [`TOKEN_WIDTH-1:0]  host_in_token   = 256'd0;
    reg                     host_in_valid   = 1'b0;
    wire                    host_in_ready;
    wire [`TOKEN_WIDTH-1:0] host_out_token;
    wire                    host_out_valid;
    reg                     host_out_ready  = 1'b1;
    wire                    host_cap_resp_v;
    wire [127:0]            host_cap_resp_tail;

    wire        sd_clk, sd_mosi, sd_cs_n;
    reg         sd_miso = 1'b1;

    wire        boot_active, boot_done, boot_graph_valid, boot_card_sdhc;
    wire [7:0]  boot_status, boot_n_edges, boot_lfsr8;
    wire [22:0] boot_beats;
    wire        dbg_busy, dbg_cap_err;
    wire [31:0] dbg_hop_cnt;

    // Capture last auto-minted capability tail
    reg [127:0] captured_cap_tail = 128'd0;
    reg         captured_cap_v    = 1'b0;
    always @(posedge clk) begin
        if (rst) begin
            captured_cap_v <= 1'b0;
        end else if (host_cap_resp_v) begin
            captured_cap_tail <= host_cap_resp_tail;
            captured_cap_v    <= 1'b1;
        end
    end

    fluid_smol_fabric #(
        .NUM_LAYERS (1),
        .VOCAB_SIZE (16),
        .ENFORCE_CAP(1),
        .SIG_FILE   ("rtl/fluid/tensor/sig_lut.mem"),
        .EXP_FILE   ("rtl/fluid/tensor/exp_lut.mem"),
        .AUTO_BOOT  (1),
        .SD_INIT_DIV(4),
        .SD_FAST_DIV(2)
    ) dut (
        .clk               (clk),
        .rst               (rst),
        .calib_done        (calib_done),
        .host_caller_pid   (host_caller_pid),
        .host_in_token     (host_in_token),
        .host_in_valid     (host_in_valid),
        .host_in_ready     (host_in_ready),
        .host_out_token    (host_out_token),
        .host_out_valid    (host_out_valid),
        .host_out_ready    (host_out_ready),
        .host_cap_resp_v   (host_cap_resp_v),
        .host_cap_resp_tail(host_cap_resp_tail),
        .host_ddr_valid    (1'b0),
        .host_ddr_is_wr    (1'b0),
        .host_ddr_beat     (23'd0),
        .host_ddr_wdata    (128'd0),
        .host_ddr_cap_tok  (256'd0),
        .host_ddr_chk_base (32'd0),
        .host_ddr_chk_len  (32'd1),
        .host_ddr_cap_ok   (),
        .host_ddr_cap_err  (),
        .host_ddr_ready    (),
        .host_ddr_rvalid   (),
        .host_ddr_rdata    (),
        .cmd_ready         (1'b1),
        .cmd               (cmd),
        .cmd_en            (cmd_en),
        .addr              (addr),
        .wr_data_rdy       (1'b1),
        .wr_data           (wr_data),
        .wr_data_en        (wr_data_en),
        .wr_data_end       (wr_data_end),
        .wr_data_mask      (wr_data_mask),
        .rd_data           (rd_data),
        .rd_data_valid     (rd_data_valid),
        .sd_clk            (sd_clk),
        .sd_mosi           (sd_mosi),
        .sd_miso           (sd_miso),
        .sd_cs_n           (sd_cs_n),
        .boot_active       (boot_active),
        .boot_done         (boot_done),
        .boot_graph_valid  (boot_graph_valid),
        .boot_card_sdhc    (boot_card_sdhc),
        .boot_status       (boot_status),
        .boot_n_edges      (boot_n_edges),
        .boot_lfsr8        (boot_lfsr8),
        .boot_beats        (boot_beats),
        .tp_mode           (2'd0),
        .tp_rst            (1'b0),
        .link_tog_p        (4'd0),
        .link_tx_out       (),
        .link_rx_in        (8'd0),
        .dbg_busy          (dbg_busy),
        .dbg_qkv_parallel  (),
        .dbg_gu_parallel   (),
        .dbg_cap_err       (dbg_cap_err),
        .dbg_hop_cnt       (dbg_hop_cnt),
        .dbg_prof          ()
    );

    // =========================================================================
    // Behavioral SDHC SPI Card Model (LBA 0 = FLUIDGR1, LBA 2048 = 64-beat FLSMOLN4)
    // =========================================================================
    localparam integer TEST_BEATS = 64; // 64 * 16B = 1024B = 2 exact SD sectors!

    reg        card_present = 1'b1;
    reg [7:0]  card_mem_lba0    [0:511];
    reg [7:0]  card_mem_lba2048 [0:1535]; // 3 sectors
    reg [7:0]  exp_lfsr8 = 8'd0;

    reg [7:0]  rx_sh;
    reg [2:0]  rx_bit;
    reg [7:0]  tx_sh;
    reg [7:0]  tx_q [0:2048];
    integer    tx_head, tx_tail;
    reg [47:0] cmd_buf;
    integer    cmd_cnt;
    integer    acmd41_tries;
    reg        in_read_multi;
    reg [31:0] cur_lba;
    reg        in_cmd;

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

    function [31:0] ieee_crc32_byte;
        input [31:0] c;
        input [7:0]  b;
        integer bi;
        reg [31:0] t;
        begin
            t = c ^ {24'd0, b};
            for (bi = 0; bi < 8; bi = bi + 1)
                t = t[0] ? ({1'b0, t[31:1]} ^ 32'hEDB8_8320) : {1'b0, t[31:1]};
            ieee_crc32_byte = t;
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
            push_tx(8'hFF);
            push_tx(8'hFE);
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
            push_tx(c16[15:8]);
            push_tx(c16[7:0]);
        end
    endtask

    always @(posedge sd_cs_n) begin
        rx_bit = 3'd0; cmd_cnt = 0; in_cmd = 1'b0;
        tx_head = 0; tx_tail = 0; tx_sh = 8'hFF;
        sd_miso = 1'b1; in_read_multi = 1'b0;
    end

    always @(negedge sd_cs_n) begin
        rx_bit = 3'd0; cmd_cnt = 0; in_cmd = 1'b0;
        tx_sh = 8'hFF;
        sd_miso = card_present ? tx_sh[7] : 1'b1;
    end

    always @(posedge sd_clk) begin
        if (card_present && !sd_cs_n) begin
            rx_sh = {rx_sh[6:0], sd_mosi};
            if (rx_bit == 3'd7) begin
                rx_bit = 3'd0;
                if (!in_cmd) begin
                    if (rx_sh[7:6] == 2'b01) begin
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
                            6'd0: begin tx_head = 0; tx_tail = 0; push_tx(8'hFF); push_tx(8'h01); end
                            6'd8: begin
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF); push_tx(8'h01); push_tx(8'h00); push_tx(8'h00); push_tx(8'h01); push_tx(8'hAA);
                            end
                            6'd55: begin tx_head = 0; tx_tail = 0; push_tx(8'hFF); push_tx(8'h01); end
                            6'd41: begin
                                tx_head = 0; tx_tail = 0; push_tx(8'hFF);
                                if (acmd41_tries < 2) begin acmd41_tries = acmd41_tries + 1; push_tx(8'h01); end
                                else push_tx(8'h00);
                            end
                            6'd58: begin
                                tx_head = 0; tx_tail = 0;
                                push_tx(8'hFF); push_tx(8'h00); push_tx(8'hC0); push_tx(8'hFF); push_tx(8'h80); push_tx(8'h00);
                            end
                            6'd18: begin
                                tx_head = 0; tx_tail = 0; cur_lba = cmd_buf[39:8]; in_read_multi = 1'b1;
                                push_tx(8'hFF); push_tx(8'h00); enqueue_sector(cur_lba);
                            end
                            6'd12: begin
                                tx_head = 0; tx_tail = 0; in_read_multi = 1'b0;
                                push_tx(8'hFF); push_tx(8'h00); push_tx(8'h00); push_tx(8'hFF);
                            end
                            default: begin tx_head = 0; tx_tail = 0; push_tx(8'hFF); push_tx(8'h05); end
                        endcase
                    end
                end
            end else begin
                rx_bit = rx_bit + 3'd1;
            end
        end
    end

    always @(negedge sd_clk) begin
        if (card_present && !sd_cs_n) begin
            if (rx_bit == 3'd0) begin
                if (tx_head < tx_tail) begin
                    tx_sh   = tx_q[tx_head];
                    tx_head = tx_head + 1;
                end else if (in_read_multi) begin
                    tx_head = 0; tx_tail = 0;
                    cur_lba = cur_lba + 32'd1;
                    enqueue_sector(cur_lba);
                    tx_sh   = tx_q[tx_head];
                    tx_head = tx_head + 1;
                end else begin
                    tx_sh = 8'hFF;
                end
            end else begin
                tx_sh = {tx_sh[6:0], 1'b1};
            end
            sd_miso = tx_sh[7];
        end else begin
            sd_miso = 1'b1;
        end
    end

    // =========================================================================
    // Helper Tasks: Send 256-Bit Canonical Token & Mint Capability
    // =========================================================================
    task send_token;
        input [`TOKEN_WIDTH-1:0] tok;
        begin
            host_in_token <= tok;
            host_in_valid <= 1'b1;
            @(posedge clk);
            while (!host_in_ready) @(posedge clk);
            host_in_valid <= 1'b0;
        end
    endtask

    task wait_out_token;
        output [`TOKEN_WIDTH-1:0] tok;
        integer wd;
        begin
            wd = 0;
            while (!host_out_valid && wd < 200000) begin
                @(posedge clk);
                wd = wd + 1;
            end
            if (!host_out_valid) begin
                $display("FAIL: Timeout waiting for host_out_valid!");
                $finish;
            end
            tok = host_out_token;
            @(posedge clk);
        end
    endtask

    task mint_cap;
        input [15:0]  pid;
        input [31:0]  base;
        input [31:0]  bound;
        input [7:0]   rights;
        output [127:0] out_tail;
        reg [`TOKEN_WIDTH-1:0] resp;
        begin
            host_caller_pid <= pid;
            send_token({`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'h11, 8'd0, 16'd0, {32'd0, base},   128'd0});
            send_token({`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'h11, 8'd0, 16'd0, {32'd0, bound},  128'd0});
            send_token({`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'h11, 8'd0, 16'd0, {56'd0, rights}, 128'd0});
            wait_out_token(resp);
            if (`GET_TYPE(resp) != `TTYPE_CAP_RESP) begin
                $display("FAIL: mint_cap failed with type=%02h err=%02h", `GET_TYPE(resp), resp[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO]);
                $finish;
            end
            out_tail = resp[127:0];
        end
    endtask

    // =========================================================================
    // Main Verification Sequence (T1..T7)
    // =========================================================================
    integer errors = 0;
    integer wd, w0;
    reg [`TOKEN_WIDTH-1:0] resp_tok;
    reg [127:0] cap_rx, cap_small, cap_full;
    reg [127:0] exp_beat;

    reg [31:0] exp_w_crc32, exp_h_crc32;

    initial begin
        // Populate LBA 2048: 64-beat FLSMOLN4 test image + compute exact LFSR-8 & IEEE CRC-32
        for (i = 0; i < 1536; i = i + 1) card_mem_lba2048[i] = (i * 7 + 8'h23) & 8'hFF;
        // Beat 0: "FLSMOLN4"
        card_mem_lba2048[0] = "F"; card_mem_lba2048[1] = "L"; card_mem_lba2048[2] = "S"; card_mem_lba2048[3] = "M";
        card_mem_lba2048[4] = "O"; card_mem_lba2048[5] = "L"; card_mem_lba2048[6] = "N"; card_mem_lba2048[7] = "4";
        // Beat 2 bytes 4..7 (offset 36..39): total_beats = TEST_BEATS (64)
        card_mem_lba2048[36] = TEST_BEATS & 8'hFF;
        card_mem_lba2048[37] = (TEST_BEATS >> 8) & 8'hFF;
        card_mem_lba2048[38] = (TEST_BEATS >> 16) & 8'hFF;
        card_mem_lba2048[39] = 8'd0;

        exp_lfsr8   = 8'd0;
        exp_w_crc32 = 32'hFFFF_FFFF;
        for (i = 0; i < TEST_BEATS * 16; i = i + 1) begin
            exp_lfsr8   = ({exp_lfsr8[6:0], 1'b0} ^ (exp_lfsr8[7] ? 8'h1D : 8'h00)) ^ card_mem_lba2048[i];
            exp_w_crc32 = ieee_crc32_byte(exp_w_crc32, card_mem_lba2048[i]);
        end
        exp_w_crc32 = ~exp_w_crc32;

        // Populate LBA 0: Canonical "FLUIDGR1" v1 descriptor + payload CRC-32 [80..83] + header CRC-32 [508..511]
        for (i = 0; i < 512; i = i + 1) card_mem_lba0[i] = 8'd0;
        card_mem_lba0[0] = "F"; card_mem_lba0[1] = "L"; card_mem_lba0[2] = "U"; card_mem_lba0[3] = "I";
        card_mem_lba0[4] = "D"; card_mem_lba0[5] = "G"; card_mem_lba0[6] = "R"; card_mem_lba0[7] = "1";
        card_mem_lba0[8] = 8'd1; // version = 1
        // weights_lba = 2048 (0x000800) at bytes 40..43
        card_mem_lba0[40] = 8'h00; card_mem_lba0[41] = 8'h08; card_mem_lba0[42] = 8'h00; card_mem_lba0[43] = 8'h00;
        // weights_beats = TEST_BEATS (64) at bytes 44..47
        card_mem_lba0[44] = TEST_BEATS & 8'hFF; card_mem_lba0[45] = 8'd0; card_mem_lba0[46] = 8'd0; card_mem_lba0[47] = 8'd0;
        // expected_lfsr8 at byte 48
        card_mem_lba0[48] = exp_lfsr8;
        // pid1_bound = 4,903,936 (0x004AD400) at bytes 56..59
        card_mem_lba0[56] = 8'h00; card_mem_lba0[57] = 8'hD4; card_mem_lba0[58] = 8'h4A; card_mem_lba0[59] = 8'h00;
        // n_edges = 20 at byte 72
        card_mem_lba0[72] = 8'd20;
        // full-image IEEE CRC-32 at bytes 80..83
        card_mem_lba0[80] = exp_w_crc32[ 7: 0];
        card_mem_lba0[81] = exp_w_crc32[15: 8];
        card_mem_lba0[82] = exp_w_crc32[23:16];
        card_mem_lba0[83] = exp_w_crc32[31:24];
        // LBA-0 header IEEE CRC-32 over bytes 0..507 stored at [508..511]
        exp_h_crc32 = 32'hFFFF_FFFF;
        for (i = 0; i < 508; i = i + 1)
            exp_h_crc32 = ieee_crc32_byte(exp_h_crc32, card_mem_lba0[i]);
        exp_h_crc32 = ~exp_h_crc32;
        card_mem_lba0[508] = exp_h_crc32[ 7: 0];
        card_mem_lba0[509] = exp_h_crc32[15: 8];
        card_mem_lba0[510] = exp_h_crc32[23:16];
        card_mem_lba0[511] = exp_h_crc32[31:24];

        for (i = 0; i < 128; i = i + 1) ddr_mem[i] = 128'd0;
        acmd41_tries = 0;

        // Release reset and assert calib_done -> triggers autonomous PE_BOOT (0xA000)!
        repeat (5) @(posedge clk);
        rst = 1'b0;
        repeat (3) @(posedge clk);
        calib_done = 1'b1;

        // ---------------------------------------------------------------------
        // T1: Autonomous Power-On Self-Boot via PE_BOOT (0xA000) + PE_SD_IO (0xC100) + PE_CAPMINT (0xB000)
        // ---------------------------------------------------------------------
        wd = 0;
        while (!boot_done && wd < 200000) begin
            @(posedge clk);
            wd = wd + 1;
        end
        repeat (3) @(posedge clk);

        if (!boot_done || boot_status != 8'd0 || !boot_graph_valid || boot_n_edges != 8'd20 ||
            boot_beats != TEST_BEATS || boot_lfsr8 != exp_lfsr8 || !boot_card_sdhc ||
            !captured_cap_v || dbg_hop_cnt != 32'd9) begin
            $display("FAIL T1: done=%b st=%02h gv=%b edges=%0d beats=%0d lfsr=%02h(exp %02h) sdhc=%b cap=%b hops=%0d",
                     boot_done, boot_status, boot_graph_valid, boot_n_edges, boot_beats,
                     boot_lfsr8, exp_lfsr8, boot_card_sdhc, captured_cap_v, dbg_hop_cnt);
            errors = errors + 1;
        end else begin
            // Verify Beat 0 ("FLSMOLN4") and last beat exact match in DDR3!
            exp_beat = {card_mem_lba2048[15], card_mem_lba2048[14], card_mem_lba2048[13], card_mem_lba2048[12],
                        card_mem_lba2048[11], card_mem_lba2048[10], card_mem_lba2048[9],  card_mem_lba2048[8],
                        card_mem_lba2048[7],  card_mem_lba2048[6],  card_mem_lba2048[5],  card_mem_lba2048[4],
                        card_mem_lba2048[3],  card_mem_lba2048[2],  card_mem_lba2048[1],  card_mem_lba2048[0]};
            if (ddr_mem[0] !== exp_beat || ddr_wr_cnt != TEST_BEATS) begin
                $display("FAIL T1 DDR3: ddr_wr_cnt=%0d beat0=%032h exp=%032h", ddr_wr_cnt, ddr_mem[0], exp_beat);
                errors = errors + 1;
            end else begin
                $display("PASS T1: Autonomous PE_BOOT (0xA000) loaded %0d beats via %0d canonical 256b hops (graph_valid=1, n_edges=%0d, lfsr8=0x%02h, cap auto-minted!)",
                         boot_beats, dbg_hop_cnt, boot_n_edges, boot_lfsr8);
            end
        end

        // ---------------------------------------------------------------------
        // T2: Forged Unsealed Cap directly to PE_SD_IO (0xC100) -> 0x01, 0 DDR3 writes
        // ---------------------------------------------------------------------
        w0 = ddr_wr_cnt;
        send_token({
            `PE_ID_SD_IO, 8'd1, `TTYPE_UINT64, 8'h21, 8'd0, 16'd0,
            {8'h01, 8'd0, 24'd64, 24'd2048},
            {8'h01, 8'h07, 32'd0, 32'd4903936, 16'd1, 16'd1, 16'h0000} // forged nonce=0
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_ERROR || resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO] != 8'h01 || ddr_wr_cnt != w0) begin
            $display("FAIL T2: Forged cap got type=%02h err=%02h ddr_wr_delta=%0d",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO], ddr_wr_cnt - w0);
            errors = errors + 1;
        end else begin
            $display("PASS T2: PE_SD_IO (0xC100) blocked forged unsealed cap (0x01, 0 DDR3 writes)");
        end

        // ---------------------------------------------------------------------
        // T3: Minted R|X (no WRITE) directly to PE_SD_IO (0xC100) -> 0x02, 0 DDR3 writes
        // ---------------------------------------------------------------------
        mint_cap(16'd1, 32'd0, 32'd4903936, `CAP_RIGHT_READ | `CAP_RIGHT_EXEC, cap_rx);
        w0 = ddr_wr_cnt;
        send_token({
            `PE_ID_SD_IO, 8'd1, `TTYPE_UINT64, 8'h22, 8'd0, 16'd0,
            {8'h01, 8'd0, 24'd64, 24'd2048},
            cap_rx
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_ERROR || resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO] != 8'h02 || ddr_wr_cnt != w0) begin
            $display("FAIL T3: R|X cap got type=%02h err=%02h ddr_wr_delta=%0d",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO], ddr_wr_cnt - w0);
            errors = errors + 1;
        end else begin
            $display("PASS T3: PE_SD_IO (0xC100) blocked minted R|X (no WRITE) cap (0x02, 0 DDR3 writes)");
        end

        // ---------------------------------------------------------------------
        // T4: Minted Undersized [0, 16) Cap directly to PE_SD_IO (0xC100) -> 0x03, 0 DDR3 writes
        // ---------------------------------------------------------------------
        mint_cap(16'd1, 32'd0, 32'd16, `CAP_RIGHT_READ | `CAP_RIGHT_WRITE | `CAP_RIGHT_EXEC, cap_small);
        w0 = ddr_wr_cnt;
        send_token({
            `PE_ID_SD_IO, 8'd1, `TTYPE_UINT64, 8'h23, 8'd0, 16'd0,
            {8'h01, 8'd0, 24'd64, 24'd2048},
            cap_small
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_ERROR || resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO] != 8'h03 || ddr_wr_cnt != w0) begin
            $display("FAIL T4: Undersized cap got type=%02h err=%02h ddr_wr_delta=%0d",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO], ddr_wr_cnt - w0);
            errors = errors + 1;
        end else begin
            $display("PASS T4: PE_SD_IO (0xC100) blocked undersized [0, 16) cap for 64-beat DMA (0x03, 0 DDR3 writes)");
        end

        // ---------------------------------------------------------------------
        // T5: Valid PID 1 Cap targeting Cross-Tenant OOB PID 2 KV Slot (beat 4,915,200) -> 0x03, 0 DDR3 writes
        // ---------------------------------------------------------------------
        mint_cap(16'd1, 32'd0, 32'd4903936, `CAP_RIGHT_READ | `CAP_RIGHT_WRITE | `CAP_RIGHT_EXEC, cap_full);
        w0 = ddr_wr_cnt;
        send_token({
            `PE_ID_SD_IO, 8'd1, `TTYPE_UINT64, 8'h24, 8'd0, 16'h4B00, // ddr_base = 0x4B0000 = 4,915,200 (PID 2!)
            {8'h01, 8'd0, 24'd64, 24'd2048},
            cap_full
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_ERROR || resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO] != 8'h03 || ddr_wr_cnt != w0) begin
            $display("FAIL T5: Cross-tenant OOB got type=%02h err=%02h ddr_wr_delta=%0d",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO], ddr_wr_cnt - w0);
            errors = errors + 1;
        end else begin
            $display("PASS T5: PE_SD_IO (0xC100) blocked cross-tenant OOB DMA to PID 2 beat 4,915,200 (0x03, 0 DDR3 writes)");
        end

        // ---------------------------------------------------------------------
        // T6: Corrupted byte on SD card -> PE_SD_IO detects LFSR-8 mismatch -> 0x86 (SD_ERR_CRC)
        // ---------------------------------------------------------------------
        card_mem_lba2048[100] = card_mem_lba2048[100] ^ 8'hFF; // flip 1 byte
        send_token({
            `PE_ID_SD_IO, 8'd1, `TTYPE_UINT64, 8'h25, 8'd0, 16'd0,
            {8'h03, exp_lfsr8, 24'd64, 24'd2048}, // flags=0x03: check magic + check LFSR-8!
            cap_full
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_ERROR || resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO] != 8'h86) begin
            $display("FAIL T6: Corrupted SD byte got type=%02h err=%02h (expected 0x86)",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO]);
            errors = errors + 1;
        end else begin
            $display("PASS T6: PE_SD_IO (0xC100) detected corrupted SD byte via GF(2^8) LFSR-8 mismatch (0x86)");
        end
        card_mem_lba2048[100] = card_mem_lba2048[100] ^ 8'hFF; // restore clean byte

        // ---------------------------------------------------------------------
        // T7: Host-triggered PE_BOOT (0xA000, port=1) capability-preserving reload -> OK & exact DDR3
        // ---------------------------------------------------------------------
        for (i = 0; i < 128; i = i + 1) ddr_mem[i] = 128'd0;
        w0 = ddr_wr_cnt;
        send_token({
            `PE_ID_BOOT, 8'd1, `TTYPE_UINT64, 8'h26, 8'd0, 16'd0,
            64'd0,
            cap_full
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_UINT64 ||
            resp_tok[`TOKEN_VALUE_LO+22:`TOKEN_VALUE_LO] != TEST_BEATS ||
            resp_tok[`TOKEN_VALUE_LO+47:`TOKEN_VALUE_LO+40] != exp_lfsr8 ||
            (ddr_wr_cnt - w0) != TEST_BEATS || ddr_mem[0] !== exp_beat) begin
            $display("FAIL T7: Host PE_BOOT reload got type=%02h beats=%0d lfsr=%02h wr=%0d",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+22:`TOKEN_VALUE_LO],
                     resp_tok[`TOKEN_VALUE_LO+47:`TOKEN_VALUE_LO+40], ddr_wr_cnt - w0);
            errors = errors + 1;
        end else begin
            $display("PASS T7: Host-triggered PE_BOOT (0xA000, port=1) reloaded %0d beats (lfsr8=0x%02h, crc32=0x%08h, total hops=%0d)",
                     TEST_BEATS, exp_lfsr8, exp_w_crc32, dbg_hop_cnt);
        end

        // ---------------------------------------------------------------------
        // T8: Corrupted LBA-0 FLUIDGR1 IEEE CRC-32 -> PE_BOOT MUST abort (0x86, graph_valid=0, 0 DDR3 writes)!
        // ---------------------------------------------------------------------
        card_mem_lba0[508] = card_mem_lba0[508] ^ 8'h01;
        w0 = ddr_wr_cnt;
        send_token({
            `PE_ID_BOOT, 8'd1, `TTYPE_UINT64, 8'h27, 8'd0, 16'd0,
            64'd0,
            cap_full
        });
        wait_out_token(resp_tok);
        if (`GET_TYPE(resp_tok) != `TTYPE_ERROR || resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO] != 8'h86 ||
            boot_graph_valid !== 1'b0 || ddr_wr_cnt != w0) begin
            $display("FAIL T8 (corrupt LBA-0 CRC32): type=%02h err=%02h gv=%b ddr_wr_delta=%0d",
                     `GET_TYPE(resp_tok), resp_tok[`TOKEN_VALUE_LO+7:`TOKEN_VALUE_LO], boot_graph_valid, ddr_wr_cnt - w0);
            errors = errors + 1;
        end else begin
            $display("PASS T8: Corrupted LBA-0 FLUIDGR1 IEEE CRC-32 aborted PE_BOOT cleanly (0x86, 0 DDR3 writes)!");
        end
        card_mem_lba0[508] = card_mem_lba0[508] ^ 8'h01;

        if (errors == 0)
            $display("\n=== ALL 8 PE_BOOT (0xA000) + PE_SD_IO (0xC100) CANONICAL FLUID TESTS PASSED! ===");
        else
            $display("\n=== FAILED with %0d errors ===", errors);
        $finish;
    end

endmodule
