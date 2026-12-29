// Tang Primer 20K Top-Level: Canonical 256-Bit Reactive FLUID Fabric
// Target: GW2A-LV18PG256C8/I7 @ 27 MHz, 115200 baud binary token UART
//
// Binary UART Host Protocol (115200 8N1, CLKS_PER_BIT = 234):
//   Host -> FPGA:
//     0xA5 + 32 bytes (big-endian 256-bit token) -> inject into fluid_reactive_fabric
//     0xA6                                       -> request 16-byte telemetry packet (0x5B + 16B)
//     0xA7                                       -> soft-reset fabric & SINK FIFO (replies 0x5C)
//   FPGA -> Host:
//     0x5A + 32 bytes (big-endian 256-bit token) -> SINK token egress
//     0x5B + 16 bytes                            -> telemetry: hop[32], stale[16], inv[16], cancel[16], commits[16], rollbacks[16], retracts[16]
//     0x5C                                       -> reset ack

`include "reactive_defs.vh"

module top_tang20k_reactive #(
    parameter CLKS_PER_BIT = 234  // 27_000_000 / 115_200 = 234.375
)(
    input  wire       clk,
    input  wire       uart_rx,
    output wire       uart_tx,
    output wire [5:0] led
);

    // Power-on reset + software reset (0xA7)
    reg [7:0] por_cnt = 8'd0;
    wire por_done = &por_cnt;
    always @(posedge clk) begin
        if (!por_done) por_cnt <= por_cnt + 8'd1;
    end

    reg [2:0] soft_rst_cnt = 3'd0;
    wire sys_rst_n = por_done && (soft_rst_cnt == 3'd0);

    // ------------------------------------------------------------------------
    // Minimal 8N1 UART RX (2-FF synchronizer + mid-bit sampling)
    // ------------------------------------------------------------------------
    reg rx_s0 = 1'b1, rx_s1 = 1'b1;
    always @(posedge clk) begin
        rx_s0 <= uart_rx;
        rx_s1 <= rx_s0;
    end

    reg [1:0] rx_state = 2'd0;
    reg [8:0] rx_clk   = 9'd0;
    reg [2:0] rx_bit   = 3'd0;
    reg [7:0] rx_shift = 8'd0;
    reg       rx_valid = 1'b0;
    reg [7:0] rx_byte  = 8'd0;

    always @(posedge clk) begin
        rx_valid <= 1'b0;
        if (!por_done) begin
            rx_state <= 2'd0;
            rx_clk   <= 9'd0;
        end else begin
            case (rx_state)
                2'd0: begin // IDLE
                    if (!rx_s1) begin
                        rx_state <= 2'd1;
                        rx_clk   <= (CLKS_PER_BIT >> 1) - 1;
                    end
                end
                2'd1: begin // START mid-bit
                    if (rx_clk == 9'd0) begin
                        if (!rx_s1) begin
                            rx_state <= 2'd2;
                            rx_clk   <= CLKS_PER_BIT - 1;
                            rx_bit   <= 3'd0;
                        end else begin
                            rx_state <= 2'd0;
                        end
                    end else begin
                        rx_clk <= rx_clk - 9'd1;
                    end
                end
                2'd2: begin // DATA bits
                    if (rx_clk == 9'd0) begin
                        rx_shift <= {rx_s1, rx_shift[7:1]};
                        rx_clk   <= CLKS_PER_BIT - 1;
                        if (rx_bit == 3'd7) begin
                            rx_state <= 2'd3;
                        end else begin
                            rx_bit <= rx_bit + 3'd1;
                        end
                    end else begin
                        rx_clk <= rx_clk - 9'd1;
                    end
                end
                2'd3: begin // STOP bit
                    if (rx_clk == 9'd0) begin
                        rx_valid <= 1'b1;
                        rx_byte  <= rx_shift;
                        rx_state <= 2'd0;
                    end else begin
                        rx_clk <= rx_clk - 9'd1;
                    end
                end
            endcase
        end
    end

    // ------------------------------------------------------------------------
    // Minimal 8N1 UART TX
    // ------------------------------------------------------------------------
    reg       tx_busy  = 1'b0;
    reg       tx_out   = 1'b1;
    reg [8:0] tx_clk   = 9'd0;
    reg [3:0] tx_bit   = 4'd0;
    reg [9:0] tx_frame = 10'h3FF;
    reg       tx_start = 1'b0;
    reg [7:0] tx_data  = 8'd0;

    assign uart_tx = tx_out;

    always @(posedge clk) begin
        if (!por_done) begin
            tx_busy <= 1'b0;
            tx_out  <= 1'b1;
        end else if (!tx_busy) begin
            if (tx_start) begin
                tx_busy  <= 1'b1;
                tx_frame <= {1'b1, tx_data, 1'b0};
                tx_bit   <= 4'd0;
                tx_clk   <= CLKS_PER_BIT - 1;
                tx_out   <= 1'b0;
            end
        end else begin
            if (tx_clk == 9'd0) begin
                if (tx_bit == 4'd9) begin
                    tx_busy <= 1'b0;
                    tx_out  <= 1'b1;
                end else begin
                    tx_bit   <= tx_bit + 4'd1;
                    tx_frame <= {1'b1, tx_frame[9:1]};
                    tx_out   <= tx_frame[1];
                    tx_clk   <= CLKS_PER_BIT - 1;
                end
            end else begin
                tx_clk <= tx_clk - 9'd1;
            end
        end
    end

    // ------------------------------------------------------------------------
    // Host RX Command & 32-Byte Token Assembler
    // ------------------------------------------------------------------------
    reg        rx_collecting = 1'b0;
    reg [4:0]  rx_byte_idx   = 5'd0;
    reg [255:0] host_tok_reg = 256'd0;
    reg        host_tok_val  = 1'b0;
    wire       host_tok_rdy;
    reg        telem_req     = 1'b0;
    reg        rst_ack_req   = 1'b0;

    always @(posedge clk) begin
        if (!por_done) begin
            rx_collecting <= 1'b0;
            rx_byte_idx   <= 5'd0;
            host_tok_val  <= 1'b0;
            telem_req     <= 1'b0;
            rst_ack_req   <= 1'b0;
            soft_rst_cnt  <= 3'd0;
        end else begin
            if (soft_rst_cnt != 3'd0) soft_rst_cnt <= soft_rst_cnt - 3'd1;
            if (host_tok_val && host_tok_rdy) host_tok_val <= 1'b0;
            if (telem_req && tx_fsm == 2'd2) telem_req <= 1'b0;
            if (rst_ack_req && tx_fsm == 2'd3) rst_ack_req <= 1'b0;

            if (rx_valid) begin
                if (!rx_collecting) begin
                    if (rx_byte == 8'hA5) begin
                        rx_collecting <= 1'b1;
                        rx_byte_idx   <= 5'd0;
                        host_tok_reg  <= 256'd0;
                    end else if (rx_byte == 8'hA6) begin
                        telem_req <= 1'b1;
                    end else if (rx_byte == 8'hA7) begin
                        soft_rst_cnt <= 3'd7;
                        host_tok_val <= 1'b0;
                        rst_ack_req  <= 1'b1;
                    end
                end else begin
                    host_tok_reg <= {host_tok_reg[247:0], rx_byte};
                    if (rx_byte_idx == 5'd31) begin
                        rx_collecting <= 1'b0;
                        host_tok_val  <= 1'b1;
                    end else begin
                        rx_byte_idx <= rx_byte_idx + 5'd1;
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // Canonical 256-Bit Reactive FLUID Fabric Instance
    // ------------------------------------------------------------------------
    wire [255:0] sink_tok;
    wire         sink_val;
    wire         sink_rdy;
    wire         fab_busy, fab_cap_err;
    wire [31:0]  dbg_hop_cnt;
    wire [15:0]  dbg_stale_rej, dbg_inv_cnt, dbg_cancel_cnt;
    wire [15:0]  dbg_sb_commits, dbg_sb_rollbacks, dbg_branch_retracts;

    fluid_reactive_fabric #(
        .HOST_CALLER_PID (16'd1)
    ) u_fabric (
        .clk                 (clk),
        .rst_n               (sys_rst_n),
        .host_in_token       (host_tok_reg),
        .host_in_valid       (host_tok_val),
        .host_in_ready       (host_tok_rdy),
        .sink_out_token      (sink_tok),
        .sink_out_valid      (sink_val),
        .sink_out_ready      (sink_rdy),
        .dbg_busy            (fab_busy),
        .dbg_cap_err         (fab_cap_err),
        .dbg_hop_cnt         (dbg_hop_cnt),
        .dbg_stale_rej       (dbg_stale_rej),
        .dbg_inv_cnt         (dbg_inv_cnt),
        .dbg_cancel_cnt      (dbg_cancel_cnt),
        .dbg_sb_commits      (dbg_sb_commits),
        .dbg_sb_rollbacks    (dbg_sb_rollbacks),
        .dbg_branch_retracts (dbg_branch_retracts)
    );

    // ------------------------------------------------------------------------
    // 8-Entry 256-Bit SINK FIFO + UART TX Serializer
    // ------------------------------------------------------------------------
    reg [255:0] sink_fifo [0:7];
    reg [2:0]   sf_wr  = 3'd0;
    reg [2:0]   sf_rd  = 3'd0;
    reg [3:0]   sf_cnt = 4'd0;

    assign sink_rdy = (sf_cnt < 4'd8);

    reg [1:0]   tx_fsm = 2'd0; // 0=IDLE, 1=SEND_TOK(33B), 2=SEND_TELEM(17B), 3=SEND_ACK(1B)
    reg [5:0]   tx_idx = 6'd0;
    reg [255:0] tx_shift_tok = 256'd0;
    reg [127:0] tx_shift_tel = 128'd0;
    reg         tok_toggle   = 1'b0;

    wire sf_push = sink_val && sink_rdy;
    wire sf_pop  = (tx_fsm == 2'd0) && !tx_busy && !tx_start && !rst_ack_req && !telem_req && (sf_cnt != 4'd0);

    always @(posedge clk) begin
        tx_start <= 1'b0;
        if (!sys_rst_n) begin
            sf_wr      <= 3'd0;
            sf_rd      <= 3'd0;
            sf_cnt     <= 4'd0;
            tx_fsm     <= 2'd0;
            tx_idx     <= 6'd0;
            tok_toggle <= 1'b0;
        end else begin
            if (sf_push) begin
                sink_fifo[sf_wr] <= sink_tok;
                sf_wr <= sf_wr + 3'd1;
                tok_toggle <= ~tok_toggle;
            end
            if (sf_pop) begin
                sf_rd <= sf_rd + 3'd1;
            end
            case ({sf_push, sf_pop})
                2'b10: sf_cnt <= sf_cnt + 4'd1;
                2'b01: sf_cnt <= sf_cnt - 4'd1;
                default: ;
            endcase

            case (tx_fsm)
                2'd0: begin
                    if (!tx_busy && !tx_start) begin
                        if (rst_ack_req) begin
                            tx_data  <= 8'h5C;
                            tx_start <= 1'b1;
                            tx_fsm   <= 2'd3;
                        end else if (telem_req) begin
                            tx_data      <= 8'h5B;
                            tx_start     <= 1'b1;
                            tx_shift_tel <= {
                                dbg_hop_cnt,
                                dbg_stale_rej,
                                dbg_inv_cnt,
                                dbg_cancel_cnt,
                                dbg_sb_commits,
                                dbg_sb_rollbacks,
                                dbg_branch_retracts
                            };
                            tx_idx       <= 6'd0;
                            tx_fsm       <= 2'd2;
                        end else if (sf_cnt != 4'd0) begin
                            tx_data      <= 8'h5A;
                            tx_start     <= 1'b1;
                            tx_shift_tok <= sink_fifo[sf_rd];
                            tx_idx       <= 6'd0;
                            tx_fsm       <= 2'd1;
                        end
                    end
                end
                2'd1: begin // 32 bytes of big-endian token
                    if (!tx_busy && !tx_start) begin
                        tx_data      <= tx_shift_tok[255:248];
                        tx_start     <= 1'b1;
                        tx_shift_tok <= {tx_shift_tok[247:0], 8'd0};
                        if (tx_idx == 6'd31) tx_fsm <= 2'd0;
                        else tx_idx <= tx_idx + 6'd1;
                    end
                end
                2'd2: begin // 16 bytes of telemetry
                    if (!tx_busy && !tx_start) begin
                        tx_data      <= tx_shift_tel[127:120];
                        tx_start     <= 1'b1;
                        tx_shift_tel <= {tx_shift_tel[119:0], 8'd0};
                        if (tx_idx == 6'd15) tx_fsm <= 2'd0;
                        else tx_idx <= tx_idx + 6'd1;
                    end
                end
                2'd3: begin
                    if (!tx_busy && !tx_start) tx_fsm <= 2'd0;
                end
            endcase
        end
    end

    // Active-low status LEDs
    reg [24:0] hb_cnt = 25'd0;
    always @(posedge clk) hb_cnt <= hb_cnt + 25'd1;

    assign led[5] = ~hb_cnt[24];          // Heartbeat
    assign led[4] = ~fab_busy;            // Fabric busy
    assign led[3] = ~(dbg_sb_commits != 16'd0); // Store buffer commit observed
    assign led[2] = ~fab_cap_err;         // Hardware capability fault latch
    assign led[1] = ~tok_toggle;          // Token emitted toggle
    assign led[0] = ~tx_busy;             // UART TX activity

endmodule
